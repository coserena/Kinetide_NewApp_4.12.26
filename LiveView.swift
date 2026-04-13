//
//  LiveView.swift
//  SwimWare Connect
//

import SwiftUI

struct LiveView: View {
    @EnvironmentObject var ble: BLEManager

    var body: some View {
        NavigationView {
            VStack(spacing: 12) {

                VStack(alignment: .leading, spacing: 6) {
                    Text("Status: \(ble.stateDescription)")
                        .font(.headline)

                    Text("Connected: \(ble.connectedDevices.count)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)

                    Text("Live view shows the latest in-swim samples. After Stop Swim, devices finish syncing remaining flash data.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal)

                List {
                    if ble.connectedDevices.isEmpty {
                        Text("No connected devices. Live data will appear when devices reconnect.")
                            .foregroundStyle(.secondary)
                    }
                    else if ble.liveDevices.isEmpty {
                        Text("Waiting for in-swim samples or device catch-up…")
                            .foregroundStyle(.secondary)
                    }
                    else {
                        ForEach(ble.liveDevices) { d in
                            VStack(alignment: .leading, spacing: 6) {

                                Text(d.name)
                                    .font(.headline)

                                HStack {
                                    Text("Session \(d.sessionId)")
                                    Spacer()
                                    Text("Seq \(d.sequenceNumber)")
                                }
                                .font(.caption)
                                .foregroundStyle(.secondary)

                                Text(String(format: "t = %.3f s", d.lastTimeS))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)

                                VStack(alignment: .leading, spacing: 4) {
                                    Text(
                                        String(
                                            format: "acc (raw):   x %.3f   y %.3f   z %.3f",
                                            d.acc.0,
                                            d.acc.1,
                                            d.acc.2
                                        )
                                    )

                                    Text(
                                        String(
                                            format: "gyro:        x %.3f   y %.3f   z %.3f",
                                            d.gyro.0,
                                            d.gyro.1,
                                            d.gyro.2
                                        )
                                    )

                                    Text(
                                        String(
                                            format: "mag:         x %.2f   y %.2f   z %.2f",
                                            d.mag.0,
                                            d.mag.1,
                                            d.mag.2
                                        )
                                    )
                                }
                                .font(.system(.footnote, design: .monospaced))
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }
                .listStyle(.insetGrouped)
            }
            .navigationTitle("Live")
        }
    }
}
