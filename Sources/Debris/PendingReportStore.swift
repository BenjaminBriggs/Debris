import DebrisModels
import Foundation

/// Disk queue of reports awaiting upload: one `<reportID>.json` per report in
/// Application Support. Survives offline periods and app terminations; files
/// are removed only after the server accepts them (or permanently rejects).
actor PendingReportStore {
    /// Oldest files are evicted beyond this, so an unreachable server can
    /// never grow the queue unbounded.
    static let maxPendingReports = 100

    private let directory: URL
    private let fileManager = FileManager.default

    init(directory: URL? = nil) {
        self.directory = directory ?? URL.applicationSupportDirectory
            .appending(components: "Debris", "pending")
    }

    func save(_ report: CrashReport) throws {
        try ensureDirectory()
        let url = directory.appending(component: "\(report.reportID.uuidString).json")
        let data = try CrashReportCoding.encoder().encode(report)
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: url, options: [.atomic])
        #endif
        try evictOverflow()
    }

    /// All pending reports, oldest first. Unreadable files are deleted.
    func pendingReports() -> [CrashReport] {
        let decoder = CrashReportCoding.decoder()
        return pendingFilesOldestFirst().compactMap { url in
            guard
                let data = try? Data(contentsOf: url),
                let report = try? decoder.decode(CrashReport.self, from: data)
            else {
                try? fileManager.removeItem(at: url)
                return nil
            }
            return report
        }
    }

    func remove(reportIDs: [UUID]) {
        for id in reportIDs {
            try? fileManager.removeItem(
                at: directory.appending(component: "\(id.uuidString).json")
            )
        }
    }

    private func ensureDirectory() throws {
        guard fileManager.fileExists(atPath: directory.path) == false else { return }
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        // Crash data should not leave the device via backup either.
        var url = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    private func evictOverflow() throws {
        let files = pendingFilesOldestFirst()
        let overflow = files.count - Self.maxPendingReports
        guard overflow > 0 else { return }
        for url in files.prefix(overflow) {
            try? fileManager.removeItem(at: url)
        }
    }

    private func pendingFilesOldestFirst() -> [URL] {
        let contents = (try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        )) ?? []
        return contents
            .filter { $0.pathExtension == "json" }
            .sorted { lhs, rhs in
                let lhsDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey])
                    .contentModificationDate) ?? .distantPast
                let rhsDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey])
                    .contentModificationDate) ?? .distantPast
                return lhsDate < rhsDate
            }
    }
}
