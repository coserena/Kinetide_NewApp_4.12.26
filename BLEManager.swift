//
//  BLEManager.swift
//  SwimWare Connect
//

import Foundation
import CoreBluetooth
import SwiftUI

struct LogItem: Identifiable, Hashable {
    let id = UUID()
    let url: URL
    let displayName: String
    let bytes: Int64
    let modified: Date
}

struct ShareItem: Identifiable {
    let id = UUID()
    let url: URL
}

final class BLEManager: NSObject, ObservableObject {

    @Published var stateDescription: String = "Idle"
    @Published var connectedNames: [String] = []
    @Published var discoveredNames: [String] = []
    @Published var numPacketsTotal: Int = 0
    @Published var droppedTotal: Int = 0
    @Published var countdownText: String? = nil

    struct ConnectedDeviceRow: Identifiable, Hashable {
        let id: UUID
        let name: String
        let batteryPercent: Int?
        let recording: Bool
        let transferEnabled: Bool
        let transferComplete: Bool
        let caughtUp: Bool
        let sessionId: UInt32?
        let lastWrittenSequence: UInt32
        let lastSentSequence: UInt32
        let lastAckedSequence: UInt32
        let isConnected: Bool
    }
    @Published var connectedDevices: [ConnectedDeviceRow] = []

    struct LiveDeviceRow: Identifiable {
        let id: UUID
        let name: String
        let lastTimeS: Double
        let sessionId: UInt32
        let sequenceNumber: UInt32
        let acc: (Double, Double, Double)
        let gyro: (Double, Double, Double)
        let mag: (Double, Double, Double)
    }
    @Published var liveDevices: [LiveDeviceRow] = []

    @Published var shareItem: ShareItem?
    @Published var lastCSVURL: URL?
    @Published var logs: [LogItem] = []

    @Published private(set) var transferWanted: Bool = false

    private let namePrefix = "Swimware"
    private let reportUUID = CBUUID(string: "00002A4D-0000-1000-8000-00805F9B34FB")
    private let cmdUUID    = CBUUID(string: "408287C5-A231-458F-9A49-BBAA2B798D6E")

    private let batteryServiceUUID = CBUUID(string: "180F")
    private let batteryLevelUUID   = CBUUID(string: "2A19")

    private let CMD_START_SWIM: UInt8       = 0x02
    private let CMD_ENABLE_TRANSFER: UInt8  = 0x03
    private let CMD_DISABLE_TRANSFER: UInt8 = 0x04
    private let CMD_STOP_SWIM: UInt8        = 0x05
    private let CMD_GET_STATUS: UInt8       = 0x06
    private let CMD_ACK_UP_TO: UInt8        = 0x07

    private let SAMPLE_PACKET_LEN = 56
    private let STATUS_PACKET_LEN = 48

    private let frameStart: UInt16 = 0x00AA
    private let frameEnd: UInt16   = 0x0055

    private let maxLogsToKeepOverall = 30
    private let stopSyncPollInterval: TimeInterval = 0.25
    private let stopSyncMaxDuration: TimeInterval = 120.0
    private let ackLiveInterval: TimeInterval = 5.0
    private let reconnectScanInterval: TimeInterval = 3.0

    private var central: CBCentralManager!
    private var discovered: [UUID: CBPeripheral] = [:]
    private var connected: [UUID: CBPeripheral] = [:]

    private struct SampleRecord {
        let deviceId: UInt32
        let sessionId: UInt32
        let sequenceNumber: UInt32
        let timestampMs: UInt32
        let accel: (Double, Double, Double)
        let gyro: (Double, Double, Double)
        let mag: (Double, Double, Double)
        let receivedAt: Date
    }

    private struct StatusState {
        var mode: UInt8 = 0
        var recording: Bool = false
        var sessionActive: Bool = false
        var sessionStopped: Bool = false
        var transferEnabled: Bool = false
        var caughtUp: Bool = false
        var transferComplete: Bool = false
        var currentSessionId: UInt32 = 0
        var lastWrittenSequence: UInt32 = 0
        var lastSentSequence: UInt32 = 0
        var lastAckedSequence: UInt32 = 0
        var dataCount: UInt32 = 0
        var sentCount: UInt32 = 0
        var ackedCount: UInt32 = 0
        var batteryPercent: Int? = nil
    }

    private struct DeviceSession {
        var name: String
        var cmdChar: CBCharacteristic?
        var reportChar: CBCharacteristic?
        var batteryChar: CBCharacteristic?

        var packetCount: Int = 0
        var droppedCount: Int = 0

        var status: StatusState = StatusState()

        var currentSessionId: UInt32? = nil
        var lastLiveSample: SampleRecord? = nil

        var samplesBySequence: [UInt32: SampleRecord] = [:]
        var highestSequenceReceived: UInt32 = 0
        var highestContiguousStored: UInt32 = 0
        var lastAckSent: UInt32 = 0
        var lastAckSentAt: Date = .distantPast

        var exportFinishedForCurrentSwim: Bool = false
    }

    private var sessions: [UUID: DeviceSession] = [:]

