import Foundation

@testable import DebrisModels

/// The request bodies published in `Spec/fixtures/`, built in code.
///
/// Every file listed here is generated from these values by the SDK's own
/// encoder, so `ContractFixtureTests` can hold the published bytes to what
/// the SDK actually sends. Three invalid fixtures can't be built from the
/// wire types (a truncated body, a missing required field, a frame-depth
/// gap) and are written by hand; `handWritten` names them.
///
/// Regenerate after a deliberate wire change with
/// `DEBRIS_WRITE_FIXTURES=1 swift test --filter ContractFixtureTests`.
enum ContractFixtures {
    enum Body {
        case reports(CrashReportSubmission)
        case metrics(MetricsSubmission)

        /// The bytes the SDK sends: canonical, no whitespace.
        func wireBytes() throws -> Data {
            switch self {
            case .reports(let submission): try CrashReportCoding.encoder().encode(submission)
            case .metrics(let submission): try CrashReportCoding.encoder().encode(submission)
            }
        }

        /// True when `data` decodes to exactly this value.
        func decodes(from data: Data) throws -> Bool {
            switch self {
            case .reports(let submission):
                try CrashReportCoding.decoder().decode(CrashReportSubmission.self, from: data) == submission
            case .metrics(let submission):
                try CrashReportCoding.decoder().decode(MetricsSubmission.self, from: data) == submission
            }
        }
    }

    struct Entry {
        /// Path under `Spec/fixtures/`.
        let file: String
        let body: Body
        /// Valid fixtures decode back to their value. Some invalid ones
        /// don't decode at all (that is why they are invalid).
        let decodes: Bool
    }

    /// The fixtures the SDK can't produce, kept by hand. With the generated
    /// ones, these are every report and metrics fixture in the manifest.
    static let handWritten: Set<String> = [
        "invalid/reports-truncated.json",
        "invalid/reports-missing-app-version.json",
        "invalid/reports-frame-depth-gap.json",
    ]

    static let valid: [Entry] = [
        Entry(file: "reports/crash.json", body: .reports(submission(crashReport)), decodes: true),
        Entry(file: "reports/hang.json", body: .reports(submission(hangReport)), decodes: true),
        Entry(file: "reports/cpu-exception.json", body: .reports(submission(cpuReport)), decodes: true),
        Entry(file: "reports/disk-write-exception.json", body: .reports(submission(diskReport)), decodes: true),
        Entry(file: "reports/app-launch.json", body: .reports(submission(launchReport)), decodes: true),
        Entry(file: "reports/memory-exception.json", body: .reports(submission(memoryReport)), decodes: true),
        Entry(file: "reports/non-fatal.json", body: .reports(submission(nonFatalReport)), decodes: true),
        Entry(file: "reports/batch.json", body: .reports(batch), decodes: true),
        Entry(file: "reports/minimal.json", body: .reports(submission(minimalReport)), decodes: true),
        Entry(file: "metrics/full.json", body: .metrics(MetricsSubmission(reports: [fullMetrics])), decodes: true),
        Entry(file: "metrics/minimal.json", body: .metrics(MetricsSubmission(reports: [minimalMetrics])), decodes: true),
    ]

