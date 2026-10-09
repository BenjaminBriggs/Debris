import Debris
import DebrisDebugUI
import SwiftUI

/// The pipeline-verification harness: start Debris against a local
/// DebrisServer, trigger each diagnostic kind, and watch the report land on
/// the dashboard. MetricKit generally delivers diagnostics on the launch
/// AFTER the incident; for the minutes-not-days loop use Xcode's
/// **Debug ▸ Simulate MetricKit Payloads**, which feeds sample reports to
/// the running app immediately.
enum ReporterStart {
    /// `try?` would swallow a broken DebrisConfig.plist — the number-one
    /// integration failure. The error is captured for the UI instead.
    static let error: String? = {
        do {
            try DebrisReporter.shared.start()
            return nil
        } catch {
            return String(describing: error)
        }
    }()
}

@main struct ExampleApp: App {
    init() {
        _ = ReporterStart.error
    }

    var body: some Scene {
        WindowGroup {
            NavigationStack {
                ContentView()
            }
        }
    }
}

struct ContentView: View {
    /// Mirrors the persisted toggle; the button label must follow it.
    @State private var collectionEnabled = DebrisReporter.shared.isCollectionEnabled
    @State private var optOutNotSaved = false

    var body: some View {
        List {
            Section("Reporter") {
                if let error = ReporterStart.error {
                    Text("start() failed: \(error)")
                        .foregroundStyle(.red)
                    Text("Register an app on the dashboard (Apps ▸ Register) and drop its DebrisConfig.plist into Example/Example/.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Reporter started")
                    NavigationLink("Debris status (DebrisDebugUI)") {
                        DebrisStatusView()
                    }
                }
            }

            Section("Record") {
                Button("Add breadcrumb") {
                    DebrisReporter.shared.addBreadcrumb("example breadcrumb tapped")
                }
                Button("Capture non-fatal") {
                    DebrisReporter.shared.addBreadcrumb("about to capture non-fatal")
                    DebrisReporter.shared.capture(
                        "Example non-fatal",
                        key: "example-non-fatal",
                        context: ["screen": "ContentView"]
                    )
                }
            }

            Section("Terminate (reports deliver on the NEXT launch)") {
                Button("Crash (fatalError)", role: .destructive) {
                    DebrisReporter.shared.addBreadcrumb("crash button tapped")
                    fatalError("Debris example crash")
                }
                Button("Hang the main thread (8s)", role: .destructive) {
                    DebrisReporter.shared.addBreadcrumb("hang button tapped")
                    Thread.sleep(forTimeInterval: 8)
                }
                Button("Exhaust memory (OOM)", role: .destructive) {
                    DebrisReporter.shared.addBreadcrumb("oom button tapped")
                    var hoard: [[UInt8]] = []
                    while true {
                        hoard.append([UInt8](repeating: 1, count: 64 * 1024 * 1024))
                    }
                }
            }

            Section("Privacy") {
                Button(collectionEnabled ? "Disable collection (opt out)" : "Enable collection") {
                    optOutNotSaved = DebrisReporter.shared
                        .setCollectionEnabled(collectionEnabled == false) == false
                    collectionEnabled = DebrisReporter.shared.isCollectionEnabled
                }
                if optOutNotSaved {
                    Text("The choice couldn't be saved; it applies until the app quits.")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                Button("Purge local Debris data", role: .destructive) {
                    DebrisReporter.shared.purgeLocalData()
                }
            }

            Section {
                Text("""
                Fast loop: run on a device or simulator, then use Xcode's \
                Debug ▸ Simulate MetricKit Payloads — sample diagnostics \
                arrive immediately in the running app and upload on the \
                next drain. Real incidents deliver on the launch after \
                they happen.
                """)
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Debris Example")
        .onAppear {
            DebrisReporter.shared.addBreadcrumb("main content shown")
        }
    }
}

#Preview {
    NavigationStack {
        ContentView()
    }
}
