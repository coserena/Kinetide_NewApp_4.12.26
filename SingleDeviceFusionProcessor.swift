//
//  SingleDeviceFusionProcessor.swift
//  SwimWare Connect
//

import Foundation

enum SingleDeviceFusionProcessor {

    struct FusionResult {
        let fusionCSVURL: URL
    }

    struct Row {
        let deviceName: String
        let deviceId: UInt32
        let sessionId: UInt32
        let sequenceNumber: UInt32
        let timestampMs: UInt32

        let accX: Double
        let accY: Double
        let accZ: Double
        let gyroX: Double
        let gyroY: Double
        let gyroZ: Double
        let magX: Double
        let magY: Double
        let magZ: Double
    }

    private static let FS_HZ: Double = 50.0
    private static let QUIET_WINDOW_S: Double = 2.0

    private static let ACC_Y_BASELINE: Double = 0.0
    private static let ACC_X_SCALE: Double = 15.0
    private static let ACC_Z_SCALE: Double = 15.0
    private static let ACC_Y_SCALE: Double = 10.0
    private static let SMOOTH_SECONDS: Double = 0.5
    private static let ENERGY_WIN_SECONDS: Double = 0.5
    private static let ENVELOPE_WEIGHT: Double = 0.50

    private static let ALPHA: Double = 0.98
    private static let Kp: Double = 2.0
    private static let Ki: Double = 0.0
    private static let beta: Double = 0.10

