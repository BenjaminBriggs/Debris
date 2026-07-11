import Foundation

/// The POST body for `/api/v1/metrics`.
public struct MetricsSubmission: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var reports: [MetricsReport]

    public init(schemaVersion: Int = CrashReportSchema.current, reports: [MetricsReport]) {
        self.schemaVersion = schemaVersion
        self.reports = reports
    }
}

/// One MetricKit daily metric report, mapped to the wire.
///
/// Privacy: enforced structurally — these types have no fields for location,
/// cellular, luminance, file counts/sizes/capacity, WiFi/cellular transfer,
/// signpost, or StateReporting families, so none can ever be encoded. The
/// only identifier is the 30-day rotating `installToken` (the crash-free
/// *users* denominator); no wall-clock time beyond MetricKit's day-coarse
/// `timeRange`.
public struct MetricsReport: Codable, Sendable, Equatable {
    /// Client-generated at map time and persisted with the pending file so
    /// retries reuse it; the server's idempotency key (mirrors
    /// `CrashReport.reportID`).
    public var reportID: UUID
    /// The 30-day rotating install token (see `InstallTokenStore` in the
    /// Debris product) — the distinct-active-devices denominator for
    /// crash-free users. Optional on the wire; absent from older clients.
    public var installToken: UUID?
    /// The sampling fraction this install reports under (0...1]; absent
    /// means 1 (unsampled). Mirrors `CrashReport.sampleRate`.
    public var sampleRate: Double?
    /// MetricKit's reporting window (already day-coarse).
    public var windowStart: Date
    public var windowEnd: Date

    // Environment-derived fields, all optional because `MetricReport.environment`
    // is optional in the SDK. Never carried: `regionFormat`,
    // `hasExceededStateLimit` (StateReporting is out of scope).
    public var appBundleID: String?
    /// From `latestApplicationVersion` — the metric environment has no plain
    /// `applicationVersion`.
    public var appVersion: String?
    /// Carried so the dashboard can flag approximate per-version attribution.
    public var includesMultipleAppVersions: Bool?
    public var buildNumber: String?
    public var osVersion: String?
    public var platform: String?
    public var deviceModel: String?
    public var platformArchitecture: String?
    public var isTestFlightApp: Bool?
    public var lowPowerModeEnabled: Bool?

    public var metrics: MetricsPayload

    public init(
        reportID: UUID = UUID(),
        installToken: UUID? = nil,
        sampleRate: Double? = nil,
        windowStart: Date,
        windowEnd: Date,
        appBundleID: String? = nil,
        appVersion: String? = nil,
        includesMultipleAppVersions: Bool? = nil,
        buildNumber: String? = nil,
        osVersion: String? = nil,
        platform: String? = nil,
        deviceModel: String? = nil,
        platformArchitecture: String? = nil,
        isTestFlightApp: Bool? = nil,
        lowPowerModeEnabled: Bool? = nil,
        metrics: MetricsPayload
    ) {
        self.reportID = reportID
        self.installToken = installToken
        self.sampleRate = sampleRate
        self.windowStart = windowStart
        self.windowEnd = windowEnd
        self.appBundleID = appBundleID
        self.appVersion = appVersion
        self.includesMultipleAppVersions = includesMultipleAppVersions
        self.buildNumber = buildNumber
        self.osVersion = osVersion
        self.platform = platform
        self.deviceModel = deviceModel
        self.platformArchitecture = platformArchitecture
        self.isTestFlightApp = isTestFlightApp
        self.lowPowerModeEnabled = lowPowerModeEnabled
        self.metrics = metrics
    }
}

/// Every family is optional; synthesized Codable omits nil keys, so only
/// present metrics encode.
public struct MetricsPayload: Codable, Sendable, Equatable {
    // Performance/stability tier (collected by default).
    public var hangTime: HistogramPayload?
    public var hitchTime: HitchPayload?
    public var scrollHitchTime: ScrollHitchPayload?
    public var applicationResumeTime: HistogramPayload?
    public var timeToFirstDraw: HistogramPayload?
    public var optimizedTimeToFirstDraw: HistogramPayload?
    public var extendedLaunch: HistogramPayload?
    public var foregroundTermination: ForegroundTerminationCounts?
    public var backgroundTermination: BackgroundTerminationCounts?

