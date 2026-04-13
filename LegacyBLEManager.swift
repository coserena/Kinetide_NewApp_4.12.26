//
//  LegacyBLEManager.swift
//  SwimWare Connect v1.1
//
//  Created by Connie Hsu on 4/9/26.
//


import Foundation
import CoreBluetooth

final class LegacyBLEManager: NSObject, ObservableObject {
    @Published var stateDescription = "Idle"
    @Published var connectedName: String?
    @Published var numPackets = 0
    @Published var dropped = 0
    @Published var shareItem: ShareItem?
    @Published var lastCSVURL: URL?
    @Published var logs: [LogItem] = []

    private let namePrefix = "Swimware"
    private let reportUUID = CBUUID(string: "00002A4D-0000-1000-8000-00805F9B34FB")
    private let FS: Double = 50.0
    private let DT: Double = 1.0 / 50.0
    private let G_TO_MS2: Double = 9.80665
    private let PKT_LEN = 52
    private let FOOTER: [UInt8] = [0x55, 0x00]
    private let PAYLOAD_LEN = 40

    enum TimestampMode {
        case header_u32_ms
        case payload_f32_idx
    }

    private let TIMESTAMP_MODE: TimestampMode = .header_u32_ms
    private let TIMESTAMP_PAYLOAD_IDX: Int = 9

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var reportChar: CBCharacteristic?
    private var scanning = false

    var isBusy: Bool { scanning || (peripheral != nil) }
    var canCancel: Bool { peripheral != nil || scanning }

