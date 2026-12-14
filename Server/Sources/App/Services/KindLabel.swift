import DebrisModels

/// What the dashboard calls each diagnostic kind. The raw values stay the
/// identifiers — URLs, filters, CSV columns, the badge's CSS class — but
/// nobody should have to read "cpuException". Lower case like every other
/// badge, worded as the group titles word them ("CPU exception in …").
extension DiagnosticKind {
    var displayName: String {
        switch self {
        case .crash: "crash"
        case .hang: "hang"
        case .cpuException: "CPU exception"
        case .diskWriteException: "disk writes"
        case .appLaunch: "slow launch"
        case .memoryException: "out of memory"
        case .nonFatal: "non-fatal"
        }
    }

    /// The display name for a stored raw kind; an unknown raw value (a
    /// future SDK's) shows as itself rather than disappearing.
    static func displayName(for raw: String) -> String {
        DiagnosticKind(rawValue: raw)?.displayName ?? raw
    }
}
