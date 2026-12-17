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
/// naming, eviction by count and by bytes, file protection, backup
/// exclusion, corrupt-file deletion.
///
/// A file that can't be *read* is skipped, never deleted: with
/// protection-until-first-unlock, a background launch before the first
/// unlock reads nothing, and deleting then would wipe the whole queue. Only
/// a file that reads but fails to *decode* is corrupt and removed.
actor PendingStore<Report: Codable & Sendable> {
    private let directory: URL
    private let id: @Sendable (Report) -> UUID
    /// Oldest files are evicted beyond this many, or beyond `maxBytes` in
    /// total, so an unreachable server can never grow the queue unbounded —
    /// CPU and disk-write sample trees make a count cap alone too loose.
    nonisolated let maxPending: Int
    nonisolated let maxBytes: Int
    private let fileManager = FileManager.default
    private var lastTimestampMilliseconds: UInt64 = 0

    init(directory: URL, id: @escaping @Sendable (Report) -> UUID, maxPending: Int, maxBytes: Int) {
        self.directory = directory
        self.id = id
        self.maxPending = maxPending
        self.maxBytes = maxBytes
    }

    /// The name of a file at the back of the queue.
    ///
    /// Millisecond prefix makes FIFO order intrinsic to the name; mtime has
    /// coarse granularity and ties nondeterministically. Bumping past the
    /// previous stamp keeps prefixes strictly increasing when several reports
    /// land within one millisecond — otherwise the tie would fall to the UUID
    /// portion of the name and eviction could drop the wrong (newer) report.
    private func nextURL(for reportID: UUID) -> URL {
        let now = UInt64(max(0, Date().timeIntervalSince1970) * 1000)
        let milliseconds = max(now, lastTimestampMilliseconds + 1)
        lastTimestampMilliseconds = milliseconds
        let name = String(format: "%013llu", milliseconds) + "-\(reportID.uuidString).json"
        return directory.appending(component: name)
    }

    func save(_ report: Report) throws {
        try ensureDirectory()
        let url = nextURL(for: id(report))
        let data = try CrashReportCoding.encoder().encode(report)
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: url, options: [.atomic])
        #endif
        try evictOverflow()
    }

    /// All readable pending reports, oldest first. Corrupt files are
    /// deleted; unreadable ones are left for a later read.
    func pendingReports() -> [Report] {
        pendingEntries().map(\.report)
    }

    /// All pending reports with their encoded sizes (the file is the
    /// encoding), oldest first — what the uploader sizes batches by.
    func pendingEntries() -> [PendingEntry<Report>] {
        let decoder = CrashReportCoding.decoder()
        return pendingFilesOldestFirst().compactMap { url in
            guard let data = try? Data(contentsOf: url) else { return nil }
            guard let report = try? decoder.decode(Report.self, from: data) else {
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

    /// Puts reports behind everything else queued, so one that can't get past
    /// a proxy doesn't hold up the rest. Best effort: a file that can't be
    /// renamed keeps its place.
    func moveToBack(reportIDs: [UUID]) {
        for reportID in reportIDs {
            guard let url = pendingFilesOldestFirst().first(where: {
                $0.lastPathComponent.contains(reportID.uuidString)
            }) else { continue }
            try? fileManager.moveItem(at: url, to: nextURL(for: reportID))
        }
    }

    private func ensureDirectory() throws {
        guard fileManager.fileExists(atPath: directory.path) == false else { return }
        // Never leaves the device via backup (see DebrisContainer).
        try DebrisContainer.prepareDataDirectory(directory)
    }

    private func evictOverflow() throws {
        var files = pendingFilesOldestFirst().map { url in
            (url: url, bytes: (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        var totalBytes = files.reduce(0) { $0 + $1.bytes }
        // The newest report always survives, however large.
        while files.count > 1, files.count > maxPending || totalBytes > maxBytes {
            let oldest = files.removeFirst()
            try? fileManager.removeItem(at: oldest.url)
            totalBytes -= oldest.bytes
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
    /// A trimmed tree tops out near 1 MB, so this holds at least ~20 of
    /// the largest reports and every ordinary one up to the count cap.
    static var maxPendingReportBytes: Int { 20_000_000 }

    init(directory: URL? = nil) {
        self.init(
            directory: directory ?? DebrisContainer.base.appending(component: "pending"),
            id: { $0.reportID },
            maxPending: Self.maxPendingReports,
            maxBytes: Self.maxPendingReportBytes
        )
    }
}

extension PendingStore where Report == MetricsReport {
    /// ~1 report/day per device; a month offline is plenty.
    static var maxPendingMetrics: Int { 30 }
    static var maxPendingMetricsBytes: Int { 2_000_000 }

    init(directory: URL? = nil) {
        self.init(
            directory: directory ?? DebrisContainer.base.appending(component: "metrics-pending"),
            id: { $0.reportID },
            maxPending: Self.maxPendingMetrics,
            maxBytes: Self.maxPendingMetricsBytes
        )
    }
}
