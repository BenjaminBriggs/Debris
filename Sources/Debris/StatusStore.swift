import DebrisModels
import Foundation

/// Small persisted status under `Debris/status/`:
/// - `latest-metrics.json` — the latest wire `MetricsReport`, overwritten per
///   delivery (the debug UI's snapshot source).
/// - `upload-state.json` — the upload-throttle clock.
///
/// Best-effort: reads return nil on missing/corrupt files, writes swallow
/// errors (status is advisory, never load-bearing for report delivery).
actor StatusStore {
    private struct UploadState: Codable {
        var lastSuccessfulUploadDate: Date?
    }

    private let directory: URL
    private let fileManager = FileManager.default

    init(directory: URL? = nil) {
        self.directory = directory ?? URL.applicationSupportDirectory
            .appending(components: "Debris", "status")
    }

    func lastSuccessfulUploadDate() -> Date? {
        read(UploadState.self, from: "upload-state.json")?.lastSuccessfulUploadDate
    }

    func recordSuccessfulUpload(_ date: Date) {
        write(UploadState(lastSuccessfulUploadDate: date), to: "upload-state.json")
    }

    func latestMetrics() -> MetricsReport? {
        read(MetricsReport.self, from: "latest-metrics.json")
    }

    func saveLatestMetrics(_ report: MetricsReport) {
        write(report, to: "latest-metrics.json")
    }

    // MARK: - Files

    private func read<Value: Decodable>(_ type: Value.Type, from name: String) -> Value? {
        guard let data = try? Data(contentsOf: directory.appending(component: name)) else {
            return nil
        }
        return try? CrashReportCoding.decoder().decode(Value.self, from: data)
    }

    private func write<Value: Encodable>(_ value: Value, to name: String) {
        guard let data = try? CrashReportCoding.encoder().encode(value) else { return }
        try? ensureDirectory()
        let url = directory.appending(component: name)
        #if os(iOS)
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try? data.write(to: url, options: [.atomic])
        #endif
    }

    private func ensureDirectory() throws {
        guard fileManager.fileExists(atPath: directory.path) == false else { return }
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        // Like the pending queues: status never leaves the device via backup.
        var url = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }
}
