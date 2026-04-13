//
//  AnalysisReport.swift
//  SwimWare Connect
//

import Foundation

struct AnalysisReport: Identifiable {
    let id = UUID()
    let filename: String
    let startedAt: Double?
    let stoppedAt: Double?
    let duration: Double?
    let laps: [Lap]
    let summary: String
    let rawLog: String

    struct Lap: Identifiable {
        let id = UUID()
        let index: Int
        let label: String
        let time: Double?
        let velocity_mps: Double?
        let pace50_s: Double?
        let turnTime_s: Double?
    }
}

final class AnalysisManager {

    // ===== Match Python constants (subset) =====
    private let FS: Double = 50.0
    private var DT: Double { 1.0 / FS }

    // Start/Finish (acc_y + mag_y)
    private let START_THR = -5.0
    private let START_POST_S = 4.0
    private let PUSH_P2P_MIN_uT = 40.0
    private let PUSH_WIN_S = 1.2
    private let FIN_THR = -5.0
    private let FIN_SEARCH_BACK_S = 12.0
    private let FIN_DWELL_S = 0.20
    private let FIN_MAG_WIN_S = 1.5
    private let FIN_MAG_DROP_MIN = 5.0

    // Lap detection (mag_y)
    private let LAPS_WINDOW_S = 2.4
    private let LAPS_MAGY_THRESHOLD = 58.0
    private let LAPS_LOCKOUT_S = 8.0

    // Stroke coarse classification
    private let STROKE_LOCKOUT_S = 6.0
    private let GYRO_Y_PEAK_THRESH = 100.0
    private let GYRO_X_PEAK_THRESH = 80.0
    private let FREEBACK_MIN_PEAKS = 4
    private let FLYBREAST_MIN_PEAKS = 6

    // Break detection
    private let BREAK_WINDOW_S = 2.0
    private let BREAK_ACC_Y_THRESH = -8.0

    // --- public API ---
    func analyze(url: URL, poolChoice: Character = "B") -> AnalysisReport {
        guard let csv = try? String(contentsOf: url), !csv.isEmpty else {
            return AnalysisReport(
                filename: url.lastPathComponent,
                startedAt: nil,
                stoppedAt: nil,
                duration: nil,
                laps: [],
                summary: "No data",
                rawLog: "Could not read CSV."
            )
        }

        let allLines = csv.split(whereSeparator: \.isNewline).map(String.init)
        let lines = allLines.filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("#") }

        guard let headerLine = lines.first else {
            return AnalysisReport(
                filename: url.lastPathComponent,
                startedAt: nil,
                stoppedAt: nil,
                duration: nil,
                laps: [],
                summary: "No header",
                rawLog: "CSV missing header."
            )
        }

        let headers = parseCSVLine(headerLine).map { $0.trimmingCharacters(in: .whitespaces) }
        let rows = lines.dropFirst().map(parseCSVLine)

        if headers.isEmpty || rows.isEmpty {
            return AnalysisReport(
                filename: url.lastPathComponent,
                startedAt: nil,
                stoppedAt: nil,
                duration: nil,
                laps: [],
                summary: "No usable rows",
                rawLog: "CSV missing data rows."
            )
        }

        let lowerHeaders = headers.map { $0.lowercased() }
        let lmap = Dictionary(uniqueKeysWithValues: zip(lowerHeaders, headers))
        let idxMap = Dictionary(uniqueKeysWithValues: headers.enumerated().map { ($1, $0) })

        func resolve(_ candidates: [String]) -> String? {
            for c in candidates {
                if let key = lmap[c.lowercased()] { return key }
            }
            return nil
        }

        // New + old schema support
        let timeCol = resolve(["time"])
        let timestampMsCol = resolve(["timestamp_ms", "timestampms", "time_stamp_ms", "timestamp"])
        let sequenceCol = resolve(["sequence_number", "sequencenumber", "sequence"])
        let deviceIdCol = resolve(["device_id", "deviceid"])
        let deviceNameCol = resolve(["device_name", "devicename"])

        guard
            let accyCol = resolve(["acc_y","accy","ay","accelerometer_y","accel_y","acc y"]),
            let acczCol = resolve(["acc_z","accz","az","accelerometer_z","accel_z","acc z"]),
            let gyroxCol = resolve(["gyro_x","gyrox","gx","gyro x","gyrx(deg/s)","wx"]),
            let gyroyCol = resolve(["gyro_y","gyroy","gy","gyro y","gyry(deg/s)","wy"]),
            let gyrozCol = resolve(["gyro_z","gyroz","gz","gyro z","gyrz(deg/s)","wz"]),
            let magyCol = resolve(["mag_y","magy","my","magnetometer_y","mag y (uT)","mag[y]"]),
            let magzCol = resolve(["mag_z","magz","mz","magnetometer_z","mag z (uT)","mag[z]"])
        else {
            return AnalysisReport(
                filename: url.lastPathComponent,
                startedAt: nil,
                stoppedAt: nil,
                duration: nil,
                laps: [],
                summary: "Missing required columns",
                rawLog: "Expected columns like acc_y, acc_z, gyro_x/y/z, mag_y, mag_z and either time or timestamp_ms."
            )
        }

        // If this is a combined multi-device CSV, analyze the first device stream.
        var selectedDeviceId: String? = nil
        var selectedDeviceName: String? = nil
        if let deviceIdCol,
           let didx = idxMap[deviceIdCol] {
            for row in rows {
                if didx < row.count {
                    let value = row[didx].trimmingCharacters(in: .whitespaces)
                    if !value.isEmpty {
                        selectedDeviceId = value
                        break
                    }
                }
            }
            if let selectedDeviceId,
               let deviceNameCol,
               let nidx = idxMap[deviceNameCol] {
                for row in rows {
                    if didx < row.count, nidx < row.count, row[didx].trimmingCharacters(in: .whitespaces) == selectedDeviceId {
                        let n = row[nidx].trimmingCharacters(in: .whitespaces)
                        if !n.isEmpty {
                            selectedDeviceName = n
                            break
                        }
                    }
                }
            }
        }

