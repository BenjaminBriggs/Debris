import DebrisModels
import Foundation

/// Disk log of app-recorded breadcrumbs, one JSON file per app session.
///
/// MetricKit delivers a crash on the launch *after* it happens, so the trail
/// attached to a crash is the previous session's log. This is best effort: if
/// several sessions pass before MetricKit delivers, the trail can be from a
/// more recent session than the crash.
///
/// Privacy: crumb times are offsets from session start; wall-clock time is
/// used only in local file names for ordering and never leaves the device.
///
/// A purge (`purgeLocalData()`) deletes the session log out from under this
/// actor. Every entry point notices the missing file and drops the
/// in-memory trail, so nothing recorded before a purge attaches to a report
/// after it, and new crumbs land in a fresh log.
actor BreadcrumbStore {
    static let maxBreadcrumbsPerSession = 100
    static let maxMessageLength = 200
    /// Session logs kept on disk (the current one plus recent history).
    static let maxSessionLogs = 5

    private let directory: URL
    private let fileManager = FileManager.default
    private let sessionStart: Date
    private var sessionURL: URL?
    private var crumbs: [Breadcrumb] = []

    init(directory: URL? = nil, sessionStart: Date = Date()) {
        self.directory = directory ?? DebrisContainer.base.appending(component: "breadcrumbs")
        self.sessionStart = sessionStart
    }

    /// Creates this session's (empty) log and prunes old ones, so a session
    /// that records no crumbs yields an empty trail rather than a stale one.
    func beginSession() {
        ensureSessionFile()
    }

    /// `date` is captured at the call site so rapid crumbs keep correct
    /// offsets even when their tasks reach the actor out of order.
    func add(message: String, at date: Date = Date()) {
        resetIfPurged()
        ensureSessionFile()
        crumbs.append(Breadcrumb(
            sessionOffsetSeconds: max(0, date.timeIntervalSince(sessionStart)),
            message: String(message.prefix(Self.maxMessageLength))
        ))
        crumbs.sort { $0.sessionOffsetSeconds < $1.sessionOffsetSeconds }
        if crumbs.count > Self.maxBreadcrumbsPerSession {
            crumbs.removeFirst(crumbs.count - Self.maxBreadcrumbsPerSession)
        }
        persist()
    }

    /// This session's trail so far, oldest first — attached to non-fatals,
    /// which happen mid-session (crashes get the *previous* session's trail).
    func currentSessionBreadcrumbs() -> [Breadcrumb] {
        resetIfPurged()
        return crumbs
    }

    /// The most recent completed session's trail, oldest first.
    func previousSessionBreadcrumbs() -> [Breadcrumb] {
        resetIfPurged()
        ensureSessionFile()
        // Compare names, not URLs: directory listings return standardized
        // paths (/private/var/…) that never equal the /var/… we built.
        let sessionName = sessionURL?.lastPathComponent
        guard
            let previous = logsNewestFirst().first(where: { $0.lastPathComponent != sessionName }),
            let data = try? Data(contentsOf: previous),
            let trail = try? JSONDecoder().decode([Breadcrumb].self, from: data)
        else { return [] }
        return trail.sorted { $0.sessionOffsetSeconds < $1.sessionOffsetSeconds }
    }

    /// The session log vanished (a purge): forget the trail and the dead
    /// URL so the next write starts a fresh log.
    private func resetIfPurged() {
        guard let sessionURL, fileManager.fileExists(atPath: sessionURL.path) == false else { return }
        crumbs = []
        self.sessionURL = nil
    }

    private func ensureSessionFile() {
        guard sessionURL == nil else { return }
        do {
            try ensureDirectory()
            let milliseconds = UInt64(max(0, sessionStart.timeIntervalSince1970) * 1000)
            let name = String(format: "%013llu", milliseconds)
                + "-" + UUID().uuidString.prefix(8) + ".json"
            sessionURL = directory.appending(component: name)
            persist()
            pruneOldLogs()
        } catch {
            sessionURL = nil
        }
    }

    private func persist() {
        guard let sessionURL, let data = try? JSONEncoder().encode(crumbs) else { return }
        #if os(iOS)
        try? data.write(to: sessionURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try? data.write(to: sessionURL, options: [.atomic])
        #endif
    }

    private func pruneOldLogs() {
        for url in logsNewestFirst().dropFirst(Self.maxSessionLogs) {
            try? fileManager.removeItem(at: url)
        }
    }

    private func logsNewestFirst() -> [URL] {
        let contents = (try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return contents
            .filter { $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    private func ensureDirectory() throws {
        guard fileManager.fileExists(atPath: directory.path) == false else { return }
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        // Breadcrumbs should not leave the device via backup either.
        var url = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }
}