    // Opt-in resource tier (CPU/GPU/memory).
    public var cpuTimeSeconds: Double?
    public var cpuInstructionsCount: Int?
    public var peakMemoryBytes: Int64?
    /// Bytes.
    public var suspendedMemoryBytes: AveragePayload?
    public var gpuTimeSeconds: Double?
    /// One entry per Metal layer; `layerName` is developer-set (like
    /// breadcrumbs), the server caps its length.
    public var metalFrameRate: [MetalFrameRatePayload]?

    public var isEmpty: Bool {
        hangTime == nil && hitchTime == nil && scrollHitchTime == nil
            && applicationResumeTime == nil && timeToFirstDraw == nil
            && optimizedTimeToFirstDraw == nil && extendedLaunch == nil
            && foregroundTermination == nil && backgroundTermination == nil
            && cpuTimeSeconds == nil && cpuInstructionsCount == nil
            && peakMemoryBytes == nil && suspendedMemoryBytes == nil
            && gpuTimeSeconds == nil && metalFrameRate == nil
    }

    public init(
        hangTime: HistogramPayload? = nil,
        hitchTime: HitchPayload? = nil,
        scrollHitchTime: ScrollHitchPayload? = nil,
        applicationResumeTime: HistogramPayload? = nil,
        timeToFirstDraw: HistogramPayload? = nil,
        optimizedTimeToFirstDraw: HistogramPayload? = nil,
        extendedLaunch: HistogramPayload? = nil,
        foregroundTermination: ForegroundTerminationCounts? = nil,
        backgroundTermination: BackgroundTerminationCounts? = nil,
        cpuTimeSeconds: Double? = nil,
        cpuInstructionsCount: Int? = nil,
        peakMemoryBytes: Int64? = nil,
        suspendedMemoryBytes: AveragePayload? = nil,
        gpuTimeSeconds: Double? = nil,
        metalFrameRate: [MetalFrameRatePayload]? = nil
    ) {
        self.hangTime = hangTime
        self.hitchTime = hitchTime
        self.scrollHitchTime = scrollHitchTime
        self.applicationResumeTime = applicationResumeTime
        self.timeToFirstDraw = timeToFirstDraw
        self.optimizedTimeToFirstDraw = optimizedTimeToFirstDraw
        self.extendedLaunch = extendedLaunch
        self.foregroundTermination = foregroundTermination
        self.backgroundTermination = backgroundTermination
        self.cpuTimeSeconds = cpuTimeSeconds
        self.cpuInstructionsCount = cpuInstructionsCount
        self.peakMemoryBytes = peakMemoryBytes
        self.suspendedMemoryBytes = suspendedMemoryBytes
        self.gpuTimeSeconds = gpuTimeSeconds
        self.metalFrameRate = metalFrameRate
    }
}

/// Bucketed durations in seconds (`hangTime`, `applicationResumeTime`,
/// `timeToFirstDraw`, `optimizedTimeToFirstDraw`, `extendedLaunch`).
public struct HistogramPayload: Codable, Sendable, Equatable {
    public struct Bucket: Codable, Sendable, Equatable {
        public var lower: Double
        public var upper: Double
        public var count: Int

        public init(lower: Double, upper: Double, count: Int) {
            self.lower = lower
            self.upper = upper
            self.count = count
        }
    }

    public var buckets: [Bucket]

    public init(buckets: [Bucket]) {
        self.buckets = buckets
    }
}

/// `hitchTime` — scalar in the SDK, not a histogram.
public struct HitchPayload: Codable, Sendable, Equatable {
    public var hitchRatio: Double
    public var totalHitchTimeSeconds: Double
    public var totalAnimationTimeSeconds: Double

    public init(hitchRatio: Double, totalHitchTimeSeconds: Double, totalAnimationTimeSeconds: Double) {
        self.hitchRatio = hitchRatio
        self.totalHitchTimeSeconds = totalHitchTimeSeconds
        self.totalAnimationTimeSeconds = totalAnimationTimeSeconds
    }
}

/// `scrollHitchTime` — scalar in the SDK, not a histogram.
public struct ScrollHitchPayload: Codable, Sendable, Equatable {
    public var hitchRatio: Double
    public var totalHitchTimeSeconds: Double
    public var totalScrollTimeSeconds: Double