    static func processCombinedCSV(
        combinedURL: URL,
        outputDirectory: URL
    ) throws -> FusionResult? {

        let rows = try loadCombinedCSV(url: combinedURL)
        guard !rows.isEmpty else { return nil }

        let sorted = rows.sorted {
            if $0.sessionId != $1.sessionId { return $0.sessionId < $1.sessionId }
            return $0.sequenceNumber < $1.sequenceNumber
        }

        let time = buildTimeSeconds(from: sorted)
        let dt = buildFixedDeltaTime(count: sorted.count)

        let n = sorted.count
        guard n > 0 else { return nil }

        // ----------------------------------------------------------
        // 0) FILL MISSING RAW VALUES FIRST
        // ----------------------------------------------------------
        var accXMs2 = sorted.map { $0.accX }
        var accYMs2 = sorted.map { $0.accY }
        var accZMs2 = sorted.map { $0.accZ }

        var gyroXDps = sorted.map { $0.gyroX }
        var gyroYDps = sorted.map { $0.gyroY }
        var gyroZDps = sorted.map { $0.gyroZ }

        var magXRaw = sorted.map { $0.magX }
        var magYRaw = sorted.map { $0.magY }
        var magZRaw = sorted.map { $0.magZ }

        // Fill gaps using nearest valid neighbors:
        // - average of above + below when both exist
        // - otherwise use whichever side exists
        // - leaves value as-is only if the whole column is invalid
        fillMissingByNeighborAverage(&accXMs2)
        fillMissingByNeighborAverage(&accYMs2)
        fillMissingByNeighborAverage(&accZMs2)

        fillMissingByNeighborAverage(&gyroXDps)
        fillMissingByNeighborAverage(&gyroYDps)
        fillMissingByNeighborAverage(&gyroZDps)

        fillMissingByNeighborAverage(&magXRaw)
        fillMissingByNeighborAverage(&magYRaw)
        fillMissingByNeighborAverage(&magZRaw)

        // Accel (m/s^2 -> g), gyro (deg/s -> rad/s)
        let ax = accXMs2.map { $0 / 9.81 }
        let ay = accYMs2.map { $0 / 9.81 }
        let az = accZMs2.map { $0 / 9.81 }

        let gx = gyroXDps.map { deg2rad($0) }
        let gy = gyroYDps.map { deg2rad($0) }
        let gz = gyroZDps.map { deg2rad($0) }

        // ==========================================================
        // 1) COMPLEMENTARY FILTER
        // ==========================================================
        let actGyroX = gyroXDps.map { abs($0) }
        let actGyroY = gyroYDps.map { abs($0) }
        let actGyroZ = gyroZDps.map { abs($0) }

        let ewin = max(3, Int(round(ENERGY_WIN_SECONDS * FS_HZ)))
        let accXEnergy = computeAccMotionEnergy(accXMs2, win: ewin, envelopeWeight: ENVELOPE_WEIGHT)
        let accZEnergy = computeAccMotionEnergy(accZMs2, win: ewin, envelopeWeight: ENVELOPE_WEIGHT)

        var actAccXZ = Array(repeating: 0.0, count: n)
        var actAccY = Array(repeating: 0.0, count: n)
        var activityRaw = Array(repeating: 0.0, count: n)

        for i in 0..<n {
            actAccXZ[i] = 0.5 * (accXEnergy[i] * ACC_X_SCALE + accZEnergy[i] * ACC_Z_SCALE)
            actAccY[i] = abs(accYMs2[i] - ACC_Y_BASELINE) * ACC_Y_SCALE
            activityRaw[i] = (actGyroX[i] + actGyroY[i] + actGyroZ[i] + actAccXZ[i] + actAccY[i]) / 5.0
        }

        let swin = max(1, Int(round(SMOOTH_SECONDS * FS_HZ)))
        let activitySmooth = centeredRollingMean(activityRaw, window: swin)

        let qwin = max(3, Int(round(QUIET_WINDOW_S * FS_HZ)))
        let activity2s = centeredRollingMean(activitySmooth, window: qwin)

        let quietIdx = nanArgMin(activity2s)
        let quietCenterT = time[quietIdx]
        let quietStartT = max(time.first ?? 0.0, quietCenterT - QUIET_WINDOW_S / 2.0)
        let quietEndT = min(time.last ?? quietCenterT, quietCenterT + QUIET_WINDOW_S / 2.0)

        let maskQuiet = time.map { $0 >= quietStartT && $0 <= quietEndT }

        var aQuiet: [(Double, Double, Double)] = []
        aQuiet.reserveCapacity(n)
        for i in 0..<n where maskQuiet[i] {
            if !ax[i].isFinite || !ay[i].isFinite || !az[i].isFinite { continue }

            let norm = sqrt(ax[i] * ax[i] + ay[i] * ay[i] + az[i] * az[i])
            if norm > 1e-9, norm.isFinite {
                aQuiet.append((ax[i] / norm, ay[i] / norm, az[i] / norm))
            }
        }

        guard !aQuiet.isEmpty else { return nil }

        let meanAx = aQuiet.map { $0.0 }.reduce(0.0, +) / Double(aQuiet.count)
        let meanAy = aQuiet.map { $0.1 }.reduce(0.0, +) / Double(aQuiet.count)
        let meanAz = aQuiet.map { $0.2 }.reduce(0.0, +) / Double(aQuiet.count)

        let a0Norm = sqrt(meanAx * meanAx + meanAy * meanAy + meanAz * meanAz)
        guard a0Norm.isFinite && a0Norm > 1e-9 else { return nil }

        let a0x = meanAx / a0Norm
        let a0y = meanAy / a0Norm
        let a0z = meanAz / a0Norm

        let roll0 = atan2(a0y, a0z)
        let pitch0 = atan2(-a0x, sqrt(a0y * a0y + a0z * a0z))

        let gxBias = mean(whereMask: maskQuiet, values: gx)
        let gyBias = mean(whereMask: maskQuiet, values: gy)
        let gzBias = mean(whereMask: maskQuiet, values: gz)

        var rollC = Array(repeating: 0.0, count: n)
        var pitchC = Array(repeating: 0.0, count: n)
        var yawC = Array(repeating: 0.0, count: n)

        rollC[0] = roll0
        pitchC[0] = pitch0
        yawC[0] = 0.0

        for i in 1..<n {
            // If this row is still somehow invalid, just carry forward last good state
            guard ax[i].isFinite, ay[i].isFinite, az[i].isFinite,
                  gx[i].isFinite, gy[i].isFinite, gz[i].isFinite else {
                rollC[i] = rollC[i - 1]
                pitchC[i] = pitchC[i - 1]
                yawC[i] = yawC[i - 1]
                continue
            }

            let norm = sqrt(ax[i] * ax[i] + ay[i] * ay[i] + az[i] * az[i])

            let axn: Double
            let ayn: Double
            let azn: Double
            if norm > 1e-9, norm.isFinite {
                axn = ax[i] / norm
                ayn = ay[i] / norm
                azn = az[i] / norm
            } else {
                // carry forward instead of poisoning downstream
                rollC[i] = rollC[i - 1]
                pitchC[i] = pitchC[i - 1]
                yawC[i] = yawC[i - 1]
                continue
            }

            let rollAcc = atan2(ayn, azn)
            let pitchAcc = atan2(-axn, sqrt(ayn * ayn + azn * azn))

            let rollGyro = rollC[i - 1] + (gx[i] - gxBias) * dt[i]
            let pitchGyro = pitchC[i - 1] + (gy[i] - gyBias) * dt[i]
            let yawGyro = yawC[i - 1] + (gz[i] - gzBias) * dt[i]

            if norm > 0.8 && norm < 1.2 {
                rollC[i] = ALPHA * rollGyro + (1.0 - ALPHA) * rollAcc
                pitchC[i] = ALPHA * pitchGyro + (1.0 - ALPHA) * pitchAcc
            } else {
                rollC[i] = rollGyro
                pitchC[i] = pitchGyro
            }

            yawC[i] = yawGyro

            if !rollC[i].isFinite { rollC[i] = rollC[i - 1] }
            if !pitchC[i].isFinite { pitchC[i] = pitchC[i - 1] }
            if !yawC[i].isFinite { yawC[i] = yawC[i - 1] }
        }

        // ==========================================================
        // 2) MAHONY IMU FUSION
        // ==========================================================
        var q0m = 1.0
        var q1m = 0.0
        var q2m = 0.0
        var q3m = 0.0

        var mahonyQ0 = Array(repeating: 0.0, count: n)
        var mahonyQ1 = Array(repeating: 0.0, count: n)
        var mahonyQ2 = Array(repeating: 0.0, count: n)
        var mahonyQ3 = Array(repeating: 0.0, count: n)

        mahonyQ0[0] = q0m
        mahonyQ1[0] = q1m
        mahonyQ2[0] = q2m
        mahonyQ3[0] = q3m

        var rollM = Array(repeating: 0.0, count: n)
        var pitchM = Array(repeating: 0.0, count: n)
        var yawM = Array(repeating: 0.0, count: n)

        var exInt = 0.0
        var eyInt = 0.0
        var ezInt = 0.0

        for i in 1..<n {
            guard ax[i].isFinite, ay[i].isFinite, az[i].isFinite,
                  gx[i].isFinite, gy[i].isFinite, gz[i].isFinite else {
                mahonyQ0[i] = q0m
                mahonyQ1[i] = q1m
                mahonyQ2[i] = q2m
                mahonyQ3[i] = q3m
                rollM[i] = rollM[i - 1]
                pitchM[i] = pitchM[i - 1]
                yawM[i] = yawM[i - 1]
                continue
            }

            let norm = sqrt(ax[i] * ax[i] + ay[i] * ay[i] + az[i] * az[i])
            if !norm.isFinite || norm < 1e-9 {
                mahonyQ0[i] = q0m
                mahonyQ1[i] = q1m
                mahonyQ2[i] = q2m
                mahonyQ3[i] = q3m
                rollM[i] = rollM[i - 1]
                pitchM[i] = pitchM[i - 1]
                yawM[i] = yawM[i - 1]
                continue
            }

            let axn = ax[i] / norm
            let ayn = ay[i] / norm
            let azn = az[i] / norm

            let vx = 2.0 * (q1m * q3m - q0m * q2m)
            let vy = 2.0 * (q0m * q1m + q2m * q3m)
            let vz = q0m * q0m - q1m * q1m - q2m * q2m + q3m * q3m

            let ex = (ayn * vz - azn * vy)
            let ey = (azn * vx - axn * vz)
            let ez = (axn * vy - ayn * vx)

            guard ex.isFinite, ey.isFinite, ez.isFinite else {
                mahonyQ0[i] = q0m
                mahonyQ1[i] = q1m
                mahonyQ2[i] = q2m
                mahonyQ3[i] = q3m
                rollM[i] = rollM[i - 1]
                pitchM[i] = pitchM[i - 1]
                yawM[i] = yawM[i - 1]
                continue
            }

            exInt += ex * Ki * dt[i]
            eyInt += ey * Ki * dt[i]
            ezInt += ez * Ki * dt[i]

            let gxCorr = gx[i] + Kp * ex + exInt
            let gyCorr = gy[i] + Kp * ey + eyInt
            let gzCorr = gz[i] + Kp * ez + ezInt

            let qDot0 = 0.5 * (-q1m * gxCorr - q2m * gyCorr - q3m * gzCorr)
            let qDot1 = 0.5 * ( q0m * gxCorr + q2m * gzCorr - q3m * gyCorr)
            let qDot2 = 0.5 * ( q0m * gyCorr - q1m * gzCorr + q3m * gxCorr)
            let qDot3 = 0.5 * ( q0m * gzCorr + q1m * gyCorr - q2m * gxCorr)

            q0m += qDot0 * dt[i]
            q1m += qDot1 * dt[i]
            q2m += qDot2 * dt[i]
            q3m += qDot3 * dt[i]

            let normQ = sqrt(q0m * q0m + q1m * q1m + q2m * q2m + q3m * q3m)
            if !normQ.isFinite || normQ < 1e-9 {
                // revert to last good quaternion
                q0m = mahonyQ0[i - 1]
                q1m = mahonyQ1[i - 1]
                q2m = mahonyQ2[i - 1]
                q3m = mahonyQ3[i - 1]
            } else {
                q0m /= normQ
                q1m /= normQ
                q2m /= normQ
                q3m /= normQ
            }

            mahonyQ0[i] = q0m
            mahonyQ1[i] = q1m
            mahonyQ2[i] = q2m
            mahonyQ3[i] = q3m

            let r = atan2(2.0 * (q0m * q1m + q2m * q3m), 1.0 - 2.0 * (q1m * q1m + q2m * q2m))
            let p = asin(clamp(2.0 * (q0m * q2m - q3m * q1m), min: -1.0, max: 1.0))
            let y = atan2(2.0 * (q0m * q3m + q1m * q2m), 1.0 - 2.0 * (q2m * q2m + q3m * q3m))

            rollM[i] = r.isFinite ? r : rollM[i - 1]
            pitchM[i] = p.isFinite ? p : pitchM[i - 1]
            yawM[i] = y.isFinite ? y : yawM[i - 1]
        }

        // carry row 0 from initial quaternion
        rollM[0] = 0.0
        pitchM[0] = 0.0
        yawM[0] = 0.0

        // ==========================================================
        // 3) MADGWICK IMU
        // ==========================================================
        var qg = [1.0, 0.0, 0.0, 0.0]

        var madgwickQ0 = Array(repeating: 0.0, count: n)
        var madgwickQ1 = Array(repeating: 0.0, count: n)
        var madgwickQ2 = Array(repeating: 0.0, count: n)
        var madgwickQ3 = Array(repeating: 0.0, count: n)

        madgwickQ0[0] = qg[0]
        madgwickQ1[0] = qg[1]
        madgwickQ2[0] = qg[2]
        madgwickQ3[0] = qg[3]

        var rollG = Array(repeating: 0.0, count: n)
        var pitchG = Array(repeating: 0.0, count: n)
        var yawG = Array(repeating: 0.0, count: n)

        for i in 1..<n {
            guard ax[i].isFinite, ay[i].isFinite, az[i].isFinite,
                  gx[i].isFinite, gy[i].isFinite, gz[i].isFinite else {
                madgwickQ0[i] = qg[0]
                madgwickQ1[i] = qg[1]
                madgwickQ2[i] = qg[2]
                madgwickQ3[i] = qg[3]
                rollG[i] = rollG[i - 1]
                pitchG[i] = pitchG[i - 1]
                yawG[i] = yawG[i - 1]
                continue
            }

            qg = madgwickUpdateIMU(
                q: qg,
                gx: gx[i],
                gy: gy[i],
                gz: gz[i],
                ax: ax[i],
                ay: ay[i],
                az: az[i],
                beta: beta,
                dt: dt[i]
            )

            let q0g = qg[0]
            let q1g = qg[1]
            let q2g = qg[2]
            let q3g = qg[3]

            madgwickQ0[i] = q0g
            madgwickQ1[i] = q1g
            madgwickQ2[i] = q2g
            madgwickQ3[i] = q3g

            let r = atan2(2.0 * (q0g * q1g + q2g * q3g), 1.0 - 2.0 * (q1g * q1g + q2g * q2g))
            let p = asin(clamp(2.0 * (q0g * q2g - q3g * q1g), min: -1.0, max: 1.0))
            let y = atan2(2.0 * (q0g * q3g + q1g * q2g), 1.0 - 2.0 * (q2g * q2g + q3g * q3g))

            rollG[i] = r.isFinite ? r : rollG[i - 1]
            pitchG[i] = p.isFinite ? p : pitchG[i - 1]
            yawG[i] = y.isFinite ? y : yawG[i - 1]
        }

        // ==========================================================
        // 4) LINEAR ACCEL
        // ==========================================================
        var linAx = Array(repeating: 0.0, count: n)
        var linAy = Array(repeating: 0.0, count: n)
        var linAz = Array(repeating: 0.0, count: n)
        var linMag = Array(repeating: 0.0, count: n)

        for i in 0..<n {
            let gEstX = -sin(pitchC[i])
            let gEstY = sin(rollC[i]) * cos(pitchC[i])
            let gEstZ = cos(rollC[i]) * cos(pitchC[i])

            let lx = (ax[i] - gEstX) * 9.81
            let ly = (ay[i] - gEstY) * 9.81
            let lz = (az[i] - gEstZ) * 9.81

            linAx[i] = lx.isFinite ? lx : (i > 0 ? linAx[i - 1] : 0.0)
            linAy[i] = ly.isFinite ? ly : (i > 0 ? linAy[i - 1] : 0.0)
            linAz[i] = lz.isFinite ? lz : (i > 0 ? linAz[i - 1] : 0.0)

            let lm = sqrt(linAx[i] * linAx[i] + linAy[i] * linAy[i] + linAz[i] * linAz[i])
            linMag[i] = lm.isFinite ? lm : (i > 0 ? linMag[i - 1] : 0.0)
        }

        let baseName = combinedURL.deletingPathExtension().lastPathComponent
            .replacingOccurrences(of: "_COMBINED", with: "")
        let outURL = outputDirectory.appendingPathComponent("\(baseName)_FUSION.csv")

        try writeFusionCSV(
            rows: sorted,
            time: time,
            dt: dt,
            rollC: rollC,
            pitchC: pitchC,
            yawC: yawC,
            rollM: rollM,
            pitchM: pitchM,
            yawM: yawM,
            rollG: rollG,
            pitchG: pitchG,
            yawG: yawG,
            mahonyQ0: mahonyQ0,
            mahonyQ1: mahonyQ1,
            mahonyQ2: mahonyQ2,
            mahonyQ3: mahonyQ3,
            madgwickQ0: madgwickQ0,
            madgwickQ1: madgwickQ1,
            madgwickQ2: madgwickQ2,
            madgwickQ3: madgwickQ3,
            linAx: linAx,
            linAy: linAy,
            linAz: linAz,
            linMag: linMag,
            to: outURL
        )

        return FusionResult(fusionCSVURL: outURL)
    }
}