    private var countdownTimer: Timer?
    private var stopSyncTimer: Timer?
    private var stopSyncStartDate: Date?
    private var reconnectTimer: Timer?

    private var activeSwimKey: String?
    private var activeSwimDeviceIds: [UUID] = []
    private var isSwimActive: Bool = false
    private var stopRequested: Bool = false
    private var activeSwimPhoneStartUptimeS: Double?
    private var activeSwimPhoneStopUptimeS: Double?

    private var reconnectWantedIds: Set<UUID> = []

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
        refreshManifest()
    }

    // MARK: Public UI actions

    func startScan() {
        guard central.state == .poweredOn else {
            stateDescription = "Bluetooth not ready"
            return
        }

        discovered.removeAll()
        updateDiscoveredNames()
        central.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )
        stateDescription = "Scanning…"
    }

    func stopScan() {
        central.stopScan()
        stateDescription = "Scan stopped"
    }

    func connectAllDiscovered() {
        let list = discovered.values
        guard !list.isEmpty else {
            stateDescription = "No devices to connect"
            return
        }

        stateDescription = "Connecting \(list.count)…"
        for p in list {
            central.connect(p, options: nil)
        }
    }

    func disconnectAll() {
        countdownTimer?.invalidate()
        countdownTimer = nil
        stopStatusPolling()
        stopReconnectLoop()

        reconnectWantedIds.removeAll()
        activeSwimDeviceIds.removeAll()
        isSwimActive = false
        stopRequested = false
        activeSwimPhoneStartUptimeS = nil
        activeSwimPhoneStopUptimeS = nil

        for p in connected.values {
            central.cancelPeripheralConnection(p)
        }

        stateDescription = "Disconnecting…"
    }

    func startRecordingCountdown(seconds: Int = 5) {
        guard !connected.isEmpty else {
            stateDescription = "No connected devices"
            return
        }

        countdownTimer?.invalidate()
        countdownText = "\(seconds)"
        stateDescription = "Starting in \(seconds)…"

        var remaining = seconds
        countdownTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] timer in
            guard let self else {
                timer.invalidate()
                return
            }

            remaining -= 1
            if remaining <= 0 {
                timer.invalidate()
                self.countdownTimer = nil
                self.countdownText = nil
                self.startSwimNow()
            } else {
                self.countdownText = "\(remaining)"
                self.stateDescription = "Starting in \(remaining)…"
            }
        }
    }

    func stopRecording() {
        guard !activeSwimDeviceIds.isEmpty else {
            stateDescription = "No active swim"
            return
        }

        if activeSwimPhoneStopUptimeS == nil {
            activeSwimPhoneStopUptimeS = ProcessInfo.processInfo.systemUptime
        }

        stopRequested = true
        stateDescription = "Stopping swim…"
        updateLiveDevices()

        for id in activeSwimDeviceIds where connected[id] != nil {
            maybeAckDevice(id, force: true)
        }

        for id in activeSwimDeviceIds where connected[id] != nil {
            sendCommand(CMD_STOP_SWIM, to: id)
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self else { return }

            for id in self.activeSwimDeviceIds where self.connected[id] != nil {
                self.maybeAckDevice(id, force: true)
                self.sendCommand(self.CMD_GET_STATUS, to: id)
            }

            self.startStatusPollingAfterStop()
            self.startReconnectLoopIfNeeded()
        }
    }

    func startLive() {
        transferWanted = true
        if connected.isEmpty {
            stateDescription = "Transfer enabled (no connection)"
            return
        }
        stateDescription = "Transfer enabled"
        for id in connected.keys {
            sendCommand(CMD_ENABLE_TRANSFER, to: id)
        }
    }

    func stopLive() {
        transferWanted = false
        if connected.isEmpty {
            stateDescription = "Transfer disabled"
            return
        }
        stateDescription = "Transfer disabled"
        for id in connected.keys {
            sendCommand(CMD_DISABLE_TRANSFER, to: id)
        }
    }

    func requestStatus() {
        for id in connected.keys {
            sendCommand(CMD_GET_STATUS, to: id)
        }
    }

    // MARK: Swim lifecycle

    private func startSwimNow() {
        guard !connected.isEmpty else {
            stateDescription = "No connected devices"
            return
        }

        stopStatusPolling()
        stopReconnectLoop()

        activeSwimKey = makeSessionKey()
        activeSwimDeviceIds = Array(connected.keys).sorted { $0.uuidString < $1.uuidString }
        reconnectWantedIds = Set(activeSwimDeviceIds)

        isSwimActive = true
        stopRequested = false
        transferWanted = true
        activeSwimPhoneStartUptimeS = ProcessInfo.processInfo.systemUptime
        activeSwimPhoneStopUptimeS = nil

        for id in activeSwimDeviceIds {
            resetForNewSwim(deviceId: id)
        }

        stateDescription = "Starting swim…"

        for id in activeSwimDeviceIds {
            sendCommand(CMD_START_SWIM, to: id)
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self else { return }
            for id in self.activeSwimDeviceIds where self.connected[id] != nil {
                self.sendCommand(self.CMD_ENABLE_TRANSFER, to: id)
            }
            self.stateDescription = "Recording + transfer enabled"

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self else { return }
                for id in self.activeSwimDeviceIds where self.connected[id] != nil {
                    self.sendCommand(self.CMD_GET_STATUS, to: id)
                }
            }
        }
    }

    private func resetForNewSwim(deviceId id: UUID) {
        guard var s = sessions[id] else { return }
        s.status = StatusState()
        s.currentSessionId = nil
        s.lastLiveSample = nil
        s.samplesBySequence.removeAll(keepingCapacity: false)
        s.highestSequenceReceived = 0
        s.highestContiguousStored = 0
        s.lastAckSent = 0
        s.lastAckSentAt = .distantPast
        s.exportFinishedForCurrentSwim = false
        sessions[id] = s
    }

    // MARK: Reconnect / resume

    private func shouldAutoReconnect(_ id: UUID) -> Bool {
        reconnectWantedIds.contains(id) && (isSwimActive || stopRequested)
    }

    private func startReconnectLoopIfNeeded() {
        guard central.state == .poweredOn else { return }

        let missingActiveDevice = activeSwimDeviceIds.contains { connected[$0] == nil }
        guard missingActiveDevice else {
            stopReconnectLoop()
            return
        }

        central.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )

        if reconnectTimer == nil {
            reconnectTimer = Timer.scheduledTimer(withTimeInterval: reconnectScanInterval, repeats: true) { [weak self] _ in
                guard let self else { return }

                let stillMissing = self.activeSwimDeviceIds.contains { self.connected[$0] == nil }
                guard stillMissing, (self.isSwimActive || self.stopRequested) else {
                    self.stopReconnectLoop()
                    return
                }

                self.central.stopScan()
                self.central.scanForPeripherals(
                    withServices: nil,
                    options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
                )
            }
        }

        let missingNames = activeSwimDeviceIds
            .filter { connected[$0] == nil }
            .compactMap { sessions[$0]?.name }

        if !missingNames.isEmpty {
            stateDescription = "Disconnected — reconnecting to \(missingNames.joined(separator: ", "))…"
        } else {
            stateDescription = "Disconnected — reconnecting…"
        }
    }

    private func stopReconnectLoop() {
        reconnectTimer?.invalidate()
        reconnectTimer = nil
        central.stopScan()
    }

    private func resumeAfterReconnect(deviceId id: UUID) {
        guard connected[id] != nil else { return }

        sendCommand(CMD_GET_STATUS, to: id)
        sendCommand(CMD_ENABLE_TRANSFER, to: id)

        if stopRequested {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                guard let self else { return }
                guard self.connected[id] != nil else { return }
                self.sendCommand(self.CMD_STOP_SWIM, to: id)
                self.sendCommand(self.CMD_GET_STATUS, to: id)
                self.maybeAckDevice(id, force: true)
            }
        } else if isSwimActive {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                guard let self else { return }
                guard self.connected[id] != nil else { return }
                self.sendCommand(self.CMD_GET_STATUS, to: id)
            }
        }
    }

    // MARK: Post-stop polling

    private func startStatusPollingAfterStop() {
        stopStatusPolling()
        stopSyncStartDate = Date()
        stateDescription = "Syncing remaining data…"

        stopSyncTimer = Timer.scheduledTimer(withTimeInterval: stopSyncPollInterval, repeats: true) { [weak self] timer in
            guard let self else {
                timer.invalidate()
                return
            }

            guard self.stopRequested, !self.activeSwimDeviceIds.isEmpty else {
                timer.invalidate()
                self.stopSyncTimer = nil
                return
            }

            for id in self.activeSwimDeviceIds where self.connected[id] != nil {
                self.maybeAckDevice(id, force: true)
            }

            for id in self.activeSwimDeviceIds where self.connected[id] != nil {
                if let s = self.sessions[id], s.status.recording {
                    self.sendCommand(self.CMD_STOP_SWIM, to: id)
                }
            }

            for id in self.activeSwimDeviceIds where self.connected[id] != nil {
                self.sendCommand(self.CMD_GET_STATUS, to: id)
            }

            self.startReconnectLoopIfNeeded()
            self.updateSyncingStatusText()
            self.maybeExportIfComplete()

            if let start = self.stopSyncStartDate,
               Date().timeIntervalSince(start) > self.stopSyncMaxDuration {
                self.stateDescription = "Still syncing… waiting for reconnect or completion"
            }
        }
    }

    private func stopStatusPolling() {
        stopSyncTimer?.invalidate()
        stopSyncTimer = nil
        stopSyncStartDate = nil
    }

    private func updateSyncingStatusText() {
        guard !activeSwimDeviceIds.isEmpty else { return }

        var parts: [String] = []

        for id in activeSwimDeviceIds {
            guard let s = sessions[id] else { continue }

            if connected[id] == nil {
                parts.append("\(s.name): reconnecting")
                continue
            }

            if deviceReadyForExport(s) {
                parts.append("\(s.name): complete")
                continue
            }

            if stopRequested && s.status.recording {
                parts.append("\(s.name): stopping")
                continue
            }

            let ack = max(s.lastAckSent, s.status.lastAckedSequence)
            let final = s.status.lastWrittenSequence
            let sent = s.status.lastSentSequence

            if final > 0 {
                parts.append("\(s.name): ack \(ack)/\(final), sent \(sent)")
            } else if s.status.caughtUp {
                parts.append("\(s.name): caught up")
            } else {
                parts.append("\(s.name): syncing")
            }
        }

        if stopRequested {
            stateDescription = parts.isEmpty
                ? "Syncing remaining data…"
                : "Syncing remaining data… " + parts.joined(separator: "  |  ")
        }
    }

    // MARK: Commands

    private func sendCommand(_ cmd: UInt8, to id: UUID) {
        guard let p = connected[id], let ch = sessions[id]?.cmdChar else { return }
        p.writeValue(Data([cmd]), for: ch, type: .withResponse)
    }

    private func sendAckUpTo(sessionId: UInt32, sequenceNumber: UInt32, to id: UUID) {
        guard let p = connected[id], let ch = sessions[id]?.cmdChar else { return }

        var data = Data([CMD_ACK_UP_TO])
        data.appendUInt32LE(sessionId)
        data.appendUInt32LE(sequenceNumber)
        p.writeValue(data, for: ch, type: .withResponse)
    }

    // MARK: Incoming packets

    private func handleReportData(_ data: Data, from id: UUID) {
        guard sessions[id] != nil else { return }

        if data.count == STATUS_PACKET_LEN {
            sessions[id]?.packetCount += 1
            handleStatusPacket(data, from: id)
            return
        }

        if data.count >= SAMPLE_PACKET_LEN && data.count % SAMPLE_PACKET_LEN == 0 {
            let sampleCount = data.count / SAMPLE_PACKET_LEN
            sessions[id]?.packetCount += sampleCount

            for i in 0..<sampleCount {
                let start = i * SAMPLE_PACKET_LEN
                let end = start + SAMPLE_PACKET_LEN
                let chunk = data.subdata(in: start..<end)
                handleSamplePacket(chunk, from: id)
            }
            return
        }

        sessions[id]?.droppedCount += 1
        recalcTotals()
    }

    private func handleSamplePacket(_ data: Data, from id: UUID) {
        guard data.count == SAMPLE_PACKET_LEN else { return }

        let start = data.readUInt16LE(at: 0)
        let end   = data.readUInt16LE(at: 54)
        guard start == frameStart, end == frameEnd else {
            sessions[id]?.droppedCount += 1
            recalcTotals()
            return
        }

        let deviceId = data.readUInt32LE(at: 2)
        let sessionId = data.readUInt32LE(at: 6)
        let sequenceNumber = data.readUInt32LE(at: 10)
        let timestampMs = data.readUInt32LE(at: 14)

        let ax = Double(data.readFloat32LE(at: 18)) * 0.00980665
        let ay = Double(data.readFloat32LE(at: 22)) * 0.00980665
        let az = Double(data.readFloat32LE(at: 26)) * 0.00980665

        let gx = Double(data.readFloat32LE(at: 30))
        let gy = Double(data.readFloat32LE(at: 34))
        let gz = Double(data.readFloat32LE(at: 38))

        let mx = Double(data.readFloat32LE(at: 42))
        let my = Double(data.readFloat32LE(at: 46))
        let mz = Double(data.readFloat32LE(at: 50))

        let sample = SampleRecord(
            deviceId: deviceId,
            sessionId: sessionId,
            sequenceNumber: sequenceNumber,
            timestampMs: timestampMs,
            accel: (ax, ay, az),
            gyro: (gx, gy, gz),
            mag: (mx, my, mz),
            receivedAt: Date()
        )

        guard var s = sessions[id] else { return }

        if let current = s.currentSessionId, current != sessionId, sequenceNumber == 1 {
            s.samplesBySequence.removeAll(keepingCapacity: false)
            s.highestSequenceReceived = 0
            s.highestContiguousStored = 0
            s.lastAckSent = 0
            s.lastAckSentAt = .distantPast
            s.exportFinishedForCurrentSwim = false
        }

        s.currentSessionId = sessionId
        s.status.currentSessionId = sessionId
        s.highestSequenceReceived = max(s.highestSequenceReceived, sequenceNumber)

        if !stopRequested {
            s.lastLiveSample = sample
        }

        s.samplesBySequence[sequenceNumber] = sample

        while s.samplesBySequence[s.highestContiguousStored + 1] != nil {
            s.highestContiguousStored += 1
        }

        sessions[id] = s

        updateLiveDevices()

        if connected[id] != nil {
            maybeAckDevice(id)
        }

        recalcTotals()
        if stopRequested {
            updateSyncingStatusText()
        }
        maybeExportIfComplete()
    }

    private func handleStatusPacket(_ data: Data, from id: UUID) {
        guard data.count == STATUS_PACKET_LEN else { return }
        guard var s = sessions[id] else { return }

        let frameLooksValid =
            data.readUInt16LE(at: 0) == frameStart &&
            data.readUInt16LE(at: 46) == frameEnd

        guard frameLooksValid else {
            sessions[id]?.droppedCount += 1
            recalcTotals()
            return
        }

        let parsed = parseStatusPacket(data)
        s.status = parsed

        if parsed.currentSessionId != 0 {
            s.currentSessionId = parsed.currentSessionId
        }

        if let pct = parsed.batteryPercent {
            s.status.batteryPercent = pct
        }

        s.lastAckSent = max(s.lastAckSent, parsed.lastAckedSequence)
        sessions[id] = s

        updateConnectedDevices()

        if connected[id] != nil {
            maybeAckDevice(id)
        }

        recalcTotals()
        if stopRequested {
            updateSyncingStatusText()
        }
        maybeExportIfComplete()
    }

    private func parseStatusPacket(_ data: Data) -> StatusState {
        var st = StatusState()

        guard data.count == STATUS_PACKET_LEN else { return st }
        guard data.readUInt16LE(at: 0) == frameStart,
              data.readUInt16LE(at: 46) == frameEnd else { return st }

        st.mode             = data.readUInt8(at: 6)
        st.recording        = data.readUInt8(at: 7) != 0
        st.sessionActive    = data.readUInt8(at: 8) != 0
        st.sessionStopped   = data.readUInt8(at: 9) != 0
        st.transferEnabled  = data.readUInt8(at: 10) != 0
        st.caughtUp         = data.readUInt8(at: 11) != 0
        st.transferComplete = data.readUInt8(at: 12) != 0

        st.currentSessionId    = data.readUInt32LE(at: 14)
        st.lastWrittenSequence = data.readUInt32LE(at: 18)
        st.lastSentSequence    = data.readUInt32LE(at: 22)
        st.lastAckedSequence   = data.readUInt32LE(at: 26)
        st.dataCount           = data.readUInt32LE(at: 30)
        st.sentCount           = data.readUInt32LE(at: 34)
        st.ackedCount          = data.readUInt32LE(at: 38)

        let batt = Int(data.readUInt8(at: 42))
        if (0...100).contains(batt) {
            st.batteryPercent = batt
        }

        return st
    }

    private func maybeAckDevice(_ id: UUID, force: Bool = false) {
        guard connected[id] != nil else { return }
        guard var s = sessions[id] else { return }
        guard let sessionId = s.currentSessionId else { return }

        let firmwareAcked = s.status.lastAckedSequence
        if firmwareAcked > s.lastAckSent {
            s.lastAckSent = firmwareAcked
        }

        let candidate = s.highestContiguousStored
        guard candidate > s.lastAckSent else {
            sessions[id] = s
            return
        }

        let now = Date()

        if !force {
            let elapsed = now.timeIntervalSince(s.lastAckSentAt)
            guard elapsed >= ackLiveInterval else {
                sessions[id] = s
                return
            }
        }

        s.lastAckSent = candidate
        s.lastAckSentAt = now
        sessions[id] = s

        sendAckUpTo(sessionId: sessionId, sequenceNumber: candidate, to: id)
    }

    // MARK: Battery

    private func handleBatteryData(_ data: Data, from id: UUID) {
        guard data.count >= 1 else { return }
        let pct = Int(data[0])
        guard (0...100).contains(pct) else { return }
        sessions[id]?.status.batteryPercent = pct
        updateConnectedDevices()
    }

    // MARK: Export

    private func deviceReadyForExport(_ s: DeviceSession) -> Bool {
        let finalSeq = s.status.lastWrittenSequence
        let ackedSeq = max(s.lastAckSent, s.status.lastAckedSequence)
        let storedSeq = s.highestContiguousStored

        if s.status.sessionStopped &&
            !s.status.recording &&
            s.status.transferComplete {
            return true
        }

        if s.status.sessionStopped &&
            !s.status.recording &&
            finalSeq > 0 &&
            ackedSeq >= finalSeq &&
            storedSeq >= finalSeq {
            return true
        }

        return false
    }

    private func maybeExportIfComplete() {
        guard stopRequested else { return }
        guard !activeSwimDeviceIds.isEmpty else { return }

        for id in activeSwimDeviceIds where connected[id] == nil {
            return
        }

        for id in activeSwimDeviceIds {
            guard let s = sessions[id] else { return }
            if s.exportFinishedForCurrentSwim { continue }
            guard deviceReadyForExport(s) else { return }
        }

        exportCurrentSwim()
    }

    private func exportCurrentSwim() {
        guard let swimKey = activeSwimKey else { return }
        guard let dir = logsDirectory() else {
            stateDescription = "Failed to get logs directory"
            return
        }

        stopStatusPolling()
        stopReconnectLoop()
        stateDescription = "Exporting CSV…"

        var rawURLs: [URL] = []

        for id in activeSwimDeviceIds {
            guard let s = sessions[id], !s.exportFinishedForCurrentSwim else { continue }
            if let rawURL = saveRawCSV(for: id, swimKey: swimKey, in: dir) {
                rawURLs.append(rawURL)
            }
        }

        let combinedURL = saveCombinedCSV(swimKey: swimKey, in: dir)

        if activeSwimDeviceIds.count == 1 {
            if let combinedURL {
                do {
                    _ = try SingleDeviceFusionProcessor.processCombinedCSV(
                        combinedURL: combinedURL,
                        outputDirectory: dir
                    )
                } catch {
                    stateDescription = "Fusion export failed: \(error.localizedDescription)"
                }
            }
        } else {
            do {
                guard let phoneStartUptimeS = activeSwimPhoneStartUptimeS,
                      let phoneStopUptimeS = activeSwimPhoneStopUptimeS else {
                    stateDescription = "Aligned export failed: missing phone timing anchors"
                    return
                }

                _ = try TimeSyncProcessor.processTwoRawFiles(
                    rawURLs: rawURLs,
                    swimKey: swimKey,
                    outputDirectory: dir,
                    phoneStartUptimeS: phoneStartUptimeS,
                    phoneStopUptimeS: phoneStopUptimeS,
                    config: .default
                )
            } catch {
                stateDescription = "Aligned export failed: \(error.localizedDescription)"
            }
        }

        for id in activeSwimDeviceIds {
            sessions[id]?.exportFinishedForCurrentSwim = true
        }

        isSwimActive = false
        stopRequested = false
        transferWanted = false
        reconnectWantedIds.removeAll()
        activeSwimDeviceIds.removeAll()
        activeSwimPhoneStartUptimeS = nil
        activeSwimPhoneStopUptimeS = nil

        pruneTotalLogs(keep: maxLogsToKeepOverall, in: dir)
        refreshManifest()
        updateConnectedDevices()
        updateLiveDevices()
        stateDescription = "Swim export complete"
    }

    private func saveRawCSV(for id: UUID, swimKey: String, in dir: URL) -> URL? {
        guard let s = sessions[id] else { return nil }
        let rows = sortedSamples(for: s)
        guard !rows.isEmpty else { return nil }

        let deviceName = sanitizeForFilename(s.name)
        let dateKey = todayKeyYMD()
        let filename = "\(dateKey)_\(deviceName)_\(sanitizeForFilename(swimKey))_RAW.csv"
        let url = dir.appendingPathComponent(filename)

        var lines: [String] = []
        lines.reserveCapacity(rows.count + 1)
        lines.append("device_name,device_id,session_id,sequence_number,timestamp_ms,acc_x,acc_y,acc_z,gyro_x,gyro_y,gyro_z,mag_x,mag_y,mag_z")

        for r in rows {
            lines.append([
                csvEscape(s.name),
                "\(r.deviceId)",
                "\(r.sessionId)",
                "\(r.sequenceNumber)",
                "\(r.timestampMs)",
                formatDouble(r.accel.0),
                formatDouble(r.accel.1),
                formatDouble(r.accel.2),
                formatDouble(r.gyro.0),
                formatDouble(r.gyro.1),
                formatDouble(r.gyro.2),
                formatDouble(r.mag.0),
                formatDouble(r.mag.1),
                formatDouble(r.mag.2)
            ].joined(separator: ","))
        }

        do {
            try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
            lastCSVURL = url
            return url
        } catch {
            stateDescription = "Raw write failed: \(error.localizedDescription)"
            return nil
        }
    }

    private func saveCombinedCSV(swimKey: String, in dir: URL) -> URL? {
        let dateKey = todayKeyYMD()
        let filename = "\(dateKey)_\(sanitizeForFilename(swimKey))_COMBINED.csv"
        let url = dir.appendingPathComponent(filename)

        struct Row {
            let deviceName: String
            let record: SampleRecord
        }

        var allRows: [Row] = []

        for id in activeSwimDeviceIds {
            guard let s = sessions[id] else { continue }
            for r in sortedSamples(for: s) {
                allRows.append(Row(deviceName: s.name, record: r))
            }
        }

        allRows.sort {
            if $0.deviceName != $1.deviceName { return $0.deviceName < $1.deviceName }
            if $0.record.sessionId != $1.record.sessionId { return $0.record.sessionId < $1.record.sessionId }
            return $0.record.sequenceNumber < $1.record.sequenceNumber
        }

        var lines: [String] = []
        lines.reserveCapacity(allRows.count + 1)
        lines.append("device_name,device_id,session_id,sequence_number,timestamp_ms,acc_x,acc_y,acc_z,gyro_x,gyro_y,gyro_z,mag_x,mag_y,mag_z")

        for row in allRows {
            let r = row.record
            lines.append([
                csvEscape(row.deviceName),
                "\(r.deviceId)",
                "\(r.sessionId)",
                "\(r.sequenceNumber)",
                "\(r.timestampMs)",
                formatDouble(r.accel.0),
                formatDouble(r.accel.1),
                formatDouble(r.accel.2),
                formatDouble(r.gyro.0),
                formatDouble(r.gyro.1),
                formatDouble(r.gyro.2),
                formatDouble(r.mag.0),
                formatDouble(r.mag.1),
                formatDouble(r.mag.2)
            ].joined(separator: ","))
        }

        do {
            try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
            lastCSVURL = url
            return url
        } catch {
            stateDescription = "Combined write failed: \(error.localizedDescription)"
            return nil
        }
    }

    private func sortedSamples(for s: DeviceSession) -> [SampleRecord] {
        s.samplesBySequence.keys.sorted().compactMap { s.samplesBySequence[$0] }
    }

    // MARK: UI refresh

    private func recalcTotals() {
        var packets = 0
        var dropped = 0
        for s in sessions.values {
            packets += s.packetCount
            dropped += s.droppedCount
        }
        numPacketsTotal = packets
        droppedTotal = dropped
        updateConnectedDevices()
        updateLiveDevices()
        updateConnectedNames()
    }

    private func updateDiscoveredNames() {
        discoveredNames = discovered.values.map { $0.name ?? "(unnamed)" }.sorted()
    }

    private func updateConnectedNames() {
        connectedNames = connected.values
            .map { sessions[$0.identifier]?.name ?? $0.name ?? "(unnamed)" }
            .sorted()
    }

    private func updateConnectedDevices() {
        let allIds = Array(Set(Array(sessions.keys) + Array(connected.keys))).sorted { $0.uuidString < $1.uuidString }

        let rows: [ConnectedDeviceRow] = allIds.compactMap { id in
            guard let s = sessions[id] else { return nil }
            return ConnectedDeviceRow(
                id: id,
                name: s.name,
                batteryPercent: s.status.batteryPercent,
                recording: s.status.recording,
                transferEnabled: s.status.transferEnabled,
                transferComplete: s.status.transferComplete,
                caughtUp: s.status.caughtUp,
                sessionId: s.currentSessionId,
                lastWrittenSequence: s.status.lastWrittenSequence,
                lastSentSequence: s.status.lastSentSequence,
                lastAckedSequence: s.status.lastAckedSequence,
                isConnected: connected[id] != nil
            )
        }

        DispatchQueue.main.async {
            self.connectedDevices = rows
        }
    }

    private func updateLiveDevices() {
        let rows: [LiveDeviceRow] = activeSwimDeviceIds.compactMap { id in
            guard let s = sessions[id], let live = s.lastLiveSample else { return nil }
            return LiveDeviceRow(
                id: id,
                name: s.name,
                lastTimeS: Double(live.timestampMs) / 1000.0,
                sessionId: live.sessionId,
                sequenceNumber: live.sequenceNumber,
                acc: live.accel,
                gyro: live.gyro,
                mag: live.mag
            )
        }

        DispatchQueue.main.async {
            self.liveDevices = rows
        }
    }

    // MARK: File helpers

    private func logsDirectory() -> URL? {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        let dir = base?.appendingPathComponent("SwimwareLogs", isDirectory: true)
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

    private func makeSessionKey() -> String {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd_HHmmss"
        return f.string(from: Date())
    }

    private func sanitizeForFilename(_ s: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        let cleaned = s.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        return String(cleaned).replacingOccurrences(of: "__", with: "_")
    }

    private func csvEscape(_ s: String) -> String {
        if s.contains(",") || s.contains("\"") || s.contains("\n") {
            return "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return s
    }

    private func formatDouble(_ value: Double) -> String {
        value.isFinite ? String(format: "%.6f", value) : ""
    }

    private func pruneTotalLogs(keep: Int, in dir: URL) {
        var items = (try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ))?.filter { $0.pathExtension.lowercased() == "csv" } ?? []

        items.sort {
            let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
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
            rows.append(LogItem(
                url: url,
                displayName: url.lastPathComponent,
                bytes: size,
                modified: mod
            ))
        }

        rows.sort { $0.modified > $1.modified }

        DispatchQueue.main.async {
            self.logs = Array(rows.prefix(10))
        }
    }
}