    /// Invalid bodies the wire types can still express. The manifest gives
    /// each one's status and why.
    static let invalid: [Entry] = [
        Entry(
            file: "invalid/reports-unsupported-schema.json",
            body: .reports(CrashReportSubmission(schemaVersion: 1, reports: [crashReport])), decodes: true),
        Entry(
            file: "invalid/reports-empty-batch.json",
            body: .reports(CrashReportSubmission(reports: [])), decodes: true),
        Entry(
            file: "invalid/reports-too-many-reports.json",
            body: .reports(CrashReportSubmission(reports: (0..<51).map(numberedMinimalReport))), decodes: true),
        Entry(
            file: "invalid/reports-sample-rate-zero.json",
            body: .reports(submission(modified(minimalReport) { $0.sampleRate = 0 })), decodes: true),
        Entry(
            file: "invalid/reports-version-too-long.json",
            body: .reports(submission(modified(minimalReport) {
                $0.appVersion = String(repeating: "9", count: 65)
            })), decodes: true),
        Entry(
            file: "invalid/reports-control-character-in-version.json",
            body: .reports(submission(modified(minimalReport) { $0.appVersion = "1.4.0\n" })), decodes: true),
        Entry(
            file: "invalid/reports-nul-in-string.json",
            body: .reports(submission(modified(nonFatalReport) {
                $0.diagnostics[0].nonFatalMessage = "Basket failed\u{0}to load"
            })), decodes: true),
        Entry(
            file: "invalid/reports-non-fatal-without-message.json",
            body: .reports(submission(modified(nonFatalReport) {
                $0.diagnostics[0].nonFatalMessage = nil
            })), decodes: true),
        Entry(
            file: "invalid/reports-call-stack-too-deep.json",
            body: .reports(submission(modified(minimalReport) {
                let deep = chain((0..<201).map { (appUUID, 1_000 + UInt64($0) * 4) })
                $0.diagnostics[0].callStackTree = CallStackTree(
                    callStackPerThread: true,
                    threads: [CallStackTree.Thread(threadAttributed: true, rootFrames: [deep])],
                    binaryInfo: [appUUID: CallStackTree.BinaryInfo(name: "DemoApp")]
                )
            })), decodes: false),
        Entry(
            file: "invalid/reports-bundle-mismatch.json",
            body: .reports(submission(modified(minimalReport) { $0.appBundleID = "com.example.other" })),
            decodes: true),
        Entry(
            file: "invalid/metrics-unsupported-schema.json",
            body: .metrics(MetricsSubmission(schemaVersion: 1, reports: [minimalMetrics])), decodes: true),
        Entry(
            file: "invalid/metrics-negative-count.json",
            body: .metrics(MetricsSubmission(reports: [modified(minimalMetrics) {
                $0.metrics.foregroundTermination?.badAccessTerminationCount = -1
            }])), decodes: true),
        Entry(
            file: "invalid/metrics-too-many-buckets.json",
            body: .metrics(MetricsSubmission(reports: [modified(minimalMetrics) {
                $0.metrics.hangTime = HistogramPayload(buckets: (0..<101).map {
                    HistogramPayload.Bucket(lower: Double($0) / 10, upper: Double($0 + 1) / 10, count: 1)
                })
            }])), decodes: true),
        Entry(
            file: "invalid/metrics-bundle-mismatch.json",
            body: .metrics(MetricsSubmission(reports: [modified(fullMetrics) {
                $0.appBundleID = "com.example.other"
            }])), decodes: true),
    ]

    // MARK: - Shared values

    /// Every fixture is for this app: register it (any key) to post them.
    static let bundleID = "com.example.demo"
    static let installToken = uuid("5F0C2E1A-7B3D-4C8E-9A61-2D4F6B8E0C13")
    /// Day-coarse, like everything the SDK sends.
    static let windowStart = day("2026-11-30")
    static let windowEnd = day("2026-12-01")

    static let appUUID = "8EA6FE07-CD91-3D42-BB7A-4E3832AA9E5A"
    static let uiKitUUID = "C3A1B0D2-88F1-3C55-9A0E-EE2B7A1C9F44"
    static let libsystemUUID = "1C2D3E4F-5A6B-3C7D-8E9F-0A1B2C3D4E5F"

    static func uuid(_ string: String) -> UUID {
        UUID(uuidString: string)!
    }

    static func day(_ string: String) -> Date {
        try! Date("\(string)T00:00:00Z", strategy: .iso8601)
    }

    static func submission(_ report: CrashReport) -> CrashReportSubmission {
        CrashReportSubmission(reports: [report])
    }

    static func modified<T>(_ value: T, _ change: (inout T) -> Void) -> T {
        var copy = value
        change(&copy)
        return copy
    }

