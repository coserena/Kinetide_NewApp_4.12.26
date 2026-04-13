//
//  LegacyContentView.swift
//  SwimWare Connect v1.1
//
//  Created by Connie Hsu on 4/9/26.
//


import SwiftUI

struct LegacyContentView: View {
    @EnvironmentObject var legacyBLE: LegacyBLEManager
    @EnvironmentObject var ble: BLEManager

    var body: some View {
        NavigationView {
            VStack(spacing: 16) {
                Text("Legacy Device Capture")
                    .font(.title2.bold())

                VStack(alignment: .leading, spacing: 8) {
                    Text("Legacy State: \(legacyBLE.stateDescription)")
                    Text("Legacy Device: \(legacyBLE.connectedName ?? "—")")
                    Text("Packets: \(legacyBLE.numPackets)")
                    Text("Dropped: \(legacyBLE.dropped)")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
                .background(Color(.secondarySystemBackground))
                .cornerRadius(12)

                VStack(spacing: 10) {
                    Button("Pause New BLE System") {
                        ble.stopScan()
                        ble.disconnectAll()
                    }
                    .buttonStyle(.bordered)

                    HStack(spacing: 10) {
                        Button("Scan & Connect Legacy") {
                            ble.stopScan()
                            ble.disconnectAll()
                            legacyBLE.startScan()
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(legacyBLE.isBusy)

                        Button("Cancel Legacy") {
                            legacyBLE.cancel()
                        }
                        .buttonStyle(.bordered)
                        .disabled(!legacyBLE.canCancel)
                    }

                    Button {
                        if let url = legacyBLE.lastCSVURL {
                            legacyBLE.shareItem = ShareItem(url: url)
                        }
                    } label: {
                        Label("Share Last Legacy CSV", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(.bordered)
                    .disabled(legacyBLE.lastCSVURL == nil)
                }

                if !legacyBLE.logs.isEmpty {
                    List {
                        Section("Legacy CSV Logs") {
                            ForEach(legacyBLE.logs) { log in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(log.displayName)
                                        .font(.body)

                                    Text("\(ByteCountFormatter.string(fromByteCount: log.bytes, countStyle: .file))")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                } else {
                    Spacer()
                    Text("Press the device button to start. The legacy tab saves CSV on disconnect.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
            }
            .padding()
            .navigationTitle("Legacy")
        }
        .sheet(item: $legacyBLE.shareItem, onDismiss: { legacyBLE.shareItem = nil }) { item in
            ShareSheet(activityItems: [item.url])
        }
    }
}