    public init(hitchRatio: Double, totalHitchTimeSeconds: Double, totalScrollTimeSeconds: Double) {
        self.hitchRatio = hitchRatio
        self.totalHitchTimeSeconds = totalHitchTimeSeconds
        self.totalScrollTimeSeconds = totalScrollTimeSeconds
    }
}

/// Mirrors `ForegroundTerminationMetric`'s fields exactly.
public struct ForegroundTerminationCounts: Codable, Sendable, Equatable {
    public var normalTerminationCount: Int
    public var memoryLimitTerminationCount: Int
    public var badAccessTerminationCount: Int
    public var abnormalTerminationCount: Int
    public var illegalInstructionTerminationCount: Int
    public var watchdogTerminationCount: Int

    public init(
        normalTerminationCount: Int,
        memoryLimitTerminationCount: Int,
        badAccessTerminationCount: Int,
        abnormalTerminationCount: Int,
        illegalInstructionTerminationCount: Int,
        watchdogTerminationCount: Int
    ) {
        self.normalTerminationCount = normalTerminationCount
        self.memoryLimitTerminationCount = memoryLimitTerminationCount
        self.badAccessTerminationCount = badAccessTerminationCount
        self.abnormalTerminationCount = abnormalTerminationCount
        self.illegalInstructionTerminationCount = illegalInstructionTerminationCount
        self.watchdogTerminationCount = watchdogTerminationCount
    }
}

/// Mirrors `BackgroundTerminationMetric`'s fields exactly.
public struct BackgroundTerminationCounts: Codable, Sendable, Equatable {
    public var normalTerminationCount: Int
    public var memoryLimitTerminationCount: Int
    public var highCPUTerminationCount: Int
    public var systemPressureTerminationCount: Int
    public var badAccessTerminationCount: Int
    public var abnormalTerminationCount: Int
    public var illegalInstructionTerminationCount: Int
    public var watchdogTerminationCount: Int
    public var fileLockTerminationCount: Int
    public var taskTimeoutTerminationCount: Int

    public init(
        normalTerminationCount: Int,
        memoryLimitTerminationCount: Int,
        highCPUTerminationCount: Int,
        systemPressureTerminationCount: Int,
        badAccessTerminationCount: Int,
        abnormalTerminationCount: Int,
        illegalInstructionTerminationCount: Int,
        watchdogTerminationCount: Int,
        fileLockTerminationCount: Int,
        taskTimeoutTerminationCount: Int
    ) {
        self.normalTerminationCount = normalTerminationCount
        self.memoryLimitTerminationCount = memoryLimitTerminationCount
        self.highCPUTerminationCount = highCPUTerminationCount
        self.systemPressureTerminationCount = systemPressureTerminationCount
        self.badAccessTerminationCount = badAccessTerminationCount
        self.abnormalTerminationCount = abnormalTerminationCount
        self.illegalInstructionTerminationCount = illegalInstructionTerminationCount
        self.watchdogTerminationCount = watchdogTerminationCount
        self.fileLockTerminationCount = fileLockTerminationCount
        self.taskTimeoutTerminationCount = taskTimeoutTerminationCount
    }
}

/// Mirrors `AverageStatistics`; `count == 0` means unavailable.
public struct AveragePayload: Codable, Sendable, Equatable {
    public var average: Double
    public var count: Int
    public var standardDeviation: Double?

    public init(average: Double, count: Int, standardDeviation: Double? = nil) {
        self.average = average
        self.count = count
        self.standardDeviation = standardDeviation
    }
}

/// One `MetalFrameRateMetric` entry (one per layer).
public struct MetalFrameRatePayload: Codable, Sendable, Equatable {
    public var framesPerSecond: Double
    public var frameCount: Int
    public var activeDrawingSeconds: Double
    public var layerName: String

    public init(framesPerSecond: Double, frameCount: Int, activeDrawingSeconds: Double, layerName: String) {
        self.framesPerSecond = framesPerSecond
        self.frameCount = frameCount
        self.activeDrawingSeconds = activeDrawingSeconds
        self.layerName = layerName
    }
}