    /// A report from the demo app with every environment field set.
    static func report(_ id: String, sampleRate: Double? = nil, _ diagnostics: [Diagnostic]) -> CrashReport {
        CrashReport(
            reportID: uuid(id),
            installToken: installToken,
            sampleRate: sampleRate,
            appBundleID: bundleID,
            appVersion: "1.4.0",
            buildNumber: "112",
            osVersion: "27.1",
            platform: "iOS",
            deviceModel: "iPhone17,2",
            platformArchitecture: "arm64e",
            isTestFlightApp: false,
            lowPowerModeEnabled: false,
            windowStart: windowStart,
            windowEnd: windowEnd,
            diagnostics: diagnostics
        )
    }

    /// One call stack the way MetricKit nests it: one sub-frame per level,
    /// the first element the root (the crash site).
    static func chain(_ frames: [(String, UInt64)], sampleCount: Int? = nil) -> CallStackTree.Frame {
        var frame: CallStackTree.Frame?
        for (binary, offset) in frames.reversed() {
            frame = CallStackTree.Frame(
                binaryUUID: binary,
                offsetIntoBinaryTextSegment: offset,
                sampleCount: sampleCount,
                subFrames: frame.map { [$0] }
            )
        }
        return frame!
    }

    static func binaries(_ uuids: String...) -> [String: CallStackTree.BinaryInfo] {
        let names = [appUUID: "DemoApp", uiKitUUID: "UIKitCore", libsystemUUID: "libsystem_kernel.dylib"]
        return Dictionary(uniqueKeysWithValues: uuids.map { ($0, CallStackTree.BinaryInfo(name: names[$0]!)) })
    }

    /// The attributed thread only, as hangs and non-fatals carry it.
    static func singleThread(_ frames: [(String, UInt64)]) -> CallStackTree {
        CallStackTree(
            callStackPerThread: true,
            threads: [CallStackTree.Thread(threadAttributed: true, rootFrames: [chain(frames)])],
            binaryInfo: binaries(appUUID, uiKitUUID)
        )
    }

    // MARK: - Diagnostics, one per kind

    static let crash = Diagnostic(
        kind: .crash,
        terminationReason: "Namespace SIGNAL, Code 11 Segmentation fault: 11",
        terminationCategory: "badAccess",
        exceptionType: 1,
        exceptionCode: 1,
        signal: 11,
        virtualMemoryRegionInfo: "0 is not in any region.",
        callStackTree: CallStackTree(
            callStackPerThread: true,
            threads: [
                CallStackTree.Thread(threadAttributed: true, rootFrames: [chain([
                    (libsystemUUID, 4_624), (appUUID, 81_920), (appUUID, 80_112), (uiKitUUID, 1_204_224),
                ])]),
                CallStackTree.Thread(rootFrames: [chain([(libsystemUUID, 3_120), (libsystemUUID, 9_876)])]),
            ],
            binaryInfo: binaries(appUUID, uiKitUUID, libsystemUUID)
        ),
        breadcrumbs: [
            Breadcrumb(sessionOffsetSeconds: 2.5, message: "Opened checkout"),
            Breadcrumb(sessionOffsetSeconds: 41.25, message: "Tapped Pay"),
        ]
    )

    static let objcExceptionCrash = Diagnostic(
        kind: .crash,
        terminationReason: "Namespace SIGNAL, Code 6 Abort trap: 6",
        terminationCategory: "abnormal",
        exceptionType: 10,
        exceptionCode: 0,
        signal: 6,
        objcExceptionName: "NSInvalidArgumentException",
        objcExceptionClassName: "NSException",
        callStackTree: singleThread([(libsystemUUID, 2_048), (uiKitUUID, 3_145_728), (appUUID, 65_536)])
    )

    static let hang = Diagnostic(
        kind: .hang,
        hangDurationSeconds: 3.5,
        callStackTree: singleThread([(uiKitUUID, 2_048_000), (appUUID, 64_512)])
    )

    /// Sampled stacks: per-frame sample counts, not one stack per thread.
    static let cpuException = Diagnostic(
        kind: .cpuException,
        totalCPUTimeSeconds: 92.5,
        totalSampledTimeSeconds: 180,
        callStackTree: CallStackTree(
            callStackPerThread: false,
            threads: [CallStackTree.Thread(rootFrames: [
                chain([(appUUID, 90_112), (appUUID, 88_064)], sampleCount: 120),
                chain([(uiKitUUID, 1_024_000)], sampleCount: 30),
            ])],
            binaryInfo: binaries(appUUID, uiKitUUID)
        )
    )