// MARK: - CSV load / write

private extension SingleDeviceFusionProcessor {

    static func loadCombinedCSV(url: URL) throws -> [Row] {
        let text = try String(contentsOf: url, encoding: .utf8)
        let lines = text
            .components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

        guard lines.count >= 2 else { return [] }

        let header = parseCSVLine(lines[0])
        let index = Dictionary(uniqueKeysWithValues: header.enumerated().map { ($1, $0) })

        func value(_ fields: [String], _ key: String) -> String {
            guard let i = index[key], i < fields.count else { return "" }
            return fields[i]
        }

        var out: [Row] = []
        out.reserveCapacity(lines.count - 1)

        for line in lines.dropFirst() {
            let f = parseCSVLine(line)

            out.append(
                Row(
                    deviceName: value(f, "device_name"),
                    deviceId: UInt32(value(f, "device_id")) ?? 0,
                    sessionId: UInt32(value(f, "session_id")) ?? 0,
                    sequenceNumber: UInt32(value(f, "sequence_number")) ?? 0,
                    timestampMs: UInt32(value(f, "timestamp_ms")) ?? 0,
                    accX: Double(value(f, "acc_x")) ?? .nan,
                    accY: Double(value(f, "acc_y")) ?? .nan,
                    accZ: Double(value(f, "acc_z")) ?? .nan,
                    gyroX: Double(value(f, "gyro_x")) ?? .nan,
                    gyroY: Double(value(f, "gyro_y")) ?? .nan,
                    gyroZ: Double(value(f, "gyro_z")) ?? .nan,
                    magX: Double(value(f, "mag_x")) ?? .nan,
                    magY: Double(value(f, "mag_y")) ?? .nan,
                    magZ: Double(value(f, "mag_z")) ?? .nan
                )
            )
        }

        return out
    }

