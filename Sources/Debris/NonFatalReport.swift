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
