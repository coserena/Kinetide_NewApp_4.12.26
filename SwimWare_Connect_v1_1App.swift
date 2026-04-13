import SwiftUI

@main
struct SwimWare_ConnectApp: App {
    @StateObject private var ble = BLEManager()
    @StateObject private var legacyBLE = LegacyBLEManager()

    var body: some Scene {
        WindowGroup {
            TabView {
                ContentView()
                    .tabItem {
                        Label("Control", systemImage: "dot.radiowaves.left.and.right")
                    }

                LegacyContentView()
                    .tabItem {
                        Label("Legacy", systemImage: "clock.arrow.circlepath")
                    }

                LiveView()
                    .tabItem {
                        Label("Live", systemImage: "waveform.path.ecg")
                    }

                LogsView()
                    .tabItem {
                        Label("Logs", systemImage: "doc.text")
                    }

                AnalysisView()
                    .tabItem {
                        Label("Analysis", systemImage: "chart.line.text.clipboard")
                    }
            }
            .environmentObject(ble)
            .environmentObject(legacyBLE)
        }
    }
}