    static func parseCSVLine(_ line: String) -> [String] {
        var out: [String] = []
        var current = ""
        var inQuotes = false

        for ch in line {
            if ch == "\"" {
                inQuotes.toggle()
            } else if ch == "," && !inQuotes {
                out.append(current)
                current = ""
            } else {
                current.append(ch)
            }
        }

        out.append(current)
        return out
    }

    static func writeFusionCSV(
        rows: [Row],
        time: [Double],
        dt: [Double],
        rollC: [Double],
        pitchC: [Double],
        yawC: [Double],
        rollM: [Double],
        pitchM: [Double],
        yawM: [Double],
        rollG: [Double],
        pitchG: [Double],
        yawG: [Double],
        mahonyQ0: [Double],
        mahonyQ1: [Double],
        mahonyQ2: [Double],
        mahonyQ3: [Double],
        madgwickQ0: [Double],
        madgwickQ1: [Double],
        madgwickQ2: [Double],
        madgwickQ3: [Double],
        linAx: [Double],
        linAy: [Double],
        linAz: [Double],
        linMag: [Double],
        to url: URL
    ) throws {
        var lines: [String] = []
        lines.reserveCapacity(rows.count + 1)

        lines.append([
            "device_name","device_id","session_id","sequence_number","timestamp_ms",
            "acc_x","acc_y","acc_z","gyro_x","gyro_y","gyro_z","mag_x","mag_y","mag_z",
            "time","dt",
            "comp_roll_deg","comp_pitch_deg","comp_yaw_deg",
            "mahony_roll_deg","mahony_pitch_deg","mahony_yaw_deg",
            "madgwick_roll_deg","madgwick_pitch_deg","madgwick_yaw_deg",
            "mahony_q0","mahony_q1","mahony_q2","mahony_q3",
            "madgwick_q0","madgwick_q1","madgwick_q2","madgwick_q3",
            "lin_acc_x_ms2","lin_acc_y_ms2","lin_acc_z_ms2","lin_acc_mag_ms2"
        ].joined(separator: ","))

        for i in rows.indices {
            let r = rows[i]
            lines.append([
                csv(r.deviceName),
                "\(r.deviceId)",
                "\(r.sessionId)",
                "\(r.sequenceNumber)",
                "\(r.timestampMs)",
                fmt(accSafe(r.accX)),
                fmt(accSafe(r.accY)),
                fmt(accSafe(r.accZ)),
                fmt(accSafe(r.gyroX)),
                fmt(accSafe(r.gyroY)),
                fmt(accSafe(r.gyroZ)),
                fmt(accSafe(r.magX)),
                fmt(accSafe(r.magY)),
                fmt(accSafe(r.magZ)),
                fmt(time[i]),
                fmt(dt[i]),
                fmt(rad2deg(rollC[i])),
                fmt(rad2deg(pitchC[i])),
                fmt(rad2deg(yawC[i])),
                fmt(rad2deg(rollM[i])),
                fmt(rad2deg(pitchM[i])),
                fmt(rad2deg(yawM[i])),
                fmt(rad2deg(rollG[i])),
                fmt(rad2deg(pitchG[i])),
                fmt(rad2deg(yawG[i])),
                fmt(mahonyQ0[i]),
                fmt(mahonyQ1[i]),
                fmt(mahonyQ2[i]),
                fmt(mahonyQ3[i]),
                fmt(madgwickQ0[i]),
                fmt(madgwickQ1[i]),
                fmt(madgwickQ2[i]),
                fmt(madgwickQ3[i]),
                fmt(linAx[i]),
                fmt(linAy[i]),
                fmt(linAz[i]),
                fmt(linMag[i])
            ].joined(separator: ","))
        }

        try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
    }
}

