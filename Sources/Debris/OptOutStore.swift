import Foundation

/// The persisted "share diagnostics" opt-out: a marker file at the root of
/// the Debris container. Checked before saves and uploads — opting out
/// mid-session stops collection at the next event without a restart, and
/// reports queued by previous sessions stop uploading on the next
/// `start()`. The marker survives `purgeLocalData()` so a purge can never
/// silently re-enable collection.
struct OptOutStore: Sendable {
    static let markerName = "opt-out"

    /// The Debris container (`Application Support/Debris`) — every file the
    /// SDK writes lives beneath it, which is what makes a one-call purge
    /// honest.
    let baseDirectory: URL

    init(baseDirectory: URL? = nil) {
        self.baseDirectory = baseDirectory ?? URL.applicationSupportDirectory
            .appending(component: "Debris")
    }

    private var markerURL: URL {
        baseDirectory.appending(component: Self.markerName)
    }

    var isOptedOut: Bool {
        FileManager.default.fileExists(atPath: markerURL.path)
    }

    func setOptedOut(_ optedOut: Bool) {
        if optedOut {
            try? FileManager.default.createDirectory(
                at: baseDirectory, withIntermediateDirectories: true)
            try? Data().write(to: markerURL)
        } else {
            try? FileManager.default.removeItem(at: markerURL)
        }
    }

    /// Deletes everything Debris stored on this device — pending report
    /// queues, breadcrumb session logs, upload status, and the install
    /// token — keeping only the opt-out marker. A later opt-in starts from
    /// a fresh install token; nothing links across the purge.
    func purgeLocalData() {
        let optedOut = isOptedOut
        try? FileManager.default.removeItem(at: baseDirectory)
        if optedOut {
            setOptedOut(true)
        }
    }
}