        let filteredRows: [[String]]
        if let selectedDeviceId,
           let deviceIdCol,
           let didx = idxMap[deviceIdCol] {
            filteredRows = rows.filter { row in
                didx < row.count && row[didx].trimmingCharacters(in: .whitespaces) == selectedDeviceId
            }
        } else {
            filteredRows = Array(rows)
        }

        if filteredRows.count < 10 {
            return AnalysisReport(
                filename: url.lastPathComponent,
                startedAt: nil,
                stoppedAt: nil,
                duration: nil,
                laps: [],
                summary: "Not enough samples",
                rawLog: "Too few usable rows."
            )
        }

        func valueAt(_ row: [String], _ colName: String) -> String {
            guard let idx = idxMap[colName], idx < row.count else { return "" }
            return row[idx]
        }

        func columnDoubles(_ name: String, from sourceRows: [[String]]) -> [Double] {
            sourceRows.map { row in
                Double(valueAt(row, name)) ?? .nan
            }
        }

        // Build time vector
        let time: [Double]
        if let timeCol {
            time = columnDoubles(timeCol, from: filteredRows)
        } else if let timestampMsCol {
            let tsMs = columnDoubles(timestampMsCol, from: filteredRows)
            let finiteTs = tsMs.filter { $0.isFinite }
            if let t0 = finiteTs.first {
                time = tsMs.map { $0.isFinite ? (($0 - t0) / 1000.0) : .nan }
            } else {
                time = Array(0..<filteredRows.count).map { Double($0) * DT }
            }
        } else {
            time = Array(0..<filteredRows.count).map { Double($0) * DT }
        }

        let acc_y = columnDoubles(accyCol, from: filteredRows)
        let acc_z = columnDoubles(acczCol, from: filteredRows)
        let gyro_x = columnDoubles(gyroxCol, from: filteredRows)
        let gyro_y = columnDoubles(gyroyCol, from: filteredRows)
        let gyro_z = columnDoubles(gyrozCol, from: filteredRows)
        let mag_y = columnDoubles(magyCol, from: filteredRows)
        let mag_z = columnDoubles(magzCol, from: filteredRows)

        let N = time.count
        if N < 10 {
            return AnalysisReport(
                filename: url.lastPathComponent,
                startedAt: nil,
                stoppedAt: nil,
                duration: nil,
                laps: [],
                summary: "Not enough samples",
                rawLog: "Too few rows."
            )
        }

        let startStop = detectStartFinishAccYMagY(acc_y: acc_y, mag_y: mag_y)
        guard let startIdx = startStop.0, let stopIdx = startStop.1, stopIdx > startIdx else {
            var txt = ""
            if let selectedDeviceName {
                txt += "Device: \(selectedDeviceName)\n"
            } else if let selectedDeviceId {
                txt += "Device ID: \(selectedDeviceId)\n"
            }
            txt += """
            Swimming Start: Not detected
            Swimming Stop: Not detected
            Swim Duration: Not detected
            """
            return AnalysisReport(
                filename: url.lastPathComponent,
                startedAt: nil,
                stoppedAt: nil,
                duration: nil,
                laps: [],
                summary: "Start/Stop not detected",
                rawLog: txt
            )
        }

        let startTime = time[startIdx]
        let stopTime = time[stopIdx]
        let duration = stopTime - startTime

        let lapsStarts = detectLapsMagY(mag_y: mag_y, startIdx: startIdx, stopIdx: stopIdx)
        let baseLapStarts = [startIdx] + lapsStarts
        var L = baseLapStarts.count

        let labelsCoarse = classifyStrokeCoarse(
            gyro_x: gyro_x,
            gyro_y: gyro_y,
            lapStarts: baseLapStarts,
            stopIdx: stopIdx,
            nSamples: N
        )

        let labelsFB = refineFreeVsBack(
            acc_z: acc_z,
            lapStarts: baseLapStarts,
            coarse: labelsCoarse,
            stopIdx: stopIdx,
            nSamples: N
        )

        var labels = refineFlyVsBreastVotes(
            gyro_x: gyro_x,
            acc_y: acc_y,
            acc_z: acc_z,
            lapStarts: baseLapStarts,
            coarse: labelsFB,
            stopIdx: stopIdx,
            nSamples: N,
            fs: FS
        )

        let lapStartsFB = refinePushOffStartsMagY(
            mag_y: mag_y,
            lapStarts: baseLapStarts,
            labels: labels,
            stopIdx: stopIdx,
            nSamples: N
        )

        let (lapStartsRef, turnTimesFlyBreast) = refineOpenTurnStartsAndTimesFlyBreast(
            gyro_z: gyro_z,
            lapStarts: lapStartsFB,
            labels: labels,
            stopIdx: stopIdx,
            nSamples: N
        )

        let turnTimesFreeBack = computeTurnTimesFreeBack(
            gyro_x: gyro_x,
            refinedStarts: lapStartsRef,
            labels: labels,
            stopIdx: stopIdx,
            nSamples: N
        )

        let breakReps = detectBreakWindowsAccY(
            acc_y: acc_y,
            startIdx: startIdx,
            stopIdx: stopIdx
        )

        let slotToBreakRep = mapBreaksToSlots(
            breakReps: breakReps,
            lapStarts: lapStartsRef
        )

        L = lapStartsRef.count

        var effectiveStart = lapStartsRef
        var customEnd = Array<Double?>(repeating: nil, count: L)
        var breakInfo: [Int:(Int,Int,Double)] = [:]

        for (slot, bIdx) in slotToBreakRep {
            let priorK = slot - 2
            let nextK  = slot - 1
            let thr = (0 <= priorK && priorK < L && labels[priorK] == "Back") ? -3.0 : 0.0
            let leftBound  = (0 <= priorK && priorK < L) ? lapStartsRef[priorK] : 0
            let rightBound = stopIdx

            let iCrossL = lastUpCrossBefore(acc_y, idxFrom: bIdx, thr: thr, leftBound: leftBound)
            let lbPeak  = max(leftBound, (iCrossL ?? bIdx) - Int(round(3.0 * FS)))
            let iPeakL  = prevPeak(acc_y, uptoIdx: (iCrossL ?? bIdx), leftBound: lbPeak)
            let brkStart = iPeakL ?? iCrossL ?? bIdx

            let iCrossR = firstUpCrossAfter(acc_y, idxFrom: bIdx, thr: thr, rightBound: rightBound)
            let lb2Peak = max(bIdx, (iCrossR ?? (bIdx+1)) - Int(round(3.0 * FS)))
            let iPeakR  = prevPeak(acc_y, uptoIdx: (iCrossR ?? (bIdx+1)), leftBound: lb2Peak)
            var brkEnd = iPeakR ?? iCrossR ?? bIdx
            if brkEnd < brkStart { brkEnd = brkStart }

            breakInfo[slot] = (brkStart, brkEnd, Double(brkEnd - brkStart) * DT)

            if 0 <= priorK && priorK < L { customEnd[priorK] = Double(brkStart) }
            if 0 <= nextK  && nextK  < L { effectiveStart[nextK] = brkEnd }
        }

        if !effectiveStart.isEmpty { effectiveStart[0] = startIdx }

        var effectiveEnd: [Int] = []
        var lapTimesEff: [Double?] = []
        for k in 0..<L {
            let s = effectiveStart[k]
            var e = (k < L-1) ? effectiveStart[k+1] : stopIdx
            if let ce = customEnd[k] { e = min(e, Int(ce)) }
            effectiveEnd.append(e)
            lapTimesEff.append((e >= s) ? (time[e] - time[s]) : nil)
        }

        labels = reclassifyUnknownLapsWindow_swift(
            gyro_x: gyro_x,
            gyro_y: gyro_y,
            mag_z: mag_z,
            acc_y: acc_y,
            acc_z: acc_z,
            effStart: effectiveStart,
            effEnd: effectiveEnd,
            labels: labels
        )

        let poolLenM: Double = (poolChoice == "A") ? (25.0 * 0.9144) : (poolChoice == "B" ? 25.0 : 50.0)
        let fiftyMult: Double = (poolChoice == "C") ? 1.0 : 2.0

        func vel(_ lt: Double?) -> Double? {
            guard let lt, lt > 0 else { return nil }
            return poolLenM / lt
        }

        func pace50(_ lt: Double?) -> Double? {
            guard let lt, lt > 0 else { return nil }
            return lt * fiftyMult
        }

        func dropUnknown(_ lbl: String, _ lt: Double?) -> Bool {
            (lbl == "Unknown") && ((lt == nil) || (lt! < 8.0))
        }

        func velStr(_ lt: Double?) -> String {
            guard let lt, lt > 0 else { return "Velocity: N/A m/s" }
            return String(format: "Velocity: %.3f m/s", poolLenM/lt)
        }

        func pace50Str(_ lt: Double?) -> String {
            guard let lt, lt > 0 else { return "50 Pace: N/A s" }
            return String(format: "50 Pace: %.3f s", lt*fiftyMult)
        }

        var log = ""

        if let selectedDeviceName {
            log += "Device: \(selectedDeviceName)\n"
        } else if let selectedDeviceId {
            log += "Device ID: \(selectedDeviceId)\n"
        }

        if url.lastPathComponent.uppercased().contains("COMBINED") {
            log += "Note: combined multi-device file detected; analyzed the first device stream found.\n"
        }

        log += String(format: "Swimming Start: %.3f\n", startTime)
        log += String(format: "Swimming Stop: %.3f\n", stopTime)
        log += String(format: "Swim Duration: %.3f\n", duration)

        if L > 0 {
            if !dropUnknown(labels[0], lapTimesEff[0]) {
                let lt0 = lapTimesEff[0]
                let lt0Str = lt0 != nil ? String(format: "%.3f", lt0!) : "Not detected"
                log += "Lap 1: \(labels[0]), \(lt0Str), \(velStr(lt0)), \(pace50Str(lt0))\n"
            }

            if L >= 2 {
                for i in 2...L {
                    if let info = breakInfo[i] {
                        let (_, _, dur) = info
                        log += String(format: "Break %d: %.3f\n", i - 1, dur)
                    } else {
                        let lbl = labels[i-1]
                        let tt = (lbl == "Fly" || lbl == "Breast") ? turnTimesFlyBreast[i-1] : turnTimesFreeBack[i-1]
                        let ttStr = tt != nil ? String(format: "%.3f", tt!) : "Not detected"
                        log += "Turn Time (Lap \(i-1), \(i)): \(ttStr)\n"
                    }

                    let lblI = labels[i-1]
                    let ltI = lapTimesEff[i-1]
                    if !dropUnknown(lblI, ltI) {
                        let ltStr = ltI != nil ? String(format: "%.3f", ltI!) : "Not detected"
                        log += "Lap \(i): \(lblI), \(ltStr), \(velStr(ltI)), \(pace50Str(ltI))\n"
                    }
                }
            }

            if let info = breakInfo[L+1] {
                let (_, _, dur) = info
                log += String(format: "Break %d: %.3f\n", L, dur)
            }
        }

        log += "Swims:\n"

        let sortedSlots = slotToBreakRep.keys.sorted()
        var swimRanges: [(Int,Int)] = []
        var curStartLap = 1
        for s in sortedSlots {
            let endLap = s - 1
            if curStartLap <= endLap && endLap <= L {
                swimRanges.append((curStartLap, endLap))
            }
            curStartLap = s
        }
        if curStartLap <= L {
            swimRanges.append((curStartLap, L))
        }

