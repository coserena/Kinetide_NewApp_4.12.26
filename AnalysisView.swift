import SwiftUI
import UniformTypeIdentifiers

enum PoolChoice: String, CaseIterable, Identifiable {
    case yards25 = "A"   // 25 yd
    case meters25 = "B"  // 25 m
    case meters50 = "C"  // 50 m

    var id: String { rawValue }

    var label: String {
        switch self {
        case .yards25:  return "25 yd"
        case .meters25: return "25 m"
        case .meters50: return "50 m"
        }
    }
}

struct AnalysisView: View {
    @EnvironmentObject var ble: BLEManager

    @State private var poolChoice: PoolChoice? = nil
    @State private var selectedURL: URL? = nil
    @State private var report: AnalysisReport?
    @State private var busy = false
    @State private var message = "Pick a pool and a CSV from Logs (or import one), then tap Analyze."
    @State private var showingImporter = false

    var body: some View {
        NavigationView {
            VStack(spacing: 14) {

                // Pool picker
                VStack(alignment: .leading, spacing: 6) {
                    Text("Pool Length")
                        .font(.subheadline)

                    Picker("Pool", selection: Binding(
                        get: { poolChoice },
                        set: { poolChoice = $0 }
                    )) {
                        Text("Select…").tag(PoolChoice?.none)
                        ForEach(PoolChoice.allCases) { p in
                            Text(p.label).tag(PoolChoice?.some(p))
                        }
                    }
                    .pickerStyle(.segmented)
                }

                // CSV chooser
                VStack(alignment: .leading, spacing: 6) {
                    Text("CSV File")
                        .font(.subheadline)

                    if ble.logs.isEmpty {
                        HStack {
                            Text("No logs yet. Start a swim, stop the swim, wait for transfer to finish, or import a CSV.")
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button {
                                ble.refreshManifest()
                            } label: {
                                Image(systemName: "arrow.clockwise")
                            }
                            .buttonStyle(.bordered)
                        }
                    } else {
                        Menu {
                            ForEach(ble.logs) { item in
                                Button {
                                    selectedURL = item.url
                                } label: {
                                    HStack {
                                        Text(item.displayName)
                                        Spacer()
                                        fileBadge(for: item.displayName)
                                    }
                                }
                            }
                        } label: {
                            HStack {
                                Image(systemName: "doc")
                                Text(selectedURL?.lastPathComponent ?? "Choose a CSV…")
                                    .lineLimit(1)
                                Spacer()
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                    }

                    HStack(spacing: 8) {
                        Button {
                            ble.refreshManifest()
                        } label: {
                            Label("Refresh", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.bordered)

                        if let url = selectedURL {
                            Button {
                                ble.shareItem = ShareItem(url: url)
                            } label: {
                                Label("Share Selected", systemImage: "square.and.arrow.up")
                            }
                            .buttonStyle(.bordered)
                        }

                        Button {
                            showingImporter = true
                        } label: {
                            Label("Import from Files…", systemImage: "tray.and.arrow.down")
                        }
                        .buttonStyle(.bordered)
                    }
                }

                // Analyze controls
                HStack(spacing: 12) {
                    Button {
                        runAnalysis()
                    } label: {
                        Label("Analyze", systemImage: "waveform.path.ecg.rectangle")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(busy || poolChoice == nil || selectedURL == nil)

                    if let last = ble.lastCSVURL {
                        Button {
                            selectedURL = last
                        } label: {
                            Label("Use Last CSV", systemImage: "clock.arrow.circlepath")
                        }
                        .buttonStyle(.bordered)
                        .disabled(busy)
                    }
                }

                Divider().padding(.vertical, 4)

                // Results
                if busy {
                    ProgressView("Analyzing…")
                        .padding(.top, 12)
                } else if let report {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("File: \(report.filename)")
                                .font(.headline)

                            if let start = report.startedAt {
                                Text(String(format: "Start: %.3f s", start))
                            }
                            if let stop = report.stoppedAt {
                                Text(String(format: "Stop: %.3f s", stop))
                            }
                            if let dur = report.duration {
                                Text(String(format: "Duration: %.3f s", dur))
                            }

                            Text(report.summary)
                                .font(.subheadline)
                                .padding(.vertical, 4)

                            if !report.laps.isEmpty {
                                Divider().padding(.vertical, 6)

                                Text("Detected Laps")
                                    .font(.headline)

                                VStack(alignment: .leading, spacing: 8) {
                                    ForEach(report.laps) { lap in
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text("Lap \(lap.index): \(lap.label)")
                                                .font(.subheadline.weight(.semibold))

                                            HStack(spacing: 12) {
                                                if let time = lap.time {
                                                    Text(String(format: "Time %.3f s", time))
                                                }
                                                if let velocity = lap.velocity_mps {
                                                    Text(String(format: "Vel %.3f m/s", velocity))
                                                }
                                            }
                                            .font(.caption)
                                            .foregroundStyle(.secondary)

                                            HStack(spacing: 12) {
                                                if let pace = lap.pace50_s {
                                                    Text(String(format: "50 Pace %.3f s", pace))
                                                }
                                                if let turn = lap.turnTime_s {
                                                    Text(String(format: "Turn %.3f s", turn))
                                                }
                                            }
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        }
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(.vertical, 2)
                                    }
                                }
                            }

                            Divider().padding(.vertical, 6)

                            Text(report.rawLog)
                                .font(.system(.footnote, design: .monospaced))
                                .multilineTextAlignment(.leading)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal)
                    }
                } else {
                    Text(message)
                        .foregroundStyle(.secondary)
                        .padding(.top, 6)
                }

                Spacer()
            }
            .padding()
            .navigationTitle("Analysis")
            .onAppear {
                if ble.logs.isEmpty {
                    ble.refreshManifest()
                }
            }
        }
        .sheet(item: $ble.shareItem, onDismiss: { ble.shareItem = nil }) { item in
            ShareSheet(activityItems: [item.url])
        }
        .fileImporter(
            isPresented: $showingImporter,
            allowedContentTypes: [UTType.commaSeparatedText, .text, .data],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else {
                    message = "No file selected."
                    return
                }
                importCSV(from: url)

            case .failure(let error):
                message = "Import failed: \(error.localizedDescription)"
            }
        }
    }