// MARK: - Time helpers

private extension SingleDeviceFusionProcessor {

    static func buildTimeSeconds(from rows: [Row]) -> [Double] {
        guard let t0 = rows.first?.timestampMs else { return [] }
        return rows.map { Double($0.timestampMs - t0) / 1000.0 }
    }

    static func buildFixedDeltaTime(count: Int) -> [Double] {
        guard count > 0 else { return [] }
        let fixedDt = 1.0 / FS_HZ
        var dt = Array(repeating: fixedDt, count: count)
        dt[0] = 0.0
        return dt
    }
}

// MARK: - Missing-data helpers

private extension SingleDeviceFusionProcessor {

    static func fillMissingByNeighborAverage(_ x: inout [Double]) {
        guard !x.isEmpty else { return }

        let n = x.count

        // If everything is invalid, replace with zeros so filters still run.
        if !x.contains(where: { $0.isFinite }) {
            x = Array(repeating: 0.0, count: n)
            return
        }

        var prevValid = Array(repeating: Int?.none, count: n)
        var nextValid = Array(repeating: Int?.none, count: n)

        var last: Int? = nil
        for i in 0..<n {
            if x[i].isFinite { last = i }
            prevValid[i] = last
        }

        var next: Int? = nil
        for i in stride(from: n - 1, through: 0, by: -1) {
            if x[i].isFinite { next = i }
            nextValid[i] = next
        }

        for i in 0..<n {
            if x[i].isFinite { continue }

            let p = prevValid[i]
            let q = nextValid[i]

            switch (p, q) {
            case let (pp?, qq?) where pp != qq:
                x[i] = 0.5 * (x[pp] + x[qq])
            case let (pp?, _):
                x[i] = x[pp]
            case let (_, qq?):
                x[i] = x[qq]
            default:
                x[i] = 0.0
            }
        }
    }
}