    private var payloadBuf = Data()
    private var tsList: [Double] = []

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
        refreshManifest()
    }

    func startScan() {
        guard central.state == .poweredOn else {
            stateDescription = "Bluetooth not ready"
            return
        }

        resetSession()
        stateDescription = "Scanning…"
        scanning = true
        central.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )
    }

    func cancel() {
        if let p = peripheral {
            central.cancelPeripheralConnection(p)
        } else if scanning {
            central.stopScan()
            scanning = false
            stateDescription = "Canceled"
        }
    }

    private func resetSession() {
        payloadBuf.removeAll(keepingCapacity: true)
        tsList.removeAll(keepingCapacity: true)
        numPackets = 0
        dropped = 0
        connectedName = nil
        reportChar = nil
        peripheral = nil
    }

    private func finalizeAndSaveCSV() {
        let usable = payloadBuf.count - (payloadBuf.count % PAYLOAD_LEN)
        guard usable >= PAYLOAD_LEN else {
            stateDescription = "No data collected"
            return
        }

        let slice = payloadBuf.prefix(usable)

        let countFloats = usable / 4
        var floats = [Float](repeating: 0, count: countFloats)
        slice.withUnsafeBytes { raw in
            let p = raw.bindMemory(to: UInt8.self)
            for i in 0..<countFloats {
                let b = i * 4
                let le = UInt32(p[b]) |
                    (UInt32(p[b + 1]) << 8) |
                    (UInt32(p[b + 2]) << 16) |
                    (UInt32(p[b + 3]) << 24)
                floats[i] = Float(bitPattern: le)
            }
        }

        let rows = countFloats / 10
        guard rows > 0 else {
            stateDescription = "No complete rows"
            return
        }

        var arr = Array(repeating: Array(repeating: Double.nan, count: 10), count: rows)
        for r in 0..<rows {
            let base = r * 10
            for c in 0..<10 {
                arr[r][c] = Double(floats[base + c])
            }
        }

        var tcol = [Double](repeating: .nan, count: rows)
        if tsList.count == rows, tsList.contains(where: { $0.isFinite }) {
            tcol = tsList
        } else if TIMESTAMP_MODE == .payload_f32_idx, (0..<10).contains(TIMESTAMP_PAYLOAD_IDX) {
            for r in 0..<rows {
                tcol[r] = arr[r][TIMESTAMP_PAYLOAD_IDX]
            }
        } else {
            for r in 0..<rows {
                tcol[r] = Double(r) * DT
            }
        }

        var sensors = Array(repeating: Array(repeating: Double.nan, count: 10), count: rows)
        for r in 0..<rows {
            sensors[r][0] = (arr[r][0] / 1000.0) * G_TO_MS2
            sensors[r][1] = (arr[r][1] / 1000.0) * G_TO_MS2
            sensors[r][2] = (arr[r][2] / 1000.0) * G_TO_MS2
            sensors[r][3] = arr[r][3]
            sensors[r][4] = arr[r][4]
            sensors[r][5] = arr[r][5]
            sensors[r][6] = arr[r][6]
            sensors[r][7] = arr[r][7]
            sensors[r][8] = arr[r][8]
            sensors[r][9] = arr[r][9]
        }

        for col in 0..<10 {
            var y = sensors.map { $0[col] }
            y = interpOverTime(t: tcol, y: y)
            for r in 0..<rows {
                sensors[r][col] = y[r]
            }
        }

        var dtcol = [Double](repeating: DT, count: rows)
        var prev = Double.nan
        for r in 0..<rows {
            let t = tcol[r]
            dtcol[r] = (t.isFinite && prev.isFinite) ? (t - prev) : DT
            prev = t
        }

        var lines: [String] = []
        lines.reserveCapacity(rows + 1)
        lines.append("time,acc_x,acc_y,acc_z,gyro_x,gyro_y,gyro_z,mag_x,mag_y,mag_z,temperature,dt")

        for r in 0..<rows {
            let t = tcol[r]
            let ax = sensors[r][0], ay = sensors[r][1], az = sensors[r][2]
            let gx = sensors[r][3], gy = sensors[r][4], gz = sensors[r][5]
            let mx = sensors[r][6], my = sensors[r][7], mz = sensors[r][8]
            let temp = sensors[r][9]
            let dt = dtcol[r]

            lines.append(
                String(
                    format: "%.6f,%.6f,%.6f,%.6f,%.6f,%.6f,%.6f,%.2f,%.2f,%.2f,%.2f,%.6f",
                    t, ax, ay, az, gx, gy, gz, mx, my, mz, temp, dt
                )
            )
        }

        guard let dir = logsDirectory() else {
            stateDescription = "Failed to get logs directory"
            return
        }

        let dateKey = todayKeyYMD()
        let nextIdx = nextDailyIndex(for: dateKey, in: dir)
        let fname = "\(dateKey)_\(String(format: "%02d", nextIdx)).csv"
        let url = dir.appendingPathComponent(fname)

        do {
            try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
            lastCSVURL = url

            if FileManager.default.fileExists(atPath: url.path) {
                DispatchQueue.main.async {
                    self.shareItem = ShareItem(url: url)
                }
            }

            pruneTotalLogs(keep: 10, in: dir)
            refreshManifest()
            stateDescription = "Saved \(fname)"
        } catch {
            stateDescription = "Write failed: \(error.localizedDescription)"
        }
    }

    private func logsDirectory() -> URL? {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        let dir = base?.appendingPathComponent("SwimwareLegacyLogs", isDirectory: true)
        if let dir, !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    private func todayKeyYMD() -> String {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: Date())
    }

    private func nextDailyIndex(for dateKey: String, in dir: URL) -> Int {
        let prefix = dateKey + "_"
        let items = (try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []

        let todays = items.filter {
            $0.lastPathComponent.hasPrefix(prefix) && $0.pathExtension.lowercased() == "csv"
        }

        var maxN = 0
        for url in todays {
            let name = url.deletingPathExtension().lastPathComponent
            if let nStr = name.split(separator: "_").last, let n = Int(nStr) {
                maxN = max(maxN, n)
            }
        }
        return maxN + 1
    }

    private func pruneTotalLogs(keep: Int, in dir: URL) {
        var items = (try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ))?.filter { $0.pathExtension.lowercased() == "csv" } ?? []

        items.sort {
            let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date.distantPast
            let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date.distantPast
            return a > b
        }

        if items.count > keep {
            for url in items.suffix(from: keep) {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    func refreshManifest() {
        guard let dir = logsDirectory() else {
            logs = []
            return
        }

        let fm = FileManager.default
        let items = (try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ))?.filter { $0.pathExtension.lowercased() == "csv" } ?? []

        var rows: [LogItem] = []
        for url in items {
            let rv = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = Int64(rv?.fileSize ?? 0)
            let mod = rv?.contentModificationDate ?? .distantPast
            rows.append(LogItem(url: url, displayName: url.lastPathComponent, bytes: size, modified: mod))
        }

        rows.sort { $0.modified > $1.modified }
        DispatchQueue.main.async {
            self.logs = rows
        }
    }

    private func interpOverTime(t: [Double], y: [Double]) -> [Double] {
        let n = y.count
        guard n > 0 else { return y }

        var out = y
        var hasFinite = false
        var hasNaN = false

        for v in y {
            if v.isFinite { hasFinite = true } else { hasNaN = true }
        }

        if !hasFinite || !hasNaN { return out }

        let mT = t.map { $0.isFinite }
        var xKnown: [Double] = []
        var yKnown: [Double] = []

        for i in 0..<n where out[i].isFinite && mT[i] {
            xKnown.append(t[i])
            yKnown.append(out[i])
        }

        func interp1D(_ x: [Double], _ y: [Double], at xq: [Double]) -> [Double] {
            guard x.count >= 2 else {
                return Array(repeating: y.first ?? .nan, count: xq.count)
            }

            let order = (0..<x.count).sorted { x[$0] < x[$1] }
            let xs = order.map { x[$0] }
            let ys = order.map { y[$0] }

            return xq.map { xi in
                if xi <= xs.first! { return ys.first! }
                if xi >= xs.last!  { return ys.last!  }

                var lo = 0
                var hi = xs.count - 1
                while hi - lo > 1 {
                    let mid = (lo + hi) >> 1
                    if xs[mid] <= xi {
                        lo = mid
                    } else {
                        hi = mid
                    }
                }

                let w = (xi - xs[lo]) / (xs[hi] - xs[lo])
                return ys[lo] + w * (ys[hi] - ys[lo])
            }
        }

        if xKnown.count >= 2 {
            var xQuery: [Double] = []
            var idxs: [Int] = []
            for i in 0..<n where (!out[i].isFinite && mT[i]) {
                xQuery.append(t[i])
                idxs.append(i)
            }

            if !xQuery.isEmpty {
                let yq = interp1D(xKnown, yKnown, at: xQuery)
                for (k, i) in idxs.enumerated() {
                    out[i] = yq[k]
                }
            }
        }

        var xs: [Double] = []
        var ys: [Double] = []
        for i in 0..<n where out[i].isFinite {
            xs.append(Double(i))
            ys.append(out[i])
        }

        if xs.count >= 2 {
            let xq = (0..<n).compactMap { out[$0].isFinite ? nil : Double($0) }
            let yq = interp1D(xs, ys, at: xq)
            var k = 0
            for i in 0..<n where !out[i].isFinite {
                out[i] = yq[k]
                k += 1
            }
        } else if let only = ys.first {
            for i in 0..<n where !out[i].isFinite {
                out[i] = only
            }
        }

        return out
    }
}

extension LegacyBLEManager: CBCentralManagerDelegate, CBPeripheralDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            stateDescription = "Bluetooth ready"
        case .poweredOff:
            stateDescription = "Bluetooth off"
        case .unauthorized:
            stateDescription = "Bluetooth unauthorized"
        case .unsupported:
            stateDescription = "Bluetooth unsupported"
        default:
            stateDescription = "Bluetooth \(central.state.rawValue)"
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover p: CBPeripheral,
        advertisementData: [String : Any],
        rssi RSSI: NSNumber
    ) {
        guard scanning else { return }

        if let name = p.name, name.lowercased().contains(namePrefix.lowercased()) {
            scanning = false
            central.stopScan()
            connectedName = name
            stateDescription = "Connecting to \(name)…"
            peripheral = p
            p.delegate = self
            central.connect(p, options: nil)
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect p: CBPeripheral) {
        stateDescription = "Discovering services…"
        p.discoverServices(nil)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error {
            stateDescription = "Service error: \(error.localizedDescription)"
            return
        }

        guard let services = peripheral.services, !services.isEmpty else {
            stateDescription = "No services"
            return
        }

        for s in services {
            peripheral.discoverCharacteristics(nil, for: s)
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        if let error {
            stateDescription = "Char error: \(error.localizedDescription)"
            return
        }

        guard let chars = service.characteristics else { return }

        for ch in chars where reportChar == nil && ch.uuid == reportUUID && ch.properties.contains(.notify) {
            reportChar = ch
            stateDescription = "Subscribing… (press device button)"
            peripheral.setNotifyValue(true, for: ch)
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateNotificationStateFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        if let error {
            stateDescription = "Notify error: \(error.localizedDescription)"
            return
        }

        if characteristic.isNotifying {
            stateDescription = "Receiving…"
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        if let error {
            stateDescription = "Value error: \(error.localizedDescription)"
            return
        }

        guard characteristic.uuid == reportUUID, let data = characteristic.value else { return }

        numPackets += 1
        let count = data.count

        if count == PKT_LEN, data.suffix(2).elementsEqual(FOOTER) {
            if TIMESTAMP_MODE == .header_u32_ms {
                let tsMs = data.prefix(4).withUnsafeBytes { raw -> UInt32 in
                    let p = raw.bindMemory(to: UInt8.self)
                    return UInt32(p[0]) |
                        (UInt32(p[1]) << 8) |
                        (UInt32(p[2]) << 16) |
                        (UInt32(p[3]) << 24)
                }
                tsList.append(Double(tsMs) / 1000.0)
            } else {
                tsList.append(.nan)
            }

            payloadBuf.append(data.subdata(in: 10..<50))
            return
        }

        if (count % 4) == 0, count >= PAYLOAD_LEN {
            payloadBuf.append(data)
            let nSamples = count / PAYLOAD_LEN
            tsList.append(contentsOf: Array(repeating: .nan, count: nSamples))
            return
        }

        dropped += 1
    }

    func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        error: Error?
    ) {
        scanning = false
        stateDescription = "Disconnected — finalizing…"
        finalizeAndSaveCSV()
        self.peripheral = nil
        reportChar = nil
    }
}