    // MARK: - Import helper

    private func importCSV(from externalURL: URL) {
        var needsStop = false
        if externalURL.startAccessingSecurityScopedResource() {
            needsStop = true
        }
        defer {
            if needsStop { externalURL.stopAccessingSecurityScopedResource() }
        }

        do {
            let fm = FileManager.default
            let docs = try fm.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            let importedDir = docs.appendingPathComponent("Imported", isDirectory: true)

            if !fm.fileExists(atPath: importedDir.path) {
                try fm.createDirectory(at: importedDir, withIntermediateDirectories: true)
            }

            let baseName = externalURL.lastPathComponent.isEmpty ? "import.csv" : externalURL.lastPathComponent
            var dest = importedDir.appendingPathComponent(baseName)

            if fm.fileExists(atPath: dest.path) {
                let stem = dest.deletingPathExtension().lastPathComponent
                let ext = dest.pathExtension
                let tag = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
                let newName = "\(stem)_\(tag).\(ext.isEmpty ? "csv" : ext)"
                dest = importedDir.appendingPathComponent(newName)
            }

            if fm.fileExists(atPath: dest.path) {
                try fm.removeItem(at: dest)
            }

            try fm.copyItem(at: externalURL, to: dest)

            selectedURL = dest
            report = nil
            message = "Imported \(dest.lastPathComponent). Ready to analyze."
        } catch {
            message = "Could not import file: \(error.localizedDescription)"
        }
    }

    // MARK: - Analysis

    private func runAnalysis() {
        guard let pool = poolChoice else {
            message = "Please choose a pool length first."
            return
        }

        guard let url = selectedURL else {
            message = "Please choose or import a CSV file."
            return
        }

        busy = true
        report = nil
        message = ""

        let choiceChar = Character(pool.rawValue)

        Task.detached {
            let mgr = AnalysisManager()
            let rep = mgr.analyze(url: url, poolChoice: choiceChar)
            await MainActor.run {
                self.report = rep
                self.busy = false
                if rep.summary.isEmpty {
                    self.message = "Analysis finished."
                }
            }
        }
    }

    // MARK: - File badges

    @ViewBuilder
    private func fileBadge(for name: String) -> some View {
        let upper = name.uppercased()

        if upper.contains("COMBINED") {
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