// MARK: - Rolling helpers matching pandas(center=True,min_periods=1)

private extension SingleDeviceFusionProcessor {

    static func centeredRollingMean(_ x: [Double], window: Int) -> [Double] {
        guard !x.isEmpty else { return [] }
        let halfLeft = (window - 1) / 2
        let halfRight = window / 2

        var out = Array(repeating: 0.0, count: x.count)
        for i in x.indices {
            let lo = max(0, i - halfLeft)
            let hi = min(x.count - 1, i + halfRight)
            let slice = x[lo...hi].filter { $0.isFinite }

            if slice.isEmpty {
                out[i] = i > 0 ? out[i - 1] : 0.0
            } else {
                out[i] = slice.reduce(0.0, +) / Double(slice.count)
            }
        }
        return out
    }

    static func centeredRollingStd(_ x: [Double], window: Int) -> [Double] {
        guard !x.isEmpty else { return [] }
        let halfLeft = (window - 1) / 2
        let halfRight = window / 2

        var out = Array(repeating: 0.0, count: x.count)
        for i in x.indices {
            let lo = max(0, i - halfLeft)
            let hi = min(x.count - 1, i + halfRight)
            let slice = Array(x[lo...hi].filter { $0.isFinite })
            let mean = slice.isEmpty ? 0.0 : slice.reduce(0.0, +) / Double(slice.count)

            if slice.count <= 1 {
                out[i] = 0.0
            } else {
                let varSample = slice.reduce(0.0) { $0 + ($1 - mean) * ($1 - mean) } / Double(slice.count - 1)
                out[i] = sqrt(varSample)
            }
        }
        return out
    }