// MARK: - CoreBluetooth

extension BLEManager: CBCentralManagerDelegate, CBPeripheralDelegate {

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            stateDescription = "Bluetooth ready"
            if isSwimActive || stopRequested {
                startReconnectLoopIfNeeded()
            }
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

    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String : Any],
                        rssi RSSI: NSNumber) {
        let name = peripheral.name ?? (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? ""
        guard name.lowercased().contains(namePrefix.lowercased()) else { return }

        discovered[peripheral.identifier] = peripheral

        if sessions[peripheral.identifier] == nil {
            sessions[peripheral.identifier] = DeviceSession(name: name)
        } else {
            sessions[peripheral.identifier]?.name = name
        }

        updateDiscoveredNames()

        if shouldAutoReconnect(peripheral.identifier), connected[peripheral.identifier] == nil {
            central.connect(peripheral, options: nil)
            stateDescription = "Reconnecting to \(name)…"
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        connected[peripheral.identifier] = peripheral

        if sessions[peripheral.identifier] == nil {
            sessions[peripheral.identifier] = DeviceSession(name: peripheral.name ?? "(unnamed)")
        } else {
            sessions[peripheral.identifier]?.name = peripheral.name ?? sessions[peripheral.identifier]?.name ?? "(unnamed)"
        }

        peripheral.delegate = self
        updateConnectedNames()
        updateConnectedDevices()
        stateDescription = "Discovering services…"
        peripheral.discoverServices(nil)
    }

    func centralManager(_ central: CBCentralManager,
                        didFailToConnect peripheral: CBPeripheral,
                        error: Error?) {
        if shouldAutoReconnect(peripheral.identifier) {
            startReconnectLoopIfNeeded()
            stateDescription = "Reconnect failed — trying again for \(peripheral.name ?? peripheral.identifier.uuidString)"
        } else {
            stateDescription = "Failed connect: \(peripheral.name ?? peripheral.identifier.uuidString)"
        }
    }

    func centralManager(_ central: CBCentralManager,
                        didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?) {
        let id = peripheral.identifier
        connected.removeValue(forKey: id)

        if var s = sessions[id] {
            s.cmdChar = nil
            s.reportChar = nil
            s.batteryChar = nil
            sessions[id] = s
        }

        updateConnectedNames()
        updateConnectedDevices()
        updateLiveDevices()

        if shouldAutoReconnect(id) {
            startReconnectLoopIfNeeded()
            stateDescription = "Disconnected during swim — reconnecting to \(peripheral.name ?? id.uuidString)…"
        } else {
            stateDescription = "Disconnected: \(peripheral.name ?? id.uuidString)"
        }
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

    func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverCharacteristicsFor service: CBService,
                    error: Error?) {
        if let error {
            stateDescription = "Char error: \(error.localizedDescription)"
            return
        }

        guard let chars = service.characteristics else { return }
        let id = peripheral.identifier

        if sessions[id] == nil {
            sessions[id] = DeviceSession(name: peripheral.name ?? "(unnamed)")
        }

        for ch in chars {
            if ch.uuid == reportUUID, ch.properties.contains(.notify) {
                sessions[id]?.reportChar = ch
                peripheral.setNotifyValue(true, for: ch)
            }

            if ch.uuid == cmdUUID {
                sessions[id]?.cmdChar = ch
            }

            if service.uuid == batteryServiceUUID, ch.uuid == batteryLevelUUID {
                sessions[id]?.batteryChar = ch
                peripheral.setNotifyValue(true, for: ch)
                peripheral.readValue(for: ch)
            }
        }

        updateConnectedDevices()

        if sessions[id]?.cmdChar != nil && sessions[id]?.reportChar != nil {
            stateDescription = "Connected + ready"

            if !(isSwimActive || stopRequested) {
                sendCommand(CMD_GET_STATUS, to: id)
                if transferWanted {
                    sendCommand(CMD_ENABLE_TRANSFER, to: id)
                }
            } else if activeSwimDeviceIds.contains(id) {
                resumeAfterReconnect(deviceId: id)

                let allPresent = activeSwimDeviceIds.allSatisfy { connected[$0] != nil }
                if allPresent {
                    stopReconnectLoop()
                }
            }
        } else if sessions[id]?.reportChar != nil {
            stateDescription = "Notify ready (missing CMD on \(peripheral.name ?? "device"))"
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        if let error {
            stateDescription = "Value error: \(error.localizedDescription)"
            return
        }

        guard let data = characteristic.value else { return }
        let id = peripheral.identifier

        if characteristic.uuid == reportUUID {
            handleReportData(data, from: id)
            return
        }

        if characteristic.uuid == batteryLevelUUID,
           characteristic.service?.uuid == batteryServiceUUID,
           let expected = sessions[id]?.batteryChar,
           expected === characteristic {
            handleBatteryData(data, from: id)
            return
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didWriteValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        if let error {
            stateDescription = "Write error: \(error.localizedDescription)"
        }
    }
}

// MARK: - Data helpers

private extension Data {

    func readUInt8(at offset: Int) -> UInt8 {
        guard offset < count else { return 0 }
        return self[offset]
    }

    func readUInt16LE(at offset: Int) -> UInt16 {
        guard offset + 2 <= count else { return 0 }
        return withUnsafeBytes { raw in
            let p = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
            let b0 = UInt16(p[offset])
            let b1 = UInt16(p[offset + 1]) << 8
            return b0 | b1
        }
    }

    func readUInt32LE(at offset: Int) -> UInt32 {
        guard offset + 4 <= count else { return 0 }
        return withUnsafeBytes { raw in
            let p = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
            let b0 = UInt32(p[offset])
            let b1 = UInt32(p[offset + 1]) << 8
            let b2 = UInt32(p[offset + 2]) << 16
            let b3 = UInt32(p[offset + 3]) << 24
            return b0 | b1 | b2 | b3
        }
    }

    func readFloat32LE(at offset: Int) -> Float {
        Float(bitPattern: readUInt32LE(at: offset))
    }

    mutating func appendUInt32LE(_ value: UInt32) {
        append(UInt8(value & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8((value >> 16) & 0xFF))
        append(UInt8((value >> 24) & 0xFF))
    }
}
