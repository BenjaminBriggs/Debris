import DebrisModels
import Foundation

/// One queued report and its encoded size in bytes.
struct PendingEntry<Report: Sendable>: Sendable {
    let report: Report
    let bytes: Int
}

/// Disk queue of reports awaiting upload: one `<reportID>.json` per report in
/// Application Support. Survives offline periods and app terminations; files
/// are removed only after the server accepts them (or permanently rejects).
///
/// Generic over the wire report type — diagnostics (`Debris/pending`) and
/// metrics (`Debris/metrics-pending`) share all the mechanics: ms-prefix FIFO
/// naming, eviction, file protection, backup exclusion, corrupt-file deletion.
actor PendingStore<Report: Codable & Sendable> {
    private let directory: URL
    private let id: @Sendable (Report) -> UUID
    /// Oldest files are evicted beyond this, so an unreachable server can
    /// never grow the queue unbounded.
    nonisolated let maxPending: Int
    private let fileManager = FileManager.default
    private var lastTimestampMilliseconds: UInt64 = 0

    init(directory: URL, id: @escaping @Sendable (Report) -> UUID, maxPending: Int) {
        self.directory = directory
        self.id = id
        self.maxPending = maxPending
    }

    func save(_ report: Report) throws {
        try ensureDirectory()
        // Millisecond prefix makes FIFO order intrinsic to the name; mtime
        // has coarse granularity and ties nondeterministically. Bumping past
        // the previous stamp keeps prefixes strictly increasing when several
        // reports land within one millisecond — otherwise the tie would fall
        // to the UUID portion of the name and eviction could drop the wrong
        // (newer) report.
        let now = UInt64(max(0, Date().timeIntervalSince1970) * 1000)
        let milliseconds = max(now, lastTimestampMilliseconds + 1)
        lastTimestampMilliseconds = milliseconds
        let name = String(format: "%013llu", milliseconds) + "-\(id(report).uuidString).json"
        let url = directory.appending(component: name)
        let data = try CrashReportCoding.encoder().encode(report)
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: url, options: [.atomic])
        #endif
        try evictOverflow()
    }

    /// All pending reports, oldest first. Unreadable files are deleted.
    func pendingReports() -> [Report] {
        pendingEntries().map(\.report)
    }

    /// All pending reports with their encoded sizes (the file is the
    /// encoding), oldest first — what the uploader sizes batches by.
    func pendingEntries() -> [PendingEntry<Report>] {
        let decoder = CrashReportCoding.decoder()
        return pendingFilesOldestFirst().compactMap { url in
            guard
                let data = try? Data(contentsOf: url),
                let report = try? decoder.decode(Report.self, from: data)
            else {
                try? fileManager.removeItem(at: url)
                return nil
            }
            return PendingEntry(report: report, bytes: data.count)
        }
    }

    /// Number of pending files (no decode; corrupt files count until read).
    func count() -> Int {
        pendingFilesOldestFirst().count
    }

    func remove(reportIDs: [UUID]) {
        guard reportIDs.isEmpty == false else { return }
        let names = Set(reportIDs.map(\.uuidString))
        for url in pendingFilesOldestFirst()
        where names.contains(where: { url.lastPathComponent.contains($0) }) {
            try? fileManager.removeItem(at: url)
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
        let overflow = files.count - maxPending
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
            .sorted { sortKey(for: $0) < sortKey(for: $1) }
    }

    /// Timestamp-prefixed names sort by name; files from before the prefix
    /// existed fall back to mtime. The name tiebreak keeps order deterministic.
    private func sortKey(for url: URL) -> (TimeInterval, String) {
        let name = url.lastPathComponent
        let prefix = name.prefix(while: \.isNumber)
        if prefix.count == 13, let milliseconds = TimeInterval(prefix) {
            return (milliseconds / 1000, name)
        }
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey])
            .contentModificationDate) ?? .distantPast
        return (modified.timeIntervalSince1970, name)
    }
}

/// The diagnostics queue, under its historical name.
typealias PendingReportStore = PendingStore<CrashReport>

extension PendingStore where Report == CrashReport {
    static var maxPendingReports: Int { 100 }

    init(directory: URL? = nil) {
        self.init(
            directory: directory ?? URL.applicationSupportDirectory
                .appending(components: "Debris", "pending"),
            id: { $0.reportID },
            maxPending: Self.maxPendingReports
        )
    }
}

extension PendingStore where Report == MetricsReport {
    /// ~1 report/day per device; a month offline is plenty.
    static var maxPendingMetrics: Int { 30 }

    init(directory: URL? = nil) {
        self.init(
            directory: directory ?? URL.applicationSupportDirectory
                .appending(components: "Debris", "metrics-pending"),
            id: { $0.reportID },
            maxPending: Self.maxPendingMetrics
        )
    }
}