    static func centeredRollingRange(_ x: [Double], window: Int) -> [Double] {
        guard !x.isEmpty else { return [] }
        let halfLeft = (window - 1) / 2
        let halfRight = window / 2

        var out = Array(repeating: 0.0, count: x.count)
        for i in x.indices {
            let lo = max(0, i - halfLeft)
            let hi = min(x.count - 1, i + halfRight)
            let slice = Array(x[lo...hi].filter { $0.isFinite })
            let mn = slice.min() ?? 0.0
            let mx = slice.max() ?? 0.0
            out[i] = mx - mn
        }
        return out
    }

    static func computeAccMotionEnergy(_ x: [Double], win: Int, envelopeWeight: Double) -> [Double] {
        let std = centeredRollingStd(x, window: win)
        let env = centeredRollingRange(x, window: win)
        return zip(std, env).map { $0 + envelopeWeight * $1 }
    }
}

// MARK: - Math helpers

private extension SingleDeviceFusionProcessor {

    static func mean(whereMask mask: [Bool], values: [Double]) -> Double {
        var sum = 0.0
        var count = 0
        for i in values.indices where mask[i] && values[i].isFinite {
            sum += values[i]
            count += 1
        }
        return count > 0 ? sum / Double(count) : 0.0
    }

    static func nanArgMin(_ x: [Double]) -> Int {
        var bestIndex = 0
        var bestValue = Double.infinity
        for i in x.indices {
            let v = x[i]
            if !v.isFinite { continue }
            if v < bestValue {
                bestValue = v
                bestIndex = i
            }
        }
        return bestIndex
    }

