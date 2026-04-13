//
//  ContentView.swift
//  SwimWare Connect
//

import SwiftUI

struct ContentView: View {
    @EnvironmentObject var ble: BLEManager

    var body: some View {
        NavigationView {
            VStack(spacing: 12) {
                // Status
                VStack(alignment: .leading, spacing: 6) {
                    Text("Status: \(ble.stateDescription)")
                        .font(.headline)

                    if let c = ble.countdownText {
                        Text("Countdown: \(c)")
                            .font(.title2)
                            .fontWeight(.semibold)
                    }

                    HStack {
                        Text("Connected: \(ble.connectedNames.count)")
                        Spacer()
                        Text("Packets: \(ble.numPacketsTotal)")
                        Spacer()
                        Text("Dropped: \(ble.droppedTotal)")
                    }
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                }
                .padding(.horizontal)

                // Controls
                VStack(spacing: 10) {
                    HStack(spacing: 10) {
                        Button("Scan") {
                            ble.startScan()
                        }
                        .buttonStyle(.borderedProminent)

                        Button("Stop Scan") {
                            ble.stopScan()
                        }
                        .buttonStyle(.bordered)
                    }

                    HStack(spacing: 10) {
                        Button("Connect All") {
                            ble.connectAllDiscovered()
                        }
                        .buttonStyle(.borderedProminent)

                        Button("Disconnect All") {
                            ble.disconnectAll()
                        }
                        .buttonStyle(.bordered)
                    }

                    HStack(spacing: 10) {
                        Button("Start (5s)") {
                            ble.startRecordingCountdown(seconds: 5)
                        }
                        .buttonStyle(.borderedProminent)

                        Button("Stop Swim") {
                            ble.stopRecording()
                        }
                        .buttonStyle(.bordered)
                    }

                    HStack(spacing: 10) {
                        Button("Refresh Status") {
                            ble.requestStatus()
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(.horizontal)

                // Device lists
                List {
                    Section(header: Text("Discovered")) {
                        if ble.discoveredNames.isEmpty {
                            Text("No Swimware devices found yet.")
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(ble.discoveredNames, id: \.self) { name in
                                Text(name)
                            }
                        }
                    }

                    Section(header: Text("Connected")) {
                        if ble.connectedDevices.isEmpty {
                            Text("No connected devices.")
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(ble.connectedDevices) { d in
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack {
                                        Text(d.name)
                                            .font(.body)
                                        Spacer()
                                        if let b = d.batteryPercent {
                                            Text("\(b)%")
                                                .foregroundStyle(.secondary)
                                        } else {
                                            Text("--%")
                                                .foregroundStyle(.secondary)
                                        }
                                    }

                                    HStack(spacing: 10) {
                                        statusChip(d.recording ? "Recording" : "Idle")
                                        statusChip(d.transferEnabled ? "Transfer On" : "Transfer Off")

                                        if d.caughtUp {
                                            statusChip("Caught Up")
                                        }

                                        if d.transferComplete {
                                            statusChip("Complete")
                                        }
                                    }

                                    if let sessionId = d.sessionId {
                                        Text("Session ID: \(sessionId)")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .padding(.vertical, 2)
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped)
            }
            .navigationTitle("SwimWare Connect")
        }
    }

    @ViewBuilder
    private func statusChip(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color(.secondarySystemFill))
            .clipShape(Capsule())
    }
}
