import DebrisModels
import Foundation

/// Builds the wire report for a developer-recorded non-fatal. Every other
/// report kind gets its environment from MetricKit; a non-fatal is recorded
/// in-process, so the equivalent fields come from Bundle/ProcessInfo/sysctl —
/// the same information, one source earlier. The reporting window is today,
/// day-coarse, matching the privacy contract.
enum NonFatalReport {
    static func report(diagnostic: Diagnostic, now: Date = Date()) -> CrashReport {
        let bundle = Bundle.main
        let info = bundle.infoDictionary ?? [:]
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let osVersion = os.patchVersion == 0
            ? "\(os.majorVersion).\(os.minorVersion)"
            : "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        let day = Calendar(identifier: .gregorian).startOfDay(for: now)

        return CrashReport(
            appBundleID: bundle.bundleIdentifier ?? "",
            appVersion: info["CFBundleShortVersionString"] as? String ?? "",
            buildNumber: info["CFBundleVersion"] as? String ?? "",
            osVersion: osVersion,
            platform: platform,
            deviceModel: hardwareModel(),
            platformArchitecture: architecture,
            lowPowerModeEnabled: ProcessInfo.processInfo.isLowPowerModeEnabled,
            windowStart: day,
            windowEnd: day,
            diagnostics: [diagnostic]
        )
    }

    // MARK: - Admission and trimming (capture()'s testable core)

    /// Non-fatals recorded per session before further captures are dropped —
    /// a hot loop calling `capture` must not flood the queue (breadcrumbs
    /// set the 100-per-session precedent).
    static let maxPerSession = 100
    static let maxMessageLength = 500
    static let maxKeyLength = 200
    static let maxContextPairs = 20
    static let maxContextKeyLength = 64
    static let maxContextValueLength = 200

    /// `capture()`'s admission rule: the `non_fatals` collect flag gates the
    /// API like every other kind, and the per-session cap holds.
    static func admits(captured: Int, collectsNonFatals: Bool) -> Bool {
        collectsNonFatals && captured < maxPerSession
    }

    struct Trimmed: Equatable {
        var message: String
        var key: String?
        var context: [String: String]?
    }

    /// Oversize input trims deterministically (sorted keys) rather than
    /// dropping the event; truncated context keys can collide, first wins.
    static func trimmed(
        message: String, key: String?, context: [String: String]?
    ) -> Trimmed {
        let trimmedContext: [String: String]? = context.flatMap { pairs in
            guard pairs.isEmpty == false else { return nil }
            let kept = pairs.sorted { $0.key < $1.key }.prefix(maxContextPairs)
            return Dictionary(kept.map { pair in
                (
                    String(pair.key.prefix(maxContextKeyLength)),
                    String(pair.value.prefix(maxContextValueLength))
                )
            }, uniquingKeysWith: { first, _ in first })
        }
        return Trimmed(
            message: String(message.prefix(maxMessageLength)),
            key: key.map { String($0.prefix(maxKeyLength)) },
            context: trimmedContext
        )
    }

    private static var platform: String {
        #if os(macOS)
        "macOS"
        #elseif os(visionOS)
        "visionOS"
        #else
        "iOS"
        #endif
    }

    private static var architecture: String? {
        #if arch(arm64)
        "arm64"
        #elseif arch(x86_64)
        "x86_64"
        #else
        nil
        #endif
    }

    /// Hardware family, e.g. "iPhone15,3" / "Mac15,6" — the value MetricKit
    /// reports as `deviceType`.
    private static func hardwareModel() -> String {
        #if os(macOS)
        let key = "hw.model"
        #else
        let key = "hw.machine"
        #endif
        var size = 0
        guard sysctlbyname(key, nil, &size, nil, 0) == 0, size > 0 else { return "" }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctlbyname(key, &bytes, &size, nil, 0) == 0 else { return "" }
        return String(decoding: bytes.prefix(while: { $0 != 0 }), as: UTF8.self)
    }
}
