import DebrisModels
import Foundation

/// Which MetricKit diagnostic kinds Debris collects.
public struct DiagnosticCollection: OptionSet, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let crashes = DiagnosticCollection(rawValue: 1 << 0)
    public static let hangs = DiagnosticCollection(rawValue: 1 << 1)
    public static let cpuExceptions = DiagnosticCollection(rawValue: 1 << 2)
    public static let diskWriteExceptions = DiagnosticCollection(rawValue: 1 << 3)
    public static let appLaunches = DiagnosticCollection(rawValue: 1 << 4)
    public static let memoryExceptions = DiagnosticCollection(rawValue: 1 << 5)
    /// Developer-recorded events via `DebrisReporter.capture` — the call is
    /// explicit, but the plist flag still gates it like every other kind.
    public static let nonFatals = DiagnosticCollection(rawValue: 1 << 6)

    /// OOM terminations are core crash-reporting value, so memory exceptions
    /// are collected by default alongside crashes and hangs; non-fatals are
    /// explicit API calls, so they default on too.
    public static let `default`: DiagnosticCollection = [
        .crashes, .hangs, .memoryExceptions, .nonFatals,
    ]

    init(kindStrings: [String]) {
        var collection: DiagnosticCollection = []
        for string in kindStrings {
            switch string {
            case "crashes": collection.insert(.crashes)
            case "hangs": collection.insert(.hangs)
            case "cpu_exceptions": collection.insert(.cpuExceptions)
            case "disk_write_exceptions": collection.insert(.diskWriteExceptions)
            case "app_launches": collection.insert(.appLaunches)
            case "memory_exceptions": collection.insert(.memoryExceptions)
            case "non_fatals": collection.insert(.nonFatals)
            default: break
            }
        }
        self = collection
    }
}

/// Which MetricKit metric tiers Debris collects.
public struct MetricsCollection: OptionSet, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    /// Performance/stability families: hangTime, hitchTime,
    /// applicationResumeTime, timeToFirstDraw, optimizedTimeToFirstDraw,
    /// extendedLaunch, foreground/backgroundTermination.
    public static let performance = MetricsCollection(rawValue: 1 << 0)
    /// Opt-in CPU/GPU/memory tier: cpuTime, cpuInstructionsCount, peakMemory,
    /// suspendedMemory, gpuTime, metalFrameRate.
    public static let resource = MetricsCollection(rawValue: 1 << 1)

    public static let `default`: MetricsCollection = [.performance]

    /// Parsed from the same `collects` plist array as `DiagnosticCollection`;
    /// each parser ignores the other's strings, so one array serves both.
    init(kindStrings: [String]) {
        var collection: MetricsCollection = []
        for string in kindStrings {
            switch string {
            case "metrics": collection.insert(.performance)
            case "resource_metrics": collection.insert(.resource)
            default: break
            }
        }
        self = collection
    }
}

public struct DebrisConfiguration: Sendable {
    /// The full reports ingest URL, e.g. `https://host/api/v1/reports`
    /// (the plist's `endpoint_url` value, unchanged so existing plists keep
    /// working).
    public var endpoint: URL
    public var apiKey: String
    public var collects: DiagnosticCollection
    public var metricsCollects: MetricsCollection
    /// Minimum seconds between successful upload drains; `0` uploads at every
    /// opportunity. Plist key `upload_interval`. Defaults to daily: MetricKit
    /// delivery is already day-delayed and the dashboard resolves nothing
    /// finer than a day, so one drain per day (at the first launch/foreground
    /// past the interval) adds no visible latency.
    public var uploadInterval: TimeInterval

    /// 24 hours — the default `upload_interval`.
    public static let dailyUploadInterval: TimeInterval = 86_400

