import Foundation

/// The directory every file Debris writes lives under — which is what
/// makes a one-call purge honest.
///
/// On iOS-family platforms Application Support is already inside the app's
/// own container. A non-sandboxed Mac app's Application Support is shared
/// by every app the user runs, so there the bundle identifier scopes it:
/// otherwise two apps embedding Debris would share one install token, one
/// opt-out, and one queue.
enum DebrisContainer {
    /// The subdirectories that hold report data. Each is excluded from
    /// backup; the opt-out marker sits in `base` itself and is backed up on
    /// purpose, so a restored device keeps the user's choice.
    static let dataDirectoryNames = ["pending", "metrics-pending", "status", "breadcrumbs"]

    static var base: URL {
        let root = URL.applicationSupportDirectory.appending(component: "Debris")
        #if os(macOS) || targetEnvironment(macCatalyst)
        return root.appending(
            component: Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName)
        #else
        return root
        #endif
    }

    /// Creates `directory` if needed and marks it excluded from backup —
    /// every time, not only on creation. The stores used to set the flag
    /// only when they created the directory themselves, so when the install
    /// token store created `status/` first, nothing ever excluded it, and a
    /// restore within the token's 30-day epoch gave two devices one token.
    static func prepareDataDirectory(_ directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var url = directory
        if (try? url.resourceValues(forKeys: [.isExcludedFromBackupKey]))?.isExcludedFromBackup == true {
            return
        }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }

    /// Run once at start: repairs installs whose directories were created
    /// without the flag. Best-effort, like every store write.
    static func prepareDataDirectories(in base: URL) {
        for name in dataDirectoryNames {
            try? prepareDataDirectory(base.appending(component: name))
        }
    }
}
