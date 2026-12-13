import DebrisModels
import Foundation

/// Loads the shared v2 wire fixture. Decoding it with the shared models is the
/// point: it proves both repos speak one wire contract.
enum TestFixtures {
    static func submission() throws -> CrashReportSubmission {
        let url = Bundle.module.url(
            forResource: "Fixtures/simulated-crash-diagnostic", withExtension: "json"
        )!
        return try CrashReportCoding.decoder()
            .decode(CrashReportSubmission.self, from: Data(contentsOf: url))
    }

    /// The fixture crash's typed call-stack tree (attributed DemoApp thread of
    /// four frames plus one background pthread frame).
    static func callStackTree() throws -> CallStackTree {
        try submission().reports[0].diagnostics[0].callStackTree
    }

    static let emptyTree = CallStackTree(callStackPerThread: true, threads: [], binaryInfo: [:])

    /// UTC midnight `daysAgo` days back. Plain epoch arithmetic (UTC has no
    /// DST), deliberately independent of the server's `UTCDay` helper so the
    /// suite can catch that helper drifting — and correct under any `TZ`.
    static func utcDay(daysAgo: Int = 0, now: Date = Date()) -> Date {
        let today = (now.timeIntervalSince1970 / 86_400).rounded(.down) * 86_400
        return Date(timeIntervalSince1970: today - Double(daysAgo) * 86_400)
    }

    // MARK: - Metrics (roadmap #2)

    /// A maximal metrics payload: every collected family present, so ingest
    /// and query tests exercise the full wire surface.
    static func metricsPayload(
        fgNormal: Int = 96, fgMemoryLimit: Int = 2, fgAbnormal: Int = 4,
        fgBadAccess: Int = 0, fgIllegalInstruction: Int = 0, fgWatchdog: Int = 0
    ) -> MetricsPayload {
        MetricsPayload(
            hangTime: HistogramPayload(buckets: [
                .init(lower: 0.25, upper: 0.5, count: 12),
                .init(lower: 0.5, upper: 1.0, count: 3),
            ]),
            hitchTime: HitchPayload(
                hitchRatio: 0.02, totalHitchTimeSeconds: 1.4, totalAnimationTimeSeconds: 70
            ),
            scrollHitchTime: ScrollHitchPayload(
                hitchRatio: 0.01, totalHitchTimeSeconds: 0.3, totalScrollTimeSeconds: 30
            ),
            applicationResumeTime: HistogramPayload(buckets: [
                .init(lower: 0.0, upper: 0.25, count: 40),
                .init(lower: 0.25, upper: 0.5, count: 8),
            ]),
            timeToFirstDraw: HistogramPayload(buckets: [
                .init(lower: 0.5, upper: 1.0, count: 5)
            ]),
            optimizedTimeToFirstDraw: HistogramPayload(buckets: [
                .init(lower: 0.25, upper: 0.5, count: 7)
            ]),
            extendedLaunch: HistogramPayload(buckets: [
                .init(lower: 1.0, upper: 2.0, count: 2)
            ]),
            foregroundTermination: ForegroundTerminationCounts(
                normalTerminationCount: fgNormal,
                memoryLimitTerminationCount: fgMemoryLimit,
                badAccessTerminationCount: fgBadAccess,
                abnormalTerminationCount: fgAbnormal,
                illegalInstructionTerminationCount: fgIllegalInstruction,
                watchdogTerminationCount: fgWatchdog
            ),
            backgroundTermination: BackgroundTerminationCounts(
                normalTerminationCount: 20,
                memoryLimitTerminationCount: 3,
                highCPUTerminationCount: 1,
                systemPressureTerminationCount: 2,
                badAccessTerminationCount: 0,
                abnormalTerminationCount: 1,
                illegalInstructionTerminationCount: 0,
                watchdogTerminationCount: 0,
                fileLockTerminationCount: 0,
                taskTimeoutTerminationCount: 1
            ),
            cpuTimeSeconds: 120.5,
            cpuInstructionsCount: 9_000_000,
            peakMemoryBytes: 512_000_000,
            suspendedMemoryBytes: AveragePayload(average: 96_000_000, count: 4, standardDeviation: 1_000),
            gpuTimeSeconds: 14.25,
            metalFrameRate: [
                MetalFrameRatePayload(
                    framesPerSecond: 59.4, frameCount: 3_500, activeDrawingSeconds: 60, layerName: "game"
                )
            ]
        )
    }

    /// One wire metrics report matching the registered test app's bundle ID.
    static func metricsReport(
        reportID: UUID = UUID(),
        installToken: UUID? = nil,
        appBundleID: String? = "com.example.demo",
        appVersion: String? = "1.2.0",
        isTestFlight: Bool = false,
        metrics: MetricsPayload? = nil
    ) -> MetricsReport {
        MetricsReport(
            reportID: reportID,
            installToken: installToken,
            windowStart: Date(timeIntervalSince1970: 1_752_000_000),
            windowEnd: Date(timeIntervalSince1970: 1_752_086_400),
            appBundleID: appBundleID,
            appVersion: appVersion,
            includesMultipleAppVersions: false,
            buildNumber: appVersion == nil ? nil : "42",
            osVersion: appVersion == nil ? nil : "27.0",
            platform: appVersion == nil ? nil : "iOS",
            deviceModel: appVersion == nil ? nil : "iPhone17,2",
            platformArchitecture: appVersion == nil ? nil : "arm64",
            isTestFlightApp: appVersion == nil ? nil : isTestFlight,
            lowPowerModeEnabled: appVersion == nil ? nil : false,
            metrics: metrics ?? metricsPayload()
        )
    }

    static func metricsSubmission(reports: [MetricsReport]) -> MetricsSubmission {
        MetricsSubmission(reports: reports)
    }
}