        let unitLen = (poolChoice == "A") ? 25.0 : poolLenM
        let unitWord = (poolChoice == "A") ? "yard" : "m"

        func fmtDist(_ d: Double) -> String {
            abs(d - round(d)) < 1e-6 ? "\(Int(round(d))) \(unitWord)" : String(format: "%.2f \(unitWord)", d)
        }

        func fmtSwimTime(_ s: Double?) -> String {
            guard let s, s > 0 else { return "Not detected" }
            if s < 60 { return String(format: "%.3f seconds", s) }
            let m = Int(s/60)
            let r = s - Double(m)*60
            return "\(m) minutes " + String(format: "%.3f seconds", r)
        }

        for (idx, range) in swimRanges.enumerated() {
            let (lapA, lapB) = range
            let a = lapA - 1
            let b = lapB - 1

            var seq: [(Int,String)] = []
            for k in a...b {
                if !dropUnknown(labels[k], lapTimesEff[k]) {
                    seq.append((k, labels[k]))
                }
            }

            if seq.isEmpty {
                log += "  Swim \(idx+1): (no classified laps)\n"
                continue
            }

            var runs: [(String, Int)] = []
            var curStroke = seq[0].1
            var curCount = 1
            for (_, lbl) in seq.dropFirst() {
                if lbl == curStroke {
                    curCount += 1
                } else {
                    runs.append((curStroke, curCount))
                    curStroke = lbl
                    curCount = 1
                }
            }
            runs.append((curStroke, curCount))

            var swimTime = 0.0
            for (k, _) in seq {
                swimTime += (lapTimesEff[k] ?? 0.0)
            }

            if runs.count == 4 {
                let strokes = runs.map { $0.0 }
                let counts  = runs.map { $0.1 }
                if strokes == ["Fly","Back","Breast","Free"], Set(counts).count == 1 {
                    let imDist = Double(4 * counts[0]) * unitLen
                    log += "  Swim \(idx+1): \(fmtDist(imDist)) IM, \(fmtSwimTime(swimTime))\n"
                    continue
                }
            }

            let parts = runs.map { run -> String in
                let d = Double(run.1) * unitLen
                return "\(fmtDist(d)) \(run.0)"
            }.joined(separator: ", ")

            log += "  Swim \(idx+1): \(parts), \(fmtSwimTime(swimTime))\n"
        }

        var visibleIdx: [Int] = []
        for k in 0..<L {
            if !dropUnknown(labels[k], lapTimesEff[k]) { visibleIdx.append(k) }
        }

        let freeCt   = visibleIdx.filter { labels[$0] == "Free"   }.count
        let backCt   = visibleIdx.filter { labels[$0] == "Back"   }.count
        let flyCt    = visibleIdx.filter { labels[$0] == "Fly"    }.count
        let breastCt = visibleIdx.filter { labels[$0] == "Breast" }.count
        let totalCt  = visibleIdx.count

        let unitSummary = (poolChoice == "A") ? "yd" : "m"
        let unitLenSummary = (poolChoice == "A") ? 25.0 : poolLenM

        let freeDist    = Double(freeCt)   * unitLenSummary
        let backDist    = Double(backCt)   * unitLenSummary
        let flyDist     = Double(flyCt)    * unitLenSummary
        let breastDist  = Double(breastCt) * unitLenSummary
        let totalDist   = freeDist + backDist + flyDist + breastDist

        let mins = Int(duration / 60.0)
        let secs = duration - Double(mins) * 60.0
        log += "Swim Duration: \(mins) minutes " + String(format: "%.3f seconds\n", secs)
        log += String(format: "Total Distance: %.2f %@\n", totalDist, unitSummary)
        log += "Stroke Breakdown:\n"
        log += String(format: "  Freestyle: %.2f %@\n", freeDist, unitSummary)
        log += String(format: "  Backstroke: %.2f %@\n", backDist, unitSummary)
        log += String(format: "  Butterfly: %.2f %@\n", flyDist, unitSummary)
        log += String(format: "  Breaststroke: %.2f %@\n", breastDist, unitSummary)

        var lapsOut: [AnalysisReport.Lap] = []
        if L > 0 {
            if !dropUnknown(labels[0], lapTimesEff[0]) {
                let v = vel(lapTimesEff[0])
                let p = pace50(lapTimesEff[0])
                lapsOut.append(.init(index: 1, label: labels[0], time: lapTimesEff[0], velocity_mps: v, pace50_s: p, turnTime_s: nil))
            }

            if L >= 2 {
                for i in 2...L {
                    let lbl = labels[i-1]
                    let lt  = lapTimesEff[i-1]
                    if !dropUnknown(lbl, lt) {
                        let v = vel(lt)
                        let p = pace50(lt)
                        let tt = (lbl == "Fly" || lbl == "Breast") ? turnTimesFlyBreast[i-1] : turnTimesFreeBack[i-1]
                        lapsOut.append(.init(index: i, label: lbl, time: lt, velocity_mps: v, pace50_s: p, turnTime_s: tt))
                    }
                }
            }
        }

        let summaryPrefix: String
        if let selectedDeviceName {
            summaryPrefix = "\(selectedDeviceName) • "
        } else if let selectedDeviceId {
            summaryPrefix = "Device \(selectedDeviceId) • "
        } else {
            summaryPrefix = ""
        }

        let summary = summaryPrefix + String(
            format: "Total Distance: %.2f %@  •  Laps: %d (Free:%d Back:%d Fly:%d Breast:%d)",
            totalDist, unitSummary, totalCt, freeCt, backCt, flyCt, breastCt
        )

