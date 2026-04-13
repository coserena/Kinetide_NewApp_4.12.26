//
//  TimeSyncProcessor.swift
//  SwimWare Connect
//

import Foundation

enum TimeSyncProcessor {

    struct SampleRow {
        let deviceName: String
        let deviceId: UInt32
        let sessionId: UInt32
        let sequenceNumber: UInt32
        let timestampMs: UInt32

        let accX: Double?
        let accY: Double?
        let accZ: Double?
        let gyroX: Double?
        let gyroY: Double?
        let gyroZ: Double?
        let magX: Double?
        let magY: Double?
        let magZ: Double?

        var timeS: Double = 0
    }

    struct SyncResult {
        let alignedCSVURL: URL
        let metaCSVURL: URL
    }

    struct Config {
        let targetHz: Double
        let refineConstantOffset: Bool
        let maxOffsetSeconds: Double
        let preferredFeatureNames: [String]
        let fillIsolatedMissingValues: Bool

        static let `default` = Config(
            targetHz: 50.0,
            refineConstantOffset: true,
            maxOffsetSeconds: 0.30,
            preferredFeatureNames: ["gyro_z", "gyro_y", "gyro_x"],
            fillIsolatedMissingValues: true
        )
    }

    struct AlignedRow {
        let timeS: Double

        let devAName: String
        let devAId: UInt32
        let devASessionId: UInt32
        let devAAccX: Double?
        let devAAccY: Double?
        let devAAccZ: Double?
        let devAGyroX: Double?
        let devAGyroY: Double?
        let devAGyroZ: Double?
        let devAMagX: Double?
        let devAMagY: Double?
        let devAMagZ: Double?

        let devBName: String
        let devBId: UInt32
        let devBSessionId: UInt32
        let devBAccX: Double?
        let devBAccY: Double?
        let devBAccZ: Double?
        let devBGyroX: Double?
        let devBGyroY: Double?
        let devBGyroZ: Double?
        let devBMagX: Double?
        let devBMagY: Double?
        let devBMagZ: Double?
    }

    struct DeviceFusionOutput {
        let compRollDeg: [Double]
        let compPitchDeg: [Double]
        let compYawDeg: [Double]

        let mahonyRollDeg: [Double]
        let mahonyPitchDeg: [Double]
        let mahonyYawDeg: [Double]

        let madgwickRollDeg: [Double]
        let madgwickPitchDeg: [Double]
        let madgwickYawDeg: [Double]

        let mahonyQ0: [Double]
        let mahonyQ1: [Double]
        let mahonyQ2: [Double]
        let mahonyQ3: [Double]

        let madgwickQ0: [Double]
        let madgwickQ1: [Double]
        let madgwickQ2: [Double]
        let madgwickQ3: [Double]

        let linAccX: [Double]
        let linAccY: [Double]
        let linAccZ: [Double]
        let linAccMag: [Double]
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

    static func processTwoRawFiles(
        rawURLs: [URL],
        swimKey: String,
        outputDirectory: URL,
        phoneStartUptimeS: Double,
        phoneStopUptimeS: Double,
        config: Config = .default
    ) throws -> SyncResult? {

        guard rawURLs.count == 2 else { return nil }
        guard phoneStopUptimeS > phoneStartUptimeS else { return nil }

        var datasets: [(url: URL, rows: [SampleRow])] = []

        for url in rawURLs {
            let rows = try loadRawCSV(url: url)
            guard !rows.isEmpty else { continue }
            datasets.append((url: url, rows: rows))
        }

        guard datasets.count == 2 else { return nil }

        var rowsA = prepareRows(datasets[0].rows)
        var rowsB = prepareRows(datasets[1].rows)

        if config.fillIsolatedMissingValues {
            rowsA = fillIsolatedMissingValues(rowsA)
            rowsB = fillIsolatedMissingValues(rowsB)
        }

        guard let durationA = rowsA.last?.timeS, durationA > 0,
              let durationB = rowsB.last?.timeS, durationB > 0 else {
            return nil
        }

        let phoneDuration = phoneStopUptimeS - phoneStartUptimeS

        // Map each device independently into phone time:
        // phone_time = a * device_time + b
        let aA = phoneDuration / durationA
        let bA = phoneStartUptimeS

        let aB = phoneDuration / durationB
        let bB = phoneStartUptimeS

        var mappedATime = rowsA.map { aA * $0.timeS + bA }
        var mappedBTime = rowsB.map { aB * $0.timeS + bB }

        if config.refineConstantOffset,
           let featureA = buildFeature(rows: rowsA, preferred: config.preferredFeatureNames),
           let featureB = buildFeature(rows: rowsB, preferred: config.preferredFeatureNames) {

            let overlapStart = max(mappedATime.first ?? phoneStartUptimeS,
                                   mappedBTime.first ?? phoneStartUptimeS)
            let overlapEnd = min(mappedATime.last ?? phoneStopUptimeS,
                                 mappedBTime.last ?? phoneStopUptimeS)

            if overlapEnd > overlapStart {
                let tMaster = makeMasterTime(start: overlapStart, end: overlapEnd, fs: config.targetHz)

                let aOnMaster = interpolate(
                    xSrc: mappedATime,
                    ySrc: featureA.values,
                    xDst: tMaster
                )

                let bOnMaster = interpolate(
                    xSrc: mappedBTime,
                    ySrc: featureB.values,
                    xDst: tMaster
                )

                let maxLagSamples = Int(round(config.maxOffsetSeconds * config.targetHz))
                let lagSamples = bestLag(ref: aOnMaster, x: bOnMaster, maxLagSamples: maxLagSamples)

                let residualShiftS = Double(lagSamples) / config.targetHz
                mappedBTime = mappedBTime.map { $0 - residualShiftS }
            }
        }

        let finalStart = max(mappedATime.first ?? phoneStartUptimeS,
                             mappedBTime.first ?? phoneStartUptimeS)
        let finalEnd = min(mappedATime.last ?? phoneStopUptimeS,
                           mappedBTime.last ?? phoneStopUptimeS)

        guard finalEnd > finalStart else { return nil }

        let tMaster = makeMasterTime(start: finalStart, end: finalEnd, fs: config.targetHz)

        let alignedRows = buildAlignedRows(
            rowsA: rowsA,
            rowsB: rowsB,
            mappedATime: mappedATime,
            mappedBTime: mappedBTime,
            masterTime: tMaster,
            phoneStartUptimeS: phoneStartUptimeS
        )

        let dateKey = todayKeyYMD()
        let alignedName = "\(dateKey)_\(sanitizeForFilename(swimKey))_ALIGNED.csv"
        let metaName = "\(dateKey)_\(sanitizeForFilename(swimKey))_ALIGNED_META.csv"

        let alignedURL = outputDirectory.appendingPathComponent(alignedName)
        let metaURL = outputDirectory.appendingPathComponent(metaName)

        try writeAlignedCSV(rows: alignedRows, to: alignedURL)
        try writeMetaCSV(
            rowsA: rowsA,
            rowsB: rowsB,
            scaleA: aA,
            offsetA: bA,
            scaleB: aB,
            offsetB: bB,
            phoneStartUptimeS: phoneStartUptimeS,
            phoneStopUptimeS: phoneStopUptimeS,
            to: metaURL
        )

        return SyncResult(
            alignedCSVURL: alignedURL,
            metaCSVURL: metaURL
        )
    }
}

// MARK: - CSV load / parse

private extension TimeSyncProcessor {

