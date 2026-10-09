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
    static var base: URL {
        let root = URL.applicationSupportDirectory.appending(component: "Debris")
        #if os(macOS) || targetEnvironment(macCatalyst)
        return root.appending(
            component: Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName)
        #else
        return root
        #endif
    }
}