    static func clamp(_ x: Double, min lo: Double, max hi: Double) -> Double {
        Swift.max(lo, Swift.min(hi, x))
    }

    static func deg2rad(_ x: Double) -> Double {
        x * .pi / 180.0
    }

    static func rad2deg(_ x: Double) -> Double {
        x * 180.0 / .pi
    }

    static func fmt(_ x: Double) -> String {
        x.isFinite ? String(format: "%.6f", x) : ""
    }

    static func csv(_ s: String) -> String {
        if s.contains(",") || s.contains("\"") || s.contains("\n") {
            return "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return s
    }

    static func accSafe(_ x: Double) -> Double {
        x.isFinite ? x : 0.0
    }
}

// MARK: - Madgwick helper

private extension SingleDeviceFusionProcessor {

    static func madgwickUpdateIMU(
        q: [Double],
        gx: Double,
        gy: Double,
        gz: Double,
        ax: Double,
        ay: Double,
        az: Double,
        beta: Double,
        dt: Double
    ) -> [Double] {
        guard gx.isFinite, gy.isFinite, gz.isFinite,
              ax.isFinite, ay.isFinite, az.isFinite,
              dt.isFinite else {
            return q
        }

        var q0 = q[0]
        var q1 = q[1]
        var q2 = q[2]
        var q3 = q[3]

        let norm = sqrt(ax * ax + ay * ay + az * az)
        if !norm.isFinite || norm < 1e-9 { return q }

        let axn = ax / norm
        let ayn = ay / norm
        let azn = az / norm

        let f1 = 2.0 * (q1 * q3 - q0 * q2) - axn
        let f2 = 2.0 * (q0 * q1 + q2 * q3) - ayn
        let f3 = 2.0 * (0.5 - q1 * q1 - q2 * q2) - azn

        var s0 = -2.0 * q2 * f1 + 2.0 * q1 * f2
        var s1 =  2.0 * q3 * f1 + 2.0 * q0 * f2 - 4.0 * q1 * f3
        var s2 = -2.0 * q0 * f1 + 2.0 * q3 * f2 - 4.0 * q2 * f3
        var s3 =  2.0 * q1 * f1 + 2.0 * q2 * f2

        let sNorm = sqrt(s0 * s0 + s1 * s1 + s2 * s2 + s3 * s3)
        if sNorm.isFinite && sNorm > 1e-9 {
            s0 /= sNorm
            s1 /= sNorm
            s2 /= sNorm
            s3 /= sNorm
        } else {
            return q
        }

        let qDot0 = 0.5 * (-q1 * gx - q2 * gy - q3 * gz) - beta * s0
        let qDot1 = 0.5 * ( q0 * gx + q2 * gz - q3 * gy) - beta * s1
        let qDot2 = 0.5 * ( q0 * gy - q1 * gz + q3 * gx) - beta * s2
        let qDot3 = 0.5 * ( q0 * gz + q1 * gy - q2 * gx) - beta * s3

        q0 += qDot0 * dt
        q1 += qDot1 * dt
        q2 += qDot2 * dt
        q3 += qDot3 * dt

        let qNorm = sqrt(q0 * q0 + q1 * q1 + q2 * q2 + q3 * q3)
        if qNorm.isFinite && qNorm > 1e-9 {
            q0 /= qNorm
            q1 /= qNorm
            q2 /= qNorm
            q3 /= qNorm
            return [q0, q1, q2, q3]
        } else {
            return q
        }
    }
}