    static func loadRawCSV(url: URL) throws -> [SampleRow] {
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

        var out: [SampleRow] = []
        out.reserveCapacity(lines.count - 1)

        for line in lines.dropFirst() {
            let f = parseCSVLine(line)

            let row = SampleRow(
                deviceName: value(f, "device_name"),
                deviceId: UInt32(value(f, "device_id")) ?? 0,
                sessionId: UInt32(value(f, "session_id")) ?? 0,
                sequenceNumber: UInt32(value(f, "sequence_number")) ?? 0,
                timestampMs: UInt32(value(f, "timestamp_ms")) ?? 0,
                accX: parseDoubleOrNil(value(f, "acc_x")),
                accY: parseDoubleOrNil(value(f, "acc_y")),
                accZ: parseDoubleOrNil(value(f, "acc_z")),
                gyroX: parseDoubleOrNil(value(f, "gyro_x")),
                gyroY: parseDoubleOrNil(value(f, "gyro_y")),
                gyroZ: parseDoubleOrNil(value(f, "gyro_z")),
                magX: parseDoubleOrNil(value(f, "mag_x")),
                magY: parseDoubleOrNil(value(f, "mag_y")),
                magZ: parseDoubleOrNil(value(f, "mag_z"))
            )

            out.append(row)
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

    static func parseDoubleOrNil(_ s: String) -> Double? {
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return Double(trimmed)
    }
}

// MARK: - Preparation

private extension TimeSyncProcessor {

    static func prepareRows(_ rows: [SampleRow]) -> [SampleRow] {
        let sorted = rows.sorted {
            if $0.sessionId != $1.sessionId { return $0.sessionId < $1.sessionId }
            return $0.sequenceNumber < $1.sequenceNumber
        }

        guard let t0 = sorted.first?.timestampMs else { return [] }

        return sorted.map { row in
            var r = row
            r.timeS = Double(row.timestampMs - t0) / 1000.0
            return r
        }
    }

    static func fillIsolatedMissingValues(_ rows: [SampleRow]) -> [SampleRow] {
        guard rows.count >= 3 else { return rows }

        var out = rows

        func avg(_ a: Double?, _ b: Double?) -> Double? {
            guard let a, let b else { return nil }
            return 0.5 * (a + b)
        }

        for i in 1..<(rows.count - 1) {
            let prev = out[i - 1]
            let curr = out[i]
            let next = out[i + 1]

            out[i] = SampleRow(
                deviceName: curr.deviceName,
                deviceId: curr.deviceId,
                sessionId: curr.sessionId,
                sequenceNumber: curr.sequenceNumber,
                timestampMs: curr.timestampMs,
                accX: curr.accX ?? avg(prev.accX, next.accX),
                accY: curr.accY ?? avg(prev.accY, next.accY),
                accZ: curr.accZ ?? avg(prev.accZ, next.accZ),
                gyroX: curr.gyroX ?? avg(prev.gyroX, next.gyroX),
                gyroY: curr.gyroY ?? avg(prev.gyroY, next.gyroY),
                gyroZ: curr.gyroZ ?? avg(prev.gyroZ, next.gyroZ),
                magX: curr.magX ?? avg(prev.magX, next.magX),
                magY: curr.magY ?? avg(prev.magY, next.magY),
                magZ: curr.magZ ?? avg(prev.magZ, next.magZ),
                timeS: curr.timeS
            )
        }

        return out
    }
}

// MARK: - Feature building

private extension TimeSyncProcessor {

    struct FeatureSeries {
        let name: String
        let values: [Double]
    }

    static func buildFeature(rows: [SampleRow], preferred: [String]) -> FeatureSeries? {
        for name in preferred {
            let values = rows.map { value(named: name, from: $0) }
            if values.compactMap({ $0 }).count >= 10 {
                return FeatureSeries(
                    name: name,
                    values: values.map { $0 ?? .nan }
                )
            }
        }

        let gyroMag = rows.map { row -> Double in
            let gx = row.gyroX ?? .nan
            let gy = row.gyroY ?? .nan
            let gz = row.gyroZ ?? .nan
            if gx.isNaN || gy.isNaN || gz.isNaN { return .nan }
            return sqrt(gx * gx + gy * gy + gz * gz)
        }

        if gyroMag.filter({ !$0.isNaN }).count >= 10 {
            return FeatureSeries(name: "gyro_mag", values: gyroMag)
        }

        let accMag = rows.map { row -> Double in
            let ax = row.accX ?? .nan
            let ay = row.accY ?? .nan
            let az = row.accZ ?? .nan
            if ax.isNaN || ay.isNaN || az.isNaN { return .nan }
            return sqrt(ax * ax + ay * ay + az * az)
        }

        if accMag.filter({ !$0.isNaN }).count >= 10 {
            return FeatureSeries(name: "acc_mag", values: accMag)
        }

        return nil
    }

    static func value(named name: String, from row: SampleRow) -> Double? {
        switch name {
        case "acc_x": return row.accX
        case "acc_y": return row.accY
        case "acc_z": return row.accZ
        case "gyro_x": return row.gyroX
        case "gyro_y": return row.gyroY
        case "gyro_z": return row.gyroZ
        case "mag_x": return row.magX
        case "mag_y": return row.magY
        case "mag_z": return row.magZ
        default: return nil
        }
    }
}

// MARK: - Time sync math

private extension TimeSyncProcessor {

    static func makeMasterTime(start: Double, end: Double, fs: Double) -> [Double] {
        guard end > start else { return [] }
        let n = Int(floor((end - start) * fs)) + 1
        return (0..<n).map { start + Double($0) / fs }
    }

    static func interpolate(xSrc: [Double], ySrc: [Double], xDst: [Double]) -> [Double] {
        guard xSrc.count == ySrc.count, xSrc.count >= 2 else {
            return Array(repeating: .nan, count: xDst.count)
        }

        var out = Array(repeating: Double.nan, count: xDst.count)
        var j = 0

        for i in xDst.indices {
            let x = xDst[i]

            while j + 1 < xSrc.count && xSrc[j + 1] < x {
                j += 1
            }

            guard j + 1 < xSrc.count else { continue }

            let x0 = xSrc[j]
            let x1 = xSrc[j + 1]
            let y0 = ySrc[j]
            let y1 = ySrc[j + 1]

            if x < x0 || x > x1 { continue }
            if y0.isNaN || y1.isNaN { continue }
            if x1 <= x0 { continue }

            let alpha = (x - x0) / (x1 - x0)
            out[i] = y0 + alpha * (y1 - y0)
        }

        return out
    }

    static func bestLag(ref: [Double], x: [Double], maxLagSamples: Int) -> Int {
        guard !ref.isEmpty, ref.count == x.count else { return 0 }

        let a = demeanNaNToZero(ref)
        let b = demeanNaNToZero(x)

        var bestLag = 0
        var bestScore = -Double.infinity

        for lag in (-maxLagSamples)...maxLagSamples {
            var sum = 0.0

            for i in 0..<a.count {
                let j = i + lag
                if j >= 0 && j < b.count {
                    sum += a[i] * b[j]
                }
            }

            if sum > bestScore {
                bestScore = sum
                bestLag = lag
            }
        }

        return bestLag
    }

    static func demeanNaNToZero(_ x: [Double]) -> [Double] {
        let valid = x.filter { !$0.isNaN }
        let mean = valid.isEmpty ? 0.0 : valid.reduce(0, +) / Double(valid.count)
        return x.map { $0.isNaN ? 0.0 : ($0 - mean) }
    }
}

// MARK: - Aligned output build

private extension TimeSyncProcessor {

    static func buildAlignedRows(
        rowsA: [SampleRow],
        rowsB: [SampleRow],
        mappedATime: [Double],
        mappedBTime: [Double],
        masterTime: [Double],
        phoneStartUptimeS: Double
    ) -> [AlignedRow] {

        let aName = rowsA.first?.deviceName ?? "DeviceA"
        let bName = rowsB.first?.deviceName ?? "DeviceB"
        let aId = rowsA.first?.deviceId ?? 0
        let bId = rowsB.first?.deviceId ?? 0
        let aSession = rowsA.first?.sessionId ?? 0
        let bSession = rowsB.first?.sessionId ?? 0

        func interp(_ values: [Double?], _ x: [Double], _ dst: [Double]) -> [Double?] {
            let src = values.map { $0 ?? .nan }
            return interpolate(xSrc: x, ySrc: src, xDst: dst).map { $0.isNaN ? nil : $0 }
        }

        let aAccX = interp(rowsA.map(\.accX), mappedATime, masterTime)
        let aAccY = interp(rowsA.map(\.accY), mappedATime, masterTime)
        let aAccZ = interp(rowsA.map(\.accZ), mappedATime, masterTime)
        let aGyroX = interp(rowsA.map(\.gyroX), mappedATime, masterTime)
        let aGyroY = interp(rowsA.map(\.gyroY), mappedATime, masterTime)
        let aGyroZ = interp(rowsA.map(\.gyroZ), mappedATime, masterTime)
        let aMagX = interp(rowsA.map(\.magX), mappedATime, masterTime)
        let aMagY = interp(rowsA.map(\.magY), mappedATime, masterTime)
        let aMagZ = interp(rowsA.map(\.magZ), mappedATime, masterTime)

        let bAccX = interp(rowsB.map(\.accX), mappedBTime, masterTime)
        let bAccY = interp(rowsB.map(\.accY), mappedBTime, masterTime)
        let bAccZ = interp(rowsB.map(\.accZ), mappedBTime, masterTime)
        let bGyroX = interp(rowsB.map(\.gyroX), mappedBTime, masterTime)
        let bGyroY = interp(rowsB.map(\.gyroY), mappedBTime, masterTime)
        let bGyroZ = interp(rowsB.map(\.gyroZ), mappedBTime, masterTime)
        let bMagX = interp(rowsB.map(\.magX), mappedBTime, masterTime)
        let bMagY = interp(rowsB.map(\.magY), mappedBTime, masterTime)
        let bMagZ = interp(rowsB.map(\.magZ), mappedBTime, masterTime)

        var out: [AlignedRow] = []
        out.reserveCapacity(masterTime.count)

        for i in masterTime.indices {
            out.append(
                AlignedRow(
                    timeS: masterTime[i] - phoneStartUptimeS,

                    devAName: aName,
                    devAId: aId,
                    devASessionId: aSession,
                    devAAccX: aAccX[i],
                    devAAccY: aAccY[i],
                    devAAccZ: aAccZ[i],
                    devAGyroX: aGyroX[i],
                    devAGyroY: aGyroY[i],
                    devAGyroZ: aGyroZ[i],
                    devAMagX: aMagX[i],
                    devAMagY: aMagY[i],
                    devAMagZ: aMagZ[i],

                    devBName: bName,
                    devBId: bId,
                    devBSessionId: bSession,
                    devBAccX: bAccX[i],
                    devBAccY: bAccY[i],
                    devBAccZ: bAccZ[i],
                    devBGyroX: bGyroX[i],
                    devBGyroY: bGyroY[i],
                    devBGyroZ: bGyroZ[i],
                    devBMagX: bMagX[i],
                    devBMagY: bMagY[i],
                    devBMagZ: bMagZ[i]
                )
            )
        }

        return out
    }
}

// MARK: - Fusion

private extension TimeSyncProcessor {

    static func runFusionForAlignedDevice(
        time: [Double],
        accXMs2: [Double?],
        accYMs2: [Double?],
        accZMs2: [Double?],
        gyroXDps: [Double?],
        gyroYDps: [Double?],
        gyroZDps: [Double?]
    ) -> DeviceFusionOutput {

        let n = time.count
        let dt = buildDeltaTime(from: time)

        let accXRaw = accXMs2.map { $0 ?? .nan }
        let accYRaw = accYMs2.map { $0 ?? .nan }
        let accZRaw = accZMs2.map { $0 ?? .nan }

        let gyroXRaw = gyroXDps.map { $0 ?? .nan }
        let gyroYRaw = gyroYDps.map { $0 ?? .nan }
        let gyroZRaw = gyroZDps.map { $0 ?? .nan }

        // Accel (m/s^2 -> g)
        let ax = accXRaw.map { $0.isFinite ? ($0 / 9.81) : .nan }
        let ay = accYRaw.map { $0.isFinite ? ($0 / 9.81) : .nan }
        let az = accZRaw.map { $0.isFinite ? ($0 / 9.81) : .nan }

        // Gyro (deg/s -> rad/s)
        let gx = gyroXRaw.map { $0.isFinite ? deg2rad($0) : .nan }
        let gy = gyroYRaw.map { $0.isFinite ? deg2rad($0) : .nan }
        let gz = gyroZRaw.map { $0.isFinite ? deg2rad($0) : .nan }

        let actGyroX = gyroXRaw.map { $0.isFinite ? abs($0) : 0.0 }
        let actGyroY = gyroYRaw.map { $0.isFinite ? abs($0) : 0.0 }
        let actGyroZ = gyroZRaw.map { $0.isFinite ? abs($0) : 0.0 }

        let accXEnergyBase = accXRaw.map { $0.isFinite ? $0 : 0.0 }
        let accYEnergyBase = accYRaw.map { $0.isFinite ? $0 : 0.0 }
        let accZEnergyBase = accZRaw.map { $0.isFinite ? $0 : 0.0 }

        let ewin = max(3, Int(round(ENERGY_WIN_SECONDS * FS_HZ)))
        let accXEnergy = computeAccMotionEnergy(accXEnergyBase, win: ewin, envelopeWeight: ENVELOPE_WEIGHT)
        let accZEnergy = computeAccMotionEnergy(accZEnergyBase, win: ewin, envelopeWeight: ENVELOPE_WEIGHT)

        var actAccXZ = Array(repeating: 0.0, count: n)
        var actAccY = Array(repeating: 0.0, count: n)
        var activityRaw = Array(repeating: 0.0, count: n)

        for i in 0..<n {
            actAccXZ[i] = 0.5 * (accXEnergy[i] * ACC_X_SCALE + accZEnergy[i] * ACC_Z_SCALE)
            actAccY[i] = abs(accYEnergyBase[i] - ACC_Y_BASELINE) * ACC_Y_SCALE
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
            let axv = ax[i]
            let ayv = ay[i]
            let azv = az[i]
            if !axv.isFinite || !ayv.isFinite || !azv.isFinite { continue }

            let norm = sqrt(axv * axv + ayv * ayv + azv * azv)
            if norm > 1e-9 {
                aQuiet.append((axv / norm, ayv / norm, azv / norm))
            }
        }

        let meanAx = aQuiet.isEmpty ? 0.0 : aQuiet.map { $0.0 }.reduce(0.0, +) / Double(aQuiet.count)
        let meanAy = aQuiet.isEmpty ? 0.0 : aQuiet.map { $0.1 }.reduce(0.0, +) / Double(aQuiet.count)
        let meanAz = aQuiet.isEmpty ? 1.0 : aQuiet.map { $0.2 }.reduce(0.0, +) / Double(aQuiet.count)

        let a0Norm = max(1e-9, sqrt(meanAx * meanAx + meanAy * meanAy + meanAz * meanAz))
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

        if n > 0 {
            rollC[0] = roll0
            pitchC[0] = pitch0
            yawC[0] = 0.0
        }

        for i in 1..<n {
            let axv = ax[i]
            let ayv = ay[i]
            let azv = az[i]

            let norm = sqrt(
                (axv.isFinite ? axv : 0.0) * (axv.isFinite ? axv : 0.0) +
                (ayv.isFinite ? ayv : 0.0) * (ayv.isFinite ? ayv : 0.0) +
                (azv.isFinite ? azv : 0.0) * (azv.isFinite ? azv : 0.0)
            )

            let axn: Double
            let ayn: Double
            let azn: Double
            if norm > 1e-9, axv.isFinite, ayv.isFinite, azv.isFinite {
                axn = axv / norm
                ayn = ayv / norm
                azn = azv / norm
            } else {
                axn = 0.0
                ayn = 0.0
                azn = 0.0
            }

            let rollAcc = atan2(ayn, azn)
            let pitchAcc = atan2(-axn, sqrt(ayn * ayn + azn * azn))

            let gxVal = gx[i].isFinite ? gx[i] : 0.0
            let gyVal = gy[i].isFinite ? gy[i] : 0.0
            let gzVal = gz[i].isFinite ? gz[i] : 0.0

            let rollGyro = rollC[i - 1] + (gxVal - gxBias) * dt[i]
            let pitchGyro = pitchC[i - 1] + (gyVal - gyBias) * dt[i]
            let yawGyro = yawC[i - 1] + (gzVal - gzBias) * dt[i]

            if norm > 0.8 && norm < 1.2 {
                rollC[i] = ALPHA * rollGyro + (1.0 - ALPHA) * rollAcc
                pitchC[i] = ALPHA * pitchGyro + (1.0 - ALPHA) * pitchAcc
            } else {
                rollC[i] = rollGyro
                pitchC[i] = pitchGyro
            }

            yawC[i] = yawGyro
        }

        var q0m = 1.0
        var q1m = 0.0
        var q2m = 0.0
        var q3m = 0.0

        var mahonyQ0 = Array(repeating: 0.0, count: n)
        var mahonyQ1 = Array(repeating: 0.0, count: n)
        var mahonyQ2 = Array(repeating: 0.0, count: n)
        var mahonyQ3 = Array(repeating: 0.0, count: n)

        if n > 0 {
            mahonyQ0[0] = q0m
            mahonyQ1[0] = q1m
            mahonyQ2[0] = q2m
            mahonyQ3[0] = q3m
        }

        var rollM = Array(repeating: 0.0, count: n)
        var pitchM = Array(repeating: 0.0, count: n)
        var yawM = Array(repeating: 0.0, count: n)

        var exInt = 0.0
        var eyInt = 0.0
        var ezInt = 0.0

        for i in 1..<n {
            let axv = ax[i]
            let ayv = ay[i]
            let azv = az[i]
            if !axv.isFinite || !ayv.isFinite || !azv.isFinite { continue }

            let norm = sqrt(axv * axv + ayv * ayv + azv * azv)
            if norm < 1e-9 { continue }

            let axn = axv / norm
            let ayn = ayv / norm
            let azn = azv / norm

            let vx = 2.0 * (q1m * q3m - q0m * q2m)
            let vy = 2.0 * (q0m * q1m + q2m * q3m)
            let vz = q0m * q0m - q1m * q1m - q2m * q2m + q3m * q3m

            let ex = (ayn * vz - azn * vy)
            let ey = (azn * vx - axn * vz)
            let ez = (axn * vy - ayn * vx)

            exInt += ex * Ki * dt[i]
            eyInt += ey * Ki * dt[i]
            ezInt += ez * Ki * dt[i]

            let gxVal = gx[i].isFinite ? gx[i] : 0.0
            let gyVal = gy[i].isFinite ? gy[i] : 0.0
            let gzVal = gz[i].isFinite ? gz[i] : 0.0

            let gxCorr = gxVal + Kp * ex + exInt
            let gyCorr = gyVal + Kp * ey + eyInt
            let gzCorr = gzVal + Kp * ez + ezInt

            let qDot0 = 0.5 * (-q1m * gxCorr - q2m * gyCorr - q3m * gzCorr)
            let qDot1 = 0.5 * ( q0m * gxCorr + q2m * gzCorr - q3m * gyCorr)
            let qDot2 = 0.5 * ( q0m * gyCorr - q1m * gzCorr + q3m * gxCorr)
            let qDot3 = 0.5 * ( q0m * gzCorr + q1m * gyCorr - q2m * gxCorr)

            q0m += qDot0 * dt[i]
            q1m += qDot1 * dt[i]
            q2m += qDot2 * dt[i]
            q3m += qDot3 * dt[i]

            let normQ = max(1e-9, sqrt(q0m * q0m + q1m * q1m + q2m * q2m + q3m * q3m))
            q0m /= normQ
            q1m /= normQ
            q2m /= normQ
            q3m /= normQ

            mahonyQ0[i] = q0m
            mahonyQ1[i] = q1m
            mahonyQ2[i] = q2m
            mahonyQ3[i] = q3m

            rollM[i] = atan2(2.0 * (q0m * q1m + q2m * q3m), 1.0 - 2.0 * (q1m * q1m + q2m * q2m))
            pitchM[i] = asin(clamp(2.0 * (q0m * q2m - q3m * q1m), min: -1.0, max: 1.0))
            yawM[i] = atan2(2.0 * (q0m * q3m + q1m * q2m), 1.0 - 2.0 * (q2m * q2m + q3m * q3m))
        }

        var qg = [1.0, 0.0, 0.0, 0.0]

        var madgwickQ0 = Array(repeating: 0.0, count: n)
        var madgwickQ1 = Array(repeating: 0.0, count: n)
        var madgwickQ2 = Array(repeating: 0.0, count: n)
        var madgwickQ3 = Array(repeating: 0.0, count: n)

        if n > 0 {
            madgwickQ0[0] = qg[0]
            madgwickQ1[0] = qg[1]
            madgwickQ2[0] = qg[2]
            madgwickQ3[0] = qg[3]
        }

        var rollG = Array(repeating: 0.0, count: n)
        var pitchG = Array(repeating: 0.0, count: n)
        var yawG = Array(repeating: 0.0, count: n)

        for i in 1..<n {
            let gxVal = gx[i].isFinite ? gx[i] : 0.0
            let gyVal = gy[i].isFinite ? gy[i] : 0.0
            let gzVal = gz[i].isFinite ? gz[i] : 0.0
            let axVal = ax[i].isFinite ? ax[i] : 0.0
            let ayVal = ay[i].isFinite ? ay[i] : 0.0
            let azVal = az[i].isFinite ? az[i] : 0.0

            qg = madgwickUpdateIMU(
                q: qg,
                gx: gxVal,
                gy: gyVal,
                gz: gzVal,
                ax: axVal,
                ay: ayVal,
                az: azVal,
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

            rollG[i] = atan2(2.0 * (q0g * q1g + q2g * q3g), 1.0 - 2.0 * (q1g * q1g + q2g * q2g))
            pitchG[i] = asin(clamp(2.0 * (q0g * q2g - q3g * q1g), min: -1.0, max: 1.0))
            yawG[i] = atan2(2.0 * (q0g * q3g + q1g * q2g), 1.0 - 2.0 * (q2g * q2g + q3g * q3g))
        }

        var linAx = Array(repeating: 0.0, count: n)
        var linAy = Array(repeating: 0.0, count: n)
        var linAz = Array(repeating: 0.0, count: n)
        var linMag = Array(repeating: 0.0, count: n)

        for i in 0..<n {
            let axVal = ax[i].isFinite ? ax[i] : 0.0
            let ayVal = ay[i].isFinite ? ay[i] : 0.0
            let azVal = az[i].isFinite ? az[i] : 0.0

            let gEstX = -sin(pitchC[i])
            let gEstY = sin(rollC[i]) * cos(pitchC[i])
            let gEstZ = cos(rollC[i]) * cos(pitchC[i])

            linAx[i] = (axVal - gEstX) * 9.81
            linAy[i] = (ayVal - gEstY) * 9.81
            linAz[i] = (azVal - gEstZ) * 9.81
            linMag[i] = sqrt(linAx[i] * linAx[i] + linAy[i] * linAy[i] + linAz[i] * linAz[i])
        }

        return DeviceFusionOutput(
            compRollDeg: rollC.map(rad2deg),
            compPitchDeg: pitchC.map(rad2deg),
            compYawDeg: yawC.map(rad2deg),

            mahonyRollDeg: rollM.map(rad2deg),
            mahonyPitchDeg: pitchM.map(rad2deg),
            mahonyYawDeg: yawM.map(rad2deg),

            madgwickRollDeg: rollG.map(rad2deg),
            madgwickPitchDeg: pitchG.map(rad2deg),
            madgwickYawDeg: yawG.map(rad2deg),

            mahonyQ0: mahonyQ0,
            mahonyQ1: mahonyQ1,
            mahonyQ2: mahonyQ2,
            mahonyQ3: mahonyQ3,

            madgwickQ0: madgwickQ0,
            madgwickQ1: madgwickQ1,
            madgwickQ2: madgwickQ2,
            madgwickQ3: madgwickQ3,

            linAccX: linAx,
            linAccY: linAy,
            linAccZ: linAz,
            linAccMag: linMag
        )
    }

    static func buildDeltaTime(from time: [Double]) -> [Double] {
        guard !time.isEmpty else { return [] }
        var dt = Array(repeating: 1.0 / FS_HZ, count: time.count)
        dt[0] = 0.0

        for i in 1..<time.count {
            let raw = time[i] - time[i - 1]
            dt[i] = raw.isFinite && raw > 0 ? raw : (1.0 / FS_HZ)
        }
        return dt
    }
}

// MARK: - CSV writing

private extension TimeSyncProcessor {

    static func writeAlignedCSV(rows: [AlignedRow], to url: URL) throws {
        let time = rows.map(\.timeS)

        let devAFusion = runFusionForAlignedDevice(
            time: time,
            accXMs2: rows.map(\.devAAccX),
            accYMs2: rows.map(\.devAAccY),
            accZMs2: rows.map(\.devAAccZ),
            gyroXDps: rows.map(\.devAGyroX),
            gyroYDps: rows.map(\.devAGyroY),
            gyroZDps: rows.map(\.devAGyroZ)
        )

        let devBFusion = runFusionForAlignedDevice(
            time: time,
            accXMs2: rows.map(\.devBAccX),
            accYMs2: rows.map(\.devBAccY),
            accZMs2: rows.map(\.devBAccZ),
            gyroXDps: rows.map(\.devBGyroX),
            gyroYDps: rows.map(\.devBGyroY),
            gyroZDps: rows.map(\.devBGyroZ)
        )

        var lines: [String] = []
        lines.reserveCapacity(rows.count + 1)

        lines.append([
            "time_s",
            "devA_name","devA_device_id","devA_session_id",
            "devA_acc_x","devA_acc_y","devA_acc_z",
            "devA_gyro_x","devA_gyro_y","devA_gyro_z",
            "devA_mag_x","devA_mag_y","devA_mag_z",
            "devA_comp_roll_deg","devA_comp_pitch_deg","devA_comp_yaw_deg",
            "devA_mahony_roll_deg","devA_mahony_pitch_deg","devA_mahony_yaw_deg",
            "devA_madgwick_roll_deg","devA_madgwick_pitch_deg","devA_madgwick_yaw_deg",
            "devA_mahony_q0","devA_mahony_q1","devA_mahony_q2","devA_mahony_q3",
            "devA_madgwick_q0","devA_madgwick_q1","devA_madgwick_q2","devA_madgwick_q3",
            "devA_lin_acc_x_ms2","devA_lin_acc_y_ms2","devA_lin_acc_z_ms2","devA_lin_acc_mag_ms2",

            "devB_name","devB_device_id","devB_session_id",
            "devB_acc_x","devB_acc_y","devB_acc_z",
            "devB_gyro_x","devB_gyro_y","devB_gyro_z",
            "devB_mag_x","devB_mag_y","devB_mag_z",
            "devB_comp_roll_deg","devB_comp_pitch_deg","devB_comp_yaw_deg",
            "devB_mahony_roll_deg","devB_mahony_pitch_deg","devB_mahony_yaw_deg",
            "devB_madgwick_roll_deg","devB_madgwick_pitch_deg","devB_madgwick_yaw_deg",
            "devB_mahony_q0","devB_mahony_q1","devB_mahony_q2","devB_mahony_q3",
            "devB_madgwick_q0","devB_madgwick_q1","devB_madgwick_q2","devB_madgwick_q3",
            "devB_lin_acc_x_ms2","devB_lin_acc_y_ms2","devB_lin_acc_z_ms2","devB_lin_acc_mag_ms2"
        ].joined(separator: ","))

        for i in rows.indices {
            let r = rows[i]
            lines.append([
                fmt(r.timeS),

                csv(r.devAName), "\(r.devAId)", "\(r.devASessionId)",
                fmtOpt(r.devAAccX), fmtOpt(r.devAAccY), fmtOpt(r.devAAccZ),
                fmtOpt(r.devAGyroX), fmtOpt(r.devAGyroY), fmtOpt(r.devAGyroZ),
                fmtOpt(r.devAMagX), fmtOpt(r.devAMagY), fmtOpt(r.devAMagZ),
                fmt(devAFusion.compRollDeg[i]), fmt(devAFusion.compPitchDeg[i]), fmt(devAFusion.compYawDeg[i]),
                fmt(devAFusion.mahonyRollDeg[i]), fmt(devAFusion.mahonyPitchDeg[i]), fmt(devAFusion.mahonyYawDeg[i]),
                fmt(devAFusion.madgwickRollDeg[i]), fmt(devAFusion.madgwickPitchDeg[i]), fmt(devAFusion.madgwickYawDeg[i]),
                fmt(devAFusion.mahonyQ0[i]), fmt(devAFusion.mahonyQ1[i]), fmt(devAFusion.mahonyQ2[i]), fmt(devAFusion.mahonyQ3[i]),
                fmt(devAFusion.madgwickQ0[i]), fmt(devAFusion.madgwickQ1[i]), fmt(devAFusion.madgwickQ2[i]), fmt(devAFusion.madgwickQ3[i]),
                fmt(devAFusion.linAccX[i]), fmt(devAFusion.linAccY[i]), fmt(devAFusion.linAccZ[i]), fmt(devAFusion.linAccMag[i]),

                csv(r.devBName), "\(r.devBId)", "\(r.devBSessionId)",
                fmtOpt(r.devBAccX), fmtOpt(r.devBAccY), fmtOpt(r.devBAccZ),
                fmtOpt(r.devBGyroX), fmtOpt(r.devBGyroY), fmtOpt(r.devBGyroZ),
                fmtOpt(r.devBMagX), fmtOpt(r.devBMagY), fmtOpt(r.devBMagZ),
                fmt(devBFusion.compRollDeg[i]), fmt(devBFusion.compPitchDeg[i]), fmt(devBFusion.compYawDeg[i]),
                fmt(devBFusion.mahonyRollDeg[i]), fmt(devBFusion.mahonyPitchDeg[i]), fmt(devBFusion.mahonyYawDeg[i]),
                fmt(devBFusion.madgwickRollDeg[i]), fmt(devBFusion.madgwickPitchDeg[i]), fmt(devBFusion.madgwickYawDeg[i]),
                fmt(devBFusion.mahonyQ0[i]), fmt(devBFusion.mahonyQ1[i]), fmt(devBFusion.mahonyQ2[i]), fmt(devBFusion.mahonyQ3[i]),
                fmt(devBFusion.madgwickQ0[i]), fmt(devBFusion.madgwickQ1[i]), fmt(devBFusion.madgwickQ2[i]), fmt(devBFusion.madgwickQ3[i]),
                fmt(devBFusion.linAccX[i]), fmt(devBFusion.linAccY[i]), fmt(devBFusion.linAccZ[i]), fmt(devBFusion.linAccMag[i])
            ].joined(separator: ","))
        }

        try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    static func writeMetaCSV(
        rowsA: [SampleRow],
        rowsB: [SampleRow],
        scaleA: Double,
        offsetA: Double,
        scaleB: Double,
        offsetB: Double,
        phoneStartUptimeS: Double,
        phoneStopUptimeS: Double,
        to url: URL
    ) throws {
        var lines: [String] = []
        lines.append("role,device_name,device_id,session_id,duration_s,scale_a,offset_b_s,phone_start_uptime_s,phone_stop_uptime_s")

        if let a0 = rowsA.first, let a1 = rowsA.last {
            lines.append([
                "deviceA",
                csv(a0.deviceName),
                "\(a0.deviceId)",
                "\(a0.sessionId)",
                fmt(a1.timeS),
                fmt(scaleA),
                fmt(offsetA),
                fmt(phoneStartUptimeS),
                fmt(phoneStopUptimeS)
            ].joined(separator: ","))
        }

        if let b0 = rowsB.first, let b1 = rowsB.last {
            lines.append([
                "deviceB",
                csv(b0.deviceName),
                "\(b0.deviceId)",
                "\(b0.sessionId)",
                fmt(b1.timeS),
                fmt(scaleB),
                fmt(offsetB),
                fmt(phoneStartUptimeS),
                fmt(phoneStopUptimeS)
            ].joined(separator: ","))
        }

        try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    static func fmt(_ x: Double) -> String {
        x.isFinite ? String(format: "%.6f", x) : ""
    }

    static func fmtOpt(_ x: Double?) -> String {
        guard let x else { return "" }
        return fmt(x)
    }

    static func csv(_ s: String) -> String {
        if s.contains(",") || s.contains("\"") || s.contains("\n") {
            return "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return s
    }

    static func sanitizeForFilename(_ s: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        let cleaned = s.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        return String(cleaned).replacingOccurrences(of: "__", with: "_")
    }

    static func todayKeyYMD() -> String {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: Date())
    }
}

// MARK: - Rolling helpers

private extension TimeSyncProcessor {

    static func centeredRollingMean(_ x: [Double], window: Int) -> [Double] {
        guard !x.isEmpty else { return [] }
        let halfLeft = (window - 1) / 2
        let halfRight = window / 2

        var out = Array(repeating: 0.0, count: x.count)
        for i in x.indices {
            let lo = max(0, i - halfLeft)
            let hi = min(x.count - 1, i + halfRight)
            let slice = x[lo...hi]
            out[i] = slice.reduce(0.0, +) / Double(slice.count)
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
            let slice = Array(x[lo...hi])
            let mean = slice.reduce(0.0, +) / Double(slice.count)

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
            let slice = x[lo...hi]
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

private extension TimeSyncProcessor {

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
            if v.isNaN { continue }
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
        var q0 = q[0]
        var q1 = q[1]
        var q2 = q[2]
        var q3 = q[3]

        let norm = sqrt(ax * ax + ay * ay + az * az)
        if norm < 1e-9 { return q }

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
        if sNorm > 1e-9 {
            s0 /= sNorm
            s1 /= sNorm
            s2 /= sNorm
            s3 /= sNorm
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
        if qNorm > 1e-9 {
            q0 /= qNorm
            q1 /= qNorm
            q2 /= qNorm
            q3 /= qNorm
        }

        return [q0, q1, q2, q3]
    }
}