    /// Fraction of installs that report at all, 0.001...1; plist key
    /// `sample_rate`, default 1 (everyone). Each install rolls once per
    /// token epoch and is in or out of the reporting cohort wholesale —
    /// the bandwidth lever for large fleets, where the server scales counts
    /// back up by 1/rate. Small fleets should leave this at 1: sampled
    /// counts are estimates, and rare crashes may never be reported.
    ///
    /// Always clamped, however it is set: a positive rate below 0.001
    /// becomes 0.001 (the server's floor); NaN, ≤ 0, or > 1 falls back to 1
    /// like every other malformed config value — never to silent
    /// non-reporting.
    public var sampleRate: Double {
        didSet { sampleRate = Self.clampedSampleRate(sampleRate) }
    }

    static func clampedSampleRate(_ rate: Double) -> Double {
        guard rate.isNaN == false, rate > 0, rate <= 1 else { return 1 }
        return max(rate, SampleRateLimits.range.lowerBound)
    }

    /// https, or http to localhost (127.0.0.1, ::1) for local development
    /// only — anything else would send reports and the API key in cleartext.
    static func isAllowedEndpoint(_ url: URL) -> Bool {
        switch url.scheme?.lowercased() {
        case "https":
            return true
        case "http":
            return ["localhost", "127.0.0.1", "::1"].contains(url.host(percentEncoded: false) ?? "")
        default:
            return false
        }
    }

    /// The metrics ingest URL, derived as a sibling of `endpoint`:
    /// `https://host/api/v1/metrics`.
    public var metricsEndpoint: URL {
        endpoint.deletingLastPathComponent().appending(path: "metrics")
    }

    public init(
        endpoint: URL,
        apiKey: String,
        collects: DiagnosticCollection = .default,
        metricsCollects: MetricsCollection = .default,
        uploadInterval: TimeInterval = DebrisConfiguration.dailyUploadInterval,
        sampleRate: Double = 1
    ) {
        self.endpoint = endpoint
        self.apiKey = apiKey
        self.collects = collects
        self.metricsCollects = metricsCollects
        self.uploadInterval = uploadInterval
        self.sampleRate = Self.clampedSampleRate(sampleRate)
    }
}

public enum DebrisError: Error {
    /// DebrisConfig.plist is missing from the main bundle or malformed.
    /// Download it from the Debris dashboard (app page) and add it to the target.
    case missingOrInvalidConfiguration
    /// `endpoint_url` is not https. Reports and the API key would travel in
    /// cleartext; plain http is accepted only for localhost development.
    case insecureEndpoint
}

/// Bootstrap configuration loaded from DebrisConfig.plist (Bunting pattern):
/// the dashboard generates the plist; the app bundles it; no code-side config.
struct BootstrapConfig: Codable {
    let endpointURL: String
    let apiKey: String
    let collects: [String]?
    let uploadInterval: Double?
    let sampleRate: Double?

    enum CodingKeys: String, CodingKey {
        case endpointURL = "endpoint_url"
        case apiKey = "api_key"
        case collects
        case uploadInterval = "upload_interval"
        case sampleRate = "sample_rate"
    }

    static func load(from bundle: Bundle = .main) throws -> BootstrapConfig {
        guard
            let url = bundle.url(forResource: "DebrisConfig", withExtension: "plist"),
            let data = try? Data(contentsOf: url),
            let config = try? PropertyListDecoder().decode(BootstrapConfig.self, from: data)
        else {
            throw DebrisError.missingOrInvalidConfiguration
        }
        return config
    }

    func configuration() throws -> DebrisConfiguration {
        guard let endpoint = URL(string: endpointURL), apiKey.isEmpty == false else {
            throw DebrisError.missingOrInvalidConfiguration
        }
        guard DebrisConfiguration.isAllowedEndpoint(endpoint) else {
            throw DebrisError.insecureEndpoint
        }
        // `collects` absent → all defaults; present → exactly what's listed.
        return DebrisConfiguration(
            endpoint: endpoint,
            apiKey: apiKey,
            collects: collects.map(DiagnosticCollection.init(kindStrings:)) ?? .default,
            metricsCollects: collects.map(MetricsCollection.init(kindStrings:)) ?? .default,
            uploadInterval: uploadInterval ?? DebrisConfiguration.dailyUploadInterval,
            sampleRate: sampleRate ?? 1
        )
    }
}