        return AnalysisReport(
            filename: url.lastPathComponent,
            startedAt: startTime,
            stoppedAt: stopTime,
            duration: duration,
            laps: lapsOut,
            summary: summary,
            rawLog: log
        )
    }

    // MARK: - CSV parsing

    private func parseCSVLine(_ line: String) -> [String] {
        var result: [String] = []
        var current = ""
        var inQuotes = false

        for char in line {
            if char == "\"" {
                inQuotes.toggle()
            } else if char == "," && !inQuotes {
                result.append(current)
                current = ""
            } else {
                current.append(char)
            }
        }
        result.append(current)
        return result
    }

    // MARK: - Helpers

    private func fmt(_ d: Double?) -> String {
        guard let d else { return "N/A" }
        return String(format: "%.3f", d)
    }

    private func detectStartFinishAccYMagY(acc_y: [Double], mag_y: [Double]) -> (Int?, Int?) {
        let N = acc_y.count
        if N < 5 { return (nil, nil) }
        let postN = Int(round(START_POST_S * FS))
        let pushN = Int(round(PUSH_WIN_S * FS))

        var startIdx: Int?
        if N >= 2 {
            for i in 1..<N {
                if acc_y[i-1] <= START_THR && acc_y[i] > START_THR {
                    let j2 = min(N, i + postN)
                    if j2 > i {
                        let meanPost = mean(acc_y, i, j2)
                        if meanPost > START_THR {
                            let k2 = min(N, i + pushN)
                            if k2 > i {
                                let p2p = (mag_y[i..<k2].max() ?? -Double.greatestFiniteMagnitude) -
                                          (mag_y[i..<k2].min() ?? Double.greatestFiniteMagnitude)
                                if p2p >= PUSH_P2P_MIN_uT {
                                    startIdx = i
                                    break
                                }
                            }
                        }
                    }
                }
            }
        }
        if startIdx == nil {
            for i in 1..<N {
                if acc_y[i-1] <= START_THR && acc_y[i] > START_THR {
                    startIdx = i
                    break
                }
            }
        }

        var finishIdx: Int?
        if startIdx != nil {
            let right = N - 1
            let left  = max(1, N - Int(round(FIN_SEARCH_BACK_S * FS)))
            let dwellN = Int(round(FIN_DWELL_S * FS))
            let magN   = Int(round(FIN_MAG_WIN_S * FS))
            var i = right
            while i > left {
                if acc_y[i-1] > FIN_THR && acc_y[i] <= FIN_THR {
                    let j2 = min(N, i + dwellN)
                    if j2 > i {
                        let pre0 = max(0, i - magN)
                        let post1 = min(N, i + magN)
                        let preMean  = mean(mag_y, pre0, i)
                        let postMean = mean(mag_y, i, post1)
                        if preMean.isFinite, postMean.isFinite, (preMean - postMean) >= FIN_MAG_DROP_MIN {
                            finishIdx = i
                            break
                        }
                    }
                }
                i -= 1
            }
        }
        if finishIdx == nil {
            var i = N - 1
            while i > 0 {
                if acc_y[i-1] > FIN_THR && acc_y[i] <= FIN_THR {
                    finishIdx = i
                    break
                }
                i -= 1
            }
        }
        return (startIdx, finishIdx)
    }

    private func detectLapsMagY(mag_y: [Double], startIdx: Int, stopIdx: Int) -> [Int] {
        let N = mag_y.count
        let W = Int(round(LAPS_WINDOW_S * FS))
        let LOCK = Int(round(LAPS_LOCKOUT_S * FS))
        guard N >= W else { return [] }
        var laps: [Int] = []
        var lastLap = startIdx
        var i = max(startIdx + LOCK, W - 1)
        while i <= stopIdx {
            let j = i - W + 1
            if j - lastLap >= LOCK {
                let window = Array(mag_y[j...i])
                let p2p = (window.max() ?? -1e9) - (window.min() ?? 1e9)
                if p2p > LAPS_MAGY_THRESHOLD {
                    let d = zip(window.dropFirst(), window).map { $0 - $1 }
                    let kRel = (d.enumerated().max(by: { abs($0.element) < abs($1.element) }))?.offset ?? 0
                    let k = j + kRel + 1
                    laps.append(k)
                    lastLap = k
                    i = lastLap + LOCK + W - 1
                    continue
                }
            }
            i += 1
        }
        return laps
    }

    private func classifyStrokeCoarse(gyro_x: [Double], gyro_y: [Double], lapStarts: [Int], stopIdx: Int, nSamples: Int) -> [String] {
        let LOCK = Int(round(STROKE_LOCKOUT_S * FS))
        var labels: [String] = []
        for (i, s) in lapStarts.enumerated() {
            let e = (i + 1 < lapStarts.count) ? lapStarts[i + 1] : stopIdx
            let a = s + LOCK
            let b = e
            if a >= b - 1 { labels.append("Unknown"); continue }
            let cY = countPeaks(gyro_y, a, b, thresh: GYRO_Y_PEAK_THRESH)
            let cX = countPeaks(gyro_x, a, b, thresh: GYRO_X_PEAK_THRESH)
            let fb = cY >= FREEBACK_MIN_PEAKS
            let fl = cX >= FLYBREAST_MIN_PEAKS
            if fb && !fl { labels.append("Free/Back") }
            else if fl && !fb { labels.append("Fly/Breast") }
            else if fb && fl {
                let rfb = Double(cY) / Double(FREEBACK_MIN_PEAKS)
                let rfl = Double(cX) / Double(FLYBREAST_MIN_PEAKS)
                labels.append(rfb >= rfl ? "Free/Back" : "Fly/Breast")
            } else {
                labels.append("Unknown")
            }
        }
        return labels
    }

    private func mean(_ x: [Double], _ a: Int, _ b: Int) -> Double {
        if b <= a { return .nan }
        var s = 0.0
        for i in a..<b { s += x[i] }
        return s / Double(b - a)
    }

    private func countPeaks(_ sig: [Double], _ a: Int, _ b: Int, thresh: Double) -> Int {
        if b - a < 3 { return 0 }
        var cnt = 0
        let lo = max(a + 1, 1)
        let hi = min(b - 1, sig.count - 1)
        if hi <= lo { return 0 }
        for i in lo...hi {
            if sig[i-1] < sig[i], sig[i] > sig[i+1], sig[i] > thresh {
                cnt += 1
            }
        }
        return cnt
    }

    private func refineFreeVsBack(acc_z: [Double],
                                  lapStarts: [Int],
                                  coarse: [String],
                                  stopIdx: Int,
                                  nSamples: Int,
                                  lockoutS: Double = 3.0,
                                  windowS: Double = 3.0) -> [String] {
        let lockN = Int(round(lockoutS * FS))
        let winN  = Int(round(windowS * FS))
        var out = coarse
        for i in 0..<lapStarts.count {
            guard i < out.count, out[i] == "Free/Back" else { continue }
            let s = lapStarts[i]
            let e = (i + 1 < lapStarts.count) ? lapStarts[i+1] : stopIdx
            let a = min(max(s + lockN, 0), nSamples)
            let b = min(max(a + winN, a), e)
            guard b > a, b <= acc_z.count else { continue }
            let m = mean(acc_z, a, b)
            if m.isFinite {
                out[i] = (m > 0) ? "Free" : (m < 0 ? "Back" : "Free/Back")
            }
        }
        return out
    }

    private func refineFlyVsBreastVotes(gyro_x: [Double], acc_y: [Double], acc_z: [Double],
                                        lapStarts: [Int], coarse: [String],
                                        stopIdx: Int, nSamples: Int, fs: Double) -> [String] {

        let lockoutS = 6.0, windowS = 5.0
        let gxQuietThr = 30.0, gxQuietFracThr = 0.33, gxLongestQuietThrS = 0.60
        let gxPeakMin = 70.0, gxMinDistS = 0.20
        let ayZCRthrHz = 1.30
        let azP2Pfly = 4.0, azP2Pbreast = 3.0

        func posPeaks(_ x: [Double], minHeight: Double, minDistSamples: Int) -> [Int] {
            if x.count < 3 { return [] }
            var cand: [Int] = []
            var last = -minDistSamples
            for i in 1..<(x.count-1) {
                if x[i-1] < x[i], x[i] > x[i+1], x[i] >= minHeight {
                    if i - last >= minDistSamples {
                        cand.append(i); last = i
                    } else if let lastIdx = cand.last, x[i] > x[lastIdx] {
                        cand[cand.count - 1] = i
                        last = i
                    }
                }
            }
            return cand
        }

        func zeroCrossRate(_ x: [Double], fs: Double) -> Double {
            guard x.count >= 2 else { return 0 }
            let mean = x.reduce(0,+) / Double(x.count)
            var s = x.map { $0 - mean }.map { $0 == 0 ? 0 : ($0 > 0 ? 1 : -1) }
            for i in 1..<s.count where s[i] == 0 { s[i] = s[i-1] }
            var crosses = 0
            for i in 1..<s.count {
                if (s[i-1] > 0 && s[i] < 0) || (s[i-1] < 0 && s[i] > 0) { crosses += 1 }
            }
            return Double(crosses) / (Double(x.count) / fs)
        }

        var out = coarse
        let lockN = Int(round(lockoutS * fs))
        let W     = Int(round(windowS * fs))
        let minDist = Int(round(gxMinDistS * fs))

        for i in 0..<lapStarts.count {
            guard i < out.count, out[i] == "Fly/Breast" else { continue }
            let s = lapStarts[i]
            let e = (i + 1 < lapStarts.count) ? lapStarts[i+1] : stopIdx

            var a = s + lockN
            var b = min(e, a + W)
            if b - a < max(20, Int(0.5 * fs)) {
                a = s + lockN
                b = e
            }
            guard b > a else { continue }

            let gx = Array(gyro_x[a..<b])
            let ay = Array(acc_y[a..<b])
            let az = Array(acc_z[a..<b])

            if gx.count < 3 || ay.count < 3 || az.count < 3 { continue }

            let gxAbs = gx.map { abs($0) }
            let quietFrac = Double(gxAbs.filter { $0 < gxQuietThr }.count) / Double(gxAbs.count)

            var longestQuietS = 0.0
            var run = 0
            for v in gxAbs {
                if v < gxQuietThr { run += 1 } else { run = 0 }
                longestQuietS = max(longestQuietS, Double(run) / fs)
            }

            let peaks = posPeaks(gx, minHeight: gxPeakMin, minDistSamples: minDist)
            let windowSec = Double(gx.count) / fs
            let cadenceHz = windowSec > 0 ? Double(peaks.count) / windowSec : 0.0

            let zcrAy = zeroCrossRate(ay, fs: fs)
            let p2pAz = (az.max() ?? 0) - (az.min() ?? 0)

            var breast = 0, fly = 0
            (quietFrac >= gxQuietFracThr) ? (breast += 1) : (fly += 1)
            (longestQuietS >= gxLongestQuietThrS) ? (breast += 1) : (fly += 1)
            if zcrAy >= ayZCRthrHz { fly += 1 } else { breast += 1 }
            if p2pAz >= azP2Pfly { fly += 1 } else if p2pAz <= azP2Pbreast { breast += 1 }

            if fly == breast {
                (cadenceHz >= 1.40) ? (fly += 1) : (breast += 1)
            }
            out[i] = (fly > breast) ? "Fly" : "Breast"
        }
        return out
    }

    private func detectBreakWindowsAccY(acc_y: [Double], startIdx: Int, stopIdx: Int) -> [Int] {
        let W = Int(round(BREAK_WINDOW_S * FS))
        guard acc_y.count >= W else { return [] }
        let s = max(0, startIdx)
        let e = max(stopIdx, s)

        var means: [Double] = []
        means.reserveCapacity(acc_y.count - W + 1)
        var windowSum = 0.0
        for i in 0..<W { windowSum += acc_y[i] }
        means.append(windowSum / Double(W))
        if acc_y.count > W {
            for i in W..<acc_y.count {
                windowSum += acc_y[i] - acc_y[i - W]
                means.append(windowSum / Double(W))
            }
        }

        let startMin = s
        let startMax = max(s, e - W + 1)

        var reps: [Int] = []
        var j = startMin
        while j <= startMax {
            if means[j] < BREAK_ACC_Y_THRESH {
                reps.append(j)
                repeat { j += 1 } while j <= startMax && means[j] < BREAK_ACC_Y_THRESH
            } else {
                j += 1
            }
        }
        return reps
    }

    private func mapBreaksToSlots(breakReps: [Int], lapStarts: [Int]) -> [Int:Int] {
        var seen = Set<Int>()
        var out: [Int:Int] = [:]
        for b in breakReps.sorted() {
            var jLap = lapStarts.count
            for (i, v) in lapStarts.enumerated() {
                if v > b { jLap = i; break }
            }
            let slot = jLap + 1
            if !seen.contains(slot) {
                seen.insert(slot)
                out[slot] = b
            }
        }
        return out
    }

    private func lastUpCrossBefore(_ sig: [Double], idxFrom: Int, thr: Double, leftBound: Int) -> Int? {
        let iStart = max(leftBound + 1, 1)
        var i = min(idxFrom, sig.count - 1)
        while i >= iStart {
            if sig[i-1] <= thr && sig[i] > thr { return i }
            i -= 1
        }
        return nil
    }

    private func firstUpCrossAfter(_ sig: [Double], idxFrom: Int, thr: Double, rightBound: Int) -> Int? {
        let iEnd = min(rightBound, sig.count - 1)
        var i = max(idxFrom + 1, 1)
        while i <= iEnd {
            if sig[i-1] <= thr && sig[i] > thr { return i }
            i += 1
        }
        return nil
    }

    private func prevPeak(_ sig: [Double], uptoIdx: Int, leftBound: Int) -> Int? {
        let lb = max(leftBound, 1)
        let ub = min(uptoIdx - 1, sig.count - 2)
        guard ub >= lb else { return nil }
        var i = ub
        while i >= lb {
            if sig[i-1] < sig[i] && sig[i] > sig[i+1] { return i }
            i -= 1
        }
        let w = Array(sig[lb...ub])
        if let k = w.enumerated().max(by: { $0.element < $1.element })?.offset { return lb + k }
        return nil
    }

    private let PUSHOFF_REFINE_WINDOW_S = 2.0
    private func refinePushOffStartsMagY(mag_y: [Double], lapStarts: [Int], labels: [String], stopIdx: Int, nSamples: Int) -> [Int] {
        let W = Int(round(PUSHOFF_REFINE_WINDOW_S * FS))
        var newStarts = lapStarts
        let upper = stopIdx
        for i in 0..<lapStarts.count {
            guard i < labels.count, labels[i] == "Free" || labels[i] == "Back" else { continue }
            let s = lapStarts[i]
            let left = max(0, s - W)
            let right = min(upper, s + W)
            guard right > left else { continue }
            let local = Array(mag_y[left...right])
            if let kRel = local.enumerated().max(by: { $0.element < $1.element })?.offset {
                let k = left + kRel
                newStarts[i] = k
            }
        }
        for i in 1..<newStarts.count where newStarts[i] <= newStarts[i-1] {
            newStarts[i] = min(newStarts[i-1] + 1, upper)
        }
        return newStarts
    }

    private let TURN_ZERO_WINDOW_S = 2.0
    private func lastNegToPosBefore(gx: [Double], idx: Int, maxWindowS: Double) -> Double? {
        let W = Int(round(maxWindowS * FS))
        let left = max(1, idx - W)
        var i = idx - 1
        while i > left {
            let v0 = gx[i-1], v1 = gx[i]
            if (v0 <= 0 && v1 > 0) || (v0 < 0 && v1 >= 0) {
                let t0 = Double(i-1) * DT, t1 = Double(i) * DT
                let alpha = (0 - v0) / (v1 - v0)
                return t0 + alpha * (t1 - t0)
            }
            i -= 1
        }
        return nil
    }

    private func firstPosToNegAfter(gx: [Double], idx: Int, maxWindowS: Double, nSamples: Int) -> Double? {
        let W = Int(round(maxWindowS * FS))
        let right = min(nSamples - 1, idx + W)
        var i = idx
        while i < right {
            let v0 = gx[i], v1 = gx[i+1]
            if (v0 >= 0 && v1 < 0) || (v0 > 0 && v1 <= 0) {
                let t0 = Double(i) * DT, t1 = Double(i+1) * DT
                let alpha = (0 - v0) / (v1 - v0)
                return t0 + alpha * (t1 - t0)
            }
            i += 1
        }
        return nil
    }

    private func computeTurnTimesFreeBack(gyro_x: [Double], refinedStarts: [Int], labels: [String], stopIdx: Int, nSamples: Int) -> [Double?] {
        var out = Array(repeating: Optional<Double>.none, count: refinedStarts.count)
        for i in 0..<refinedStarts.count where i > 0 && (labels[i] == "Free" || labels[i] == "Back") {
            let peakIdx = refinedStarts[i]
            if let tB = lastNegToPosBefore(gx: gyro_x, idx: peakIdx, maxWindowS: TURN_ZERO_WINDOW_S),
               let tA = firstPosToNegAfter(gx: gyro_x, idx: peakIdx, maxWindowS: TURN_ZERO_WINDOW_S, nSamples: nSamples),
               tA >= tB {
                out[i] = tA - tB
            }
        }
        return out
    }

    private let OPENTURN_PEAK_AROUND_START_S = 2.0
    private let OPENTURN_CROSS_AROUND_PEAK_S = 3.0
    private let OPENTURN_THR = 5.0
    private func refineOpenTurnStartsAndTimesFlyBreast(gyro_z: [Double], lapStarts: [Int], labels: [String], stopIdx: Int, nSamples: Int) -> ([Int], [Double?]) {
        let peakW = Int(round(OPENTURN_PEAK_AROUND_START_S * FS))
        let crossW = Int(round(OPENTURN_CROSS_AROUND_PEAK_S * FS))
        let upper = stopIdx
        let gzAbs = gyro_z.map { abs($0) }

        func lastGeToLtBefore(_ sig: [Double], idx: Int, thr: Double, left: Int) -> (Double?, Int?) {
            var i = idx
            while i > left {
                let v0 = sig[i-1], v1 = sig[i]
                if v0 >= thr && v1 < thr {
                    let t0 = Double(i-1) * DT, t1 = Double(i) * DT
                    let alpha = (thr - v0) / (v1 - v0)
                    return (t0 + alpha * (t1 - t0), i)
                }
                i -= 1
            }
            return (nil, nil)
        }

        func firstGeToLtAfter(_ sig: [Double], idx: Int, thr: Double, right: Int) -> (Double?, Int?) {
            var i = idx
            while i < right {
                let v0 = sig[i], v1 = sig[i+1]
                if v0 >= thr && v1 < thr {
                    let t0 = Double(i) * DT, t1 = Double(i+1) * DT
                    let alpha = (thr - v0) / (v1 - v0)
                    return (t0 + alpha * (t1 - t0), i+1)
                }
                i += 1
            }
            return (nil, nil)
        }

        var newStarts = lapStarts
        var turnTimes = Array(repeating: Optional<Double>.none, count: lapStarts.count)

        for i in 0..<lapStarts.count where i > 0 && (labels[i] == "Fly" || labels[i] == "Breast") {
            let s = lapStarts[i]
            let leftS = max(0, s - peakW)
            let rightS = min(upper, s + peakW)
            guard rightS > leftS else { continue }
            let local = Array(gzAbs[leftS...rightS])
            guard let kRel = local.enumerated().max(by: { $0.element < $1.element })?.offset else { continue }
            let peakIdx = leftS + kRel
            let leftP = max(0, peakIdx - crossW)
            let rightP = min(upper, peakIdx + crossW)

            var (touchT, touchIdx) = lastGeToLtBefore(gzAbs, idx: peakIdx, thr: OPENTURN_THR, left: leftP)
            if touchIdx == nil {
                if let lt = (leftP..<peakIdx).last(where: { gzAbs[$0] < OPENTURN_THR }) {
                    touchIdx = lt
                    touchT = Double(lt) * DT
                }
            }

            var (endT, _) = firstGeToLtAfter(gzAbs, idx: peakIdx, thr: OPENTURN_THR, right: rightP)
            if endT == nil {
                if peakIdx + 1 <= rightP,
                   let rt = (peakIdx+1...rightP).first(where: { gzAbs[$0] < OPENTURN_THR }) {
                    endT = Double(rt) * DT
                }
            }

            if let ti = touchIdx { newStarts[i] = ti }
            if let t0 = touchT, let t1 = endT, t1 >= t0 { turnTimes[i] = t1 - t0 }
        }

        for i in 1..<newStarts.count where newStarts[i] <= newStarts[i-1] {
            newStarts[i] = min(newStarts[i-1] + 1, upper)
        }
        return (newStarts, turnTimes)
    }

    private func reclassifyUnknownLapsWindow_swift(gyro_x: [Double], gyro_y: [Double], mag_z: [Double], acc_y: [Double], acc_z: [Double], effStart: [Int], effEnd: [Int], labels: [String]) -> [String] {
        var out = labels
        let five = Int(round(5.0 * FS))
        for k in 0..<labels.count where labels[k] == "Unknown" {
            let s = effStart[k], e = effEnd[k]
            if e <= s + 2 { continue }
            let mid = (s + e) / 2
            let a = mid
            let b = min(e, a + five)
            if b - a < max(1, Int(0.5 * FS)) { continue }

            func countPeaks(_ x: [Double], _ a: Int, _ b: Int, _ thr: Double) -> Int {
                if b - a < 3 { return 0 }
                var c = 0
                for i in max(a+1,1)..<min(b-1, x.count-1) {
                    if x[i-1] < x[i], x[i] > x[i+1], x[i] > thr { c += 1 }
                }
                return c
            }

            let cY = countPeaks(gyro_y, a, b, 100.0)
            let cX = countPeaks(gyro_x, a, b, 80.0)
            let fb = cY >= 4
            let fl = cX >= 6
            var coarse = "Unknown"
            if fb && !fl { coarse = "Free/Back" }
            else if fl && !fb { coarse = "Fly/Breast" }
            else if fb && fl { coarse = (Double(cY)/4.0 >= Double(cX)/6.0) ? "Free/Back" : "Fly/Breast" }

            if coarse == "Free/Back" {
                let win = min(b, a + Int(round(4.0 * FS)))
                let avg = (win > a) ? (acc_z[a..<win].reduce(0.0, +) / Double(win - a)) : 0.0
                out[k] = (avg > 0) ? "Free" : "Back"
            } else if coarse == "Fly/Breast" {
                out[k] = refineFlyVsBreastVotes(
                    gyro_x: gyro_x,
                    acc_y: acc_y,
                    acc_z: acc_z,
                    lapStarts: [s],
                    coarse: ["Fly/Breast"],
                    stopIdx: e,
                    nSamples: e+1,
                    fs: FS
                ).first ?? "Fly"
            }
        }
        return out
    }
}
