import Foundation
import os

/// The persisted "share diagnostics" opt-out: a marker file at the root of
/// the Debris container. Checked before saves and uploads — opting out
/// mid-session stops collection at the next event without a restart, and
/// reports queued by previous sessions stop uploading on the next
/// `start()`. The marker survives `purgeLocalData()` so a purge can never
/// silently re-enable collection.
///
/// One instance is shared by everything a reporter starts, so the cached
/// answer stays in step with every toggle.
final class OptOutStore: Sendable {
    static let markerName = "opt-out"

    /// The Debris container (`DebrisContainer.base`) — every file the SDK
    /// writes lives beneath it, which is what makes a one-call purge honest.
    let baseDirectory: URL

    private let logger = Logger(subsystem: "com.debris.reporter", category: "OptOut")
    /// The marker's state: read from disk once, then kept in step with
    /// every toggle. `isOptedOut` sits on the path of every breadcrumb and
    /// capture, so it must not stat the disk each time.
    private let cached = OSAllocatedUnfairLock<Bool?>(initialState: nil)

    init(baseDirectory: URL? = nil) {
        self.baseDirectory = baseDirectory ?? DebrisContainer.base
    }

    private var markerURL: URL {
        baseDirectory.appending(component: Self.markerName)
    }

    var isOptedOut: Bool {
        cached.withLock { value in
            if let value { return value }
            let onDisk = FileManager.default.fileExists(atPath: markerURL.path)
            value = onDisk
            return onDisk
        }
    }

    /// Records the choice. It holds for the rest of this process even when
    /// persisting it fails (disk full) — the return value says whether it
    /// will also hold after a relaunch.
    @discardableResult
    func setOptedOut(_ optedOut: Bool) -> Bool {
        cached.withLock { $0 = optedOut }
        do {
            if optedOut {
                try FileManager.default.createDirectory(
                    at: baseDirectory, withIntermediateDirectories: true)
                try Data().write(to: markerURL)
            } else if FileManager.default.fileExists(atPath: markerURL.path) {
                try FileManager.default.removeItem(at: markerURL)
            }
            return true
        } catch {
            logger.error("""
                Could not persist the opt-out choice (opted out: \(optedOut, privacy: .public)); \
                it holds until the app exits: \(error.localizedDescription, privacy: .public)
                """)
            return false
        }
    }

    /// Deletes everything Debris stored on this device — pending report
    /// queues, breadcrumb session logs, upload status, and the install
    /// token — keeping only the opt-out marker, which is never removed and
    /// rewritten (an opt-out must not read as opted-in mid-purge). A later
    /// opt-in starts from a fresh install token.
    func purgeLocalData() {
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: baseDirectory, includingPropertiesForKeys: nil)) ?? []
        for url in contents where url.lastPathComponent != Self.markerName {
            try? FileManager.default.removeItem(at: url)
        }
    }
}