    static let diskWriteException = Diagnostic(
        kind: .diskWriteException,
        writesCausedBytes: 2_147_483_648,
        callStackTree: CallStackTree(
            callStackPerThread: false,
            threads: [CallStackTree.Thread(rootFrames: [
                chain([(libsystemUUID, 7_168), (appUUID, 102_400)], sampleCount: 40),
            ])],
            binaryInfo: binaries(appUUID, libsystemUUID)
        )
    )

    static let appLaunch = Diagnostic(
        kind: .appLaunch,
        launchDurationSeconds: 4.25,
        callStackTree: CallStackTree(
            callStackPerThread: false,
            threads: [CallStackTree.Thread(rootFrames: [
                chain([(appUUID, 12_288), (appUUID, 8_192)], sampleCount: 15),
            ])],
            binaryInfo: binaries(appUUID)
        )
    )

    static let memoryException = Diagnostic(
        kind: .memoryException,
        callStackTree: singleThread([(appUUID, 131_072), (uiKitUUID, 512_000)]),
        breadcrumbs: [Breadcrumb(sessionOffsetSeconds: 300, message: "Opened gallery")]
    )

    /// Developer-recorded; the context keys show the sorted encoding.
    static let nonFatal = Diagnostic(
        kind: .nonFatal,
        nonFatalMessage: "Basket failed to load",
        nonFatalKey: "checkout.basket-load",
        nonFatalContext: ["source": "cache/v2", "attempt": "2", "screen": "checkout"],
        callStackTree: singleThread([(appUUID, 70_000), (appUUID, 69_632), (uiKitUUID, 2_050_048)]),
        breadcrumbs: [Breadcrumb(sessionOffsetSeconds: 12, message: "Opened checkout")]
    )

    // MARK: - Reports

    static let crashReport = report("0D9B8C34-5E21-4F6A-B7C8-9D0E1F2A3B01", [crash])
    static let hangReport = report("0D9B8C34-5E21-4F6A-B7C8-9D0E1F2A3B02", [hang])
    static let cpuReport = report("0D9B8C34-5E21-4F6A-B7C8-9D0E1F2A3B03", [cpuException])
    static let diskReport = report("0D9B8C34-5E21-4F6A-B7C8-9D0E1F2A3B04", [diskWriteException])
    static let launchReport = report("0D9B8C34-5E21-4F6A-B7C8-9D0E1F2A3B05", [appLaunch])
    static let memoryReport = report("0D9B8C34-5E21-4F6A-B7C8-9D0E1F2A3B06", [memoryException])
    static let nonFatalReport = report("0D9B8C34-5E21-4F6A-B7C8-9D0E1F2A3B07", [nonFatal])

    /// Two reports from one install-token epoch (a batch never mixes
    /// tokens); the first carries two diagnostics from one MetricKit
    /// payload, the second a sampled install's report.
    static let batch = CrashReportSubmission(reports: [
        report("0D9B8C34-5E21-4F6A-B7C8-9D0E1F2A3B08", [objcExceptionCrash, hang]),
        report("0D9B8C34-5E21-4F6A-B7C8-9D0E1F2A3B09", sampleRate: 0.25, [appLaunch]),
    ])

    /// Only the required fields: what an older client may send.
    static let minimalReport = CrashReport(
        reportID: uuid("0D9B8C34-5E21-4F6A-B7C8-9D0E1F2A3B0A"),
        appBundleID: bundleID,
        appVersion: "1.4.0",
        buildNumber: "112",
        osVersion: "27.1",
        deviceModel: "iPhone17,2",
        windowStart: windowStart,
        windowEnd: windowEnd,
        diagnostics: [Diagnostic(
            kind: .crash,
            callStackTree: CallStackTree(callStackPerThread: true, threads: [], binaryInfo: [:])
        )]
    )

