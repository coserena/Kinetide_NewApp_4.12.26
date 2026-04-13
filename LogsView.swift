//
//  LogsView.swift
//  SwimWare Connect
//

import SwiftUI

struct LogsView: View {
    @EnvironmentObject var ble: BLEManager

    private let byteFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.allowedUnits = [.useKB, .useMB]
        f.countStyle = .file
        return f
    }()

    var body: some View {
        NavigationView {
            List {
                if ble.logs.isEmpty {
                    Text("No logs yet. Start a swim, stop the swim, and wait for transfer to finish to create CSV files.")
                        .foregroundStyle(.secondary)
                }

                ForEach(ble.logs) { item in
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(item.displayName)
                                    .font(.subheadline.bold())

                                fileBadge(for: item.displayName)
                            }

                            Text("\(byteFormatter.string(fromByteCount: item.bytes)) • \(item.modified.formatted(date: .numeric, time: .shortened))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        Spacer()

                        Button {
                            ble.shareItem = ShareItem(url: item.url)
                        } label: {
                            Image(systemName: "square.and.arrow.up")
                        }
                        .buttonStyle(.borderless)
                    }
                    .contextMenu {
                        Button(role: .destructive) {
                            try? FileManager.default.removeItem(at: item.url)
                            ble.refreshManifest()
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                }
            }
            .navigationTitle("Logs (last 10)")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        ble.refreshManifest()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
            }
        }
        .sheet(item: $ble.shareItem, onDismiss: { ble.shareItem = nil }) { item in
            ShareSheet(activityItems: [item.url])
        }
    }

    @ViewBuilder
    private func fileBadge(for name: String) -> some View {
        let upper = name.uppercased()

        if upper.contains("ALIGNED_META") {
            badge("META")
        } else if upper.contains("FUSION") {
            badge("FUSION")
        } else if upper.contains("COMBINED") {
            badge("COMBINED")
        } else if upper.contains("RAW") {
            badge("RAW")
        } else if upper.contains("ALIGNED") {
            badge("ALIGNED")
        }
    }

    @ViewBuilder
    private func badge(_ text: String) -> some View {
        Text(text)
            .font(.caption2.bold())
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(.thinMaterial)
            .clipShape(Capsule())
    }
}