    static func numberedMinimalReport(_ index: Int) -> CrashReport {
        modified(minimalReport) {
            $0.reportID = uuid(String(format: "0D9B8C34-5E21-4F6A-B7C8-%012X", 0x100 + index))
        }
    }

    // MARK: - Metrics

    static let fullMetrics = MetricsReport(
        reportID: uuid("7A1E3C55-2B4D-4E6F-8091-A2B3C4D5E601"),
        installToken: installToken,
        sampleRate: 0.5,
        windowStart: windowStart,
        windowEnd: windowEnd,
        appBundleID: bundleID,
        appVersion: "1.4.0",
        includesMultipleAppVersions: false,
        buildNumber: "112",
        osVersion: "27.1",
        platform: "iOS",
        deviceModel: "iPhone17,2",
        platformArchitecture: "arm64e",
        isTestFlightApp: false,
        lowPowerModeEnabled: true,
        metrics: MetricsPayload(
            hangTime: HistogramPayload(buckets: [
                .init(lower: 0.25, upper: 0.5, count: 7),
                .init(lower: 0.5, upper: 1, count: 2),
                .init(lower: 1, upper: 2, count: 1),
            ]),
            hitchTime: HitchPayload(hitchRatio: 0.0125, totalHitchTimeSeconds: 1.5, totalAnimationTimeSeconds: 120),
            scrollHitchTime: ScrollHitchPayload(
                hitchRatio: 0.03125, totalHitchTimeSeconds: 0.75, totalScrollTimeSeconds: 24),
            applicationResumeTime: HistogramPayload(buckets: [.init(lower: 0, upper: 0.25, count: 31)]),
            timeToFirstDraw: HistogramPayload(buckets: [
                .init(lower: 0.5, upper: 1, count: 4),
                .init(lower: 1, upper: 1.5, count: 1),
            ]),
            optimizedTimeToFirstDraw: HistogramPayload(buckets: [.init(lower: 0.25, upper: 0.5, count: 9)]),
            extendedLaunch: HistogramPayload(buckets: [.init(lower: 1, upper: 2, count: 3)]),
            foregroundTermination: ForegroundTerminationCounts(
                normalTerminationCount: 12,
                memoryLimitTerminationCount: 1,
                badAccessTerminationCount: 1,
                abnormalTerminationCount: 0,
                illegalInstructionTerminationCount: 0,
                watchdogTerminationCount: 0
            ),
            backgroundTermination: BackgroundTerminationCounts(
                normalTerminationCount: 20,
                memoryLimitTerminationCount: 3,
                highCPUTerminationCount: 0,
                systemPressureTerminationCount: 5,
                badAccessTerminationCount: 0,
                abnormalTerminationCount: 0,
                illegalInstructionTerminationCount: 0,
                watchdogTerminationCount: 1,
                fileLockTerminationCount: 0,
                taskTimeoutTerminationCount: 2
            ),
            cpuTimeSeconds: 845.5,
            cpuInstructionsCount: 1_234_567_890,
            peakMemoryBytes: 412_090_368,
            suspendedMemoryBytes: AveragePayload(average: 96_468_992, count: 14, standardDeviation: 1_048_576),
            gpuTimeSeconds: 61.25,
            metalFrameRate: [MetalFrameRatePayload(
                framesPerSecond: 59.5, frameCount: 7_140, activeDrawingSeconds: 120, layerName: "MapView")]
        )
    )

    /// No environment (MetricKit's is optional) and one metric family.
    static let minimalMetrics = MetricsReport(
        reportID: uuid("7A1E3C55-2B4D-4E6F-8091-A2B3C4D5E602"),
        windowStart: windowStart,
        windowEnd: windowEnd,
        metrics: MetricsPayload(foregroundTermination: ForegroundTerminationCounts(
            normalTerminationCount: 3,
            memoryLimitTerminationCount: 0,
            badAccessTerminationCount: 0,
            abnormalTerminationCount: 0,
            illegalInstructionTerminationCount: 0,
            watchdogTerminationCount: 0
        ))
    )
}
