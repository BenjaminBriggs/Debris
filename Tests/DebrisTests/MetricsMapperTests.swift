import DebrisModels
import Foundation
import Testing

@testable import Debris

#if canImport(MetricKit)
import MetricKit

// Like the diagnostic fixtures, these decode JSON shaped exactly like
// MetricKit's own encoding of `MetricReport` (default format; key names
// verified against the real `init(from:)` on the iOS 27 simulator:
// `MetricResult` cases key on the lowerCamel *type* name, e.g.
// `hangTimeMetric`, and `Measurement` encodes as `{"value":…,"unit":"s"}`).
// The suite is @available-gated: it runs on the 27.0 simulator (and macOS 27
// hosts) and reports skipped on older hosts. Fixtures containing iOS-only
// families (peak/suspended memory, location, cellular, luminance, file sizes)
// only decode on iOS, so those tests are additionally #if os(iOS)-gated.
@available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
@available(visionOS, unavailable)
extension AppleFixture {
    static func metricReport(_ name: String) throws -> MetricKit.MetricReport {
        let url = try #require(
            Bundle.module.url(forResource: "Fixtures/\(name)", withExtension: "json")
        )
        return try JSONDecoder().decode(
            MetricKit.MetricReport.self, from: Data(contentsOf: url)
        )
    }
}

@Suite struct MetricsMapperTests {
    #if os(iOS) && !targetEnvironment(macCatalyst)
    // The full fixture includes the iOS-only peakMemory/suspendedMemory
    // families, so everything reading it is iOS-only.
    @available(iOS 27.0, *)
    @Test func mapsEveryCollectedFamily() throws {
        let metricReport = try AppleFixture.metricReport("full-metric-report")
        let report = try #require(MetricsMapper.report(
            from: metricReport, collects: [.performance, .resource]
        ))

        #expect(report.windowStart == metricReport.timeRange.start)
        #expect(report.windowEnd == metricReport.timeRange.end)
        #expect(report.appBundleID == "com.example.demo")
        #expect(report.appVersion == "1.2.0")
        #expect(report.includesMultipleAppVersions == true)
        #expect(report.buildNumber == "42")
        #expect(report.osVersion == "27.0")
        #expect(report.platform == "iOS")
        #expect(report.deviceModel == "iPhone15,3")
        #expect(report.platformArchitecture == "arm64")
        #expect(report.isTestFlightApp == true)
        #expect(report.lowPowerModeEnabled == true)

        let metrics = report.metrics
        // The fixture's second hang bucket is in milliseconds; the mapper
        // converts to seconds at map time.
        #expect(metrics.hangTime?.buckets == [
            HistogramPayload.Bucket(lower: 0, upper: 1, count: 12),
            HistogramPayload.Bucket(lower: 1, upper: 2, count: 3),
        ])
        #expect(metrics.hitchTime?.hitchRatio == 3.5)
        #expect(metrics.hitchTime?.totalHitchTimeSeconds == 0.7)  // 700 ms
        #expect(metrics.hitchTime?.totalAnimationTimeSeconds == 200)
        // MetricKit 27 has no scroll-hitch family; the wire field stays nil.
        #expect(metrics.scrollHitchTime == nil)
        #expect(metrics.applicationResumeTime?.buckets == [
            HistogramPayload.Bucket(lower: 0, upper: 0.5, count: 9)
        ])
        #expect(metrics.timeToFirstDraw?.buckets == [
            HistogramPayload.Bucket(lower: 0.5, upper: 1, count: 4)
        ])
        #expect(metrics.optimizedTimeToFirstDraw?.buckets == [
            HistogramPayload.Bucket(lower: 0.25, upper: 0.5, count: 6)
        ])
        #expect(metrics.extendedLaunch?.buckets == [
            HistogramPayload.Bucket(lower: 1, upper: 2, count: 2)
        ])
        #expect(metrics.foregroundTermination == ForegroundTerminationCounts(
            normalTerminationCount: 40,
            memoryLimitTerminationCount: 1,
            badAccessTerminationCount: 2,
            abnormalTerminationCount: 3,
            illegalInstructionTerminationCount: 0,
            watchdogTerminationCount: 1
        ))
        #expect(metrics.backgroundTermination == BackgroundTerminationCounts(
            normalTerminationCount: 20,
            memoryLimitTerminationCount: 4,
            highCPUTerminationCount: 1,
            systemPressureTerminationCount: 5,
            badAccessTerminationCount: 0,
            abnormalTerminationCount: 2,
            illegalInstructionTerminationCount: 0,
            watchdogTerminationCount: 0,
            fileLockTerminationCount: 1,
            taskTimeoutTerminationCount: 2
        ))
        #expect(metrics.cpuTimeSeconds == 1234.5)
        #expect(metrics.cpuInstructionsCount == 987_654_321)
        #expect(metrics.peakMemoryBytes == 524_288_000)
        #expect(metrics.suspendedMemoryBytes == AveragePayload(
            average: 104_857_600, count: 12, standardDeviation: 1_048_576
        ))
        #expect(metrics.gpuTimeSeconds == 45.25)
        #expect(metrics.metalFrameRate == [
            MetalFrameRatePayload(
                framesPerSecond: 59.5, frameCount: 42840,
                activeDrawingSeconds: 720, layerName: "GameLayer"
            ),
            MetalFrameRatePayload(
                framesPerSecond: 120, frameCount: 1000,
                activeDrawingSeconds: 10, layerName: "HUDLayer"
            ),
        ])
    }

    @available(iOS 27.0, *)
    @Test func performanceOnlyCollectsDropResourceTier() throws {
        let report = try #require(MetricsMapper.report(
            from: try AppleFixture.metricReport("full-metric-report"),
            collects: .performance
        ))
        #expect(report.metrics.hangTime != nil)
        #expect(report.metrics.foregroundTermination != nil)
        #expect(report.metrics.cpuTimeSeconds == nil)
        #expect(report.metrics.cpuInstructionsCount == nil)
        #expect(report.metrics.peakMemoryBytes == nil)
        #expect(report.metrics.suspendedMemoryBytes == nil)
        #expect(report.metrics.gpuTimeSeconds == nil)
        #expect(report.metrics.metalFrameRate == nil)
    }

    @available(iOS 27.0, *)
    @Test func resourceOnlyCollectsDropPerformanceTier() throws {
        let report = try #require(MetricsMapper.report(
            from: try AppleFixture.metricReport("full-metric-report"),
            collects: .resource
        ))
        #expect(report.metrics.hangTime == nil)
        #expect(report.metrics.foregroundTermination == nil)
        #expect(report.metrics.cpuTimeSeconds == 1234.5)
        #expect(report.metrics.metalFrameRate?.count == 2)
    }

    @available(iOS 27.0, *)
    @Test func emptyCollectsProducesNoReport() throws {
        let report = MetricsMapper.report(
            from: try AppleFixture.metricReport("full-metric-report"),
            collects: []
        )
        #expect(report == nil)
    }

    /// The fixture has location, cellular-condition, pixel-luminance,
    /// file-size, signpost, and WiFi-transfer families in the day entry, a
    /// populated `stateEntries`, and `regionFormat`/`hasExceededStateLimit`
    /// in the environment; none of it may survive the mapper into the wire
    /// encoding.
    @available(iOS 27.0, *)
    @Test func metricsMapperNeverCarriesPrivacyExcludedFields() throws {
        let report = try #require(MetricsMapper.report(
            from: try AppleFixture.metricReport("privacy-excluded-metric-report"),
            collects: [.performance, .resource]
        ))
        let data = try CrashReportCoding.encoder()
            .encode(MetricsSubmission(reports: [report]))
        let json = try #require(String(data: data, encoding: .utf8))

        for excluded in [
            "locationActivity",
            "tenMeters",
            "reducedAccuracy",  // required since the iOS 27.1 SDK
            "cellularCondition",
            "pixelLuminance",
            "totalFileSize",
            "binaryFileSize",
            "signpost",
            "purchase",  // signpost name from the fixture
            "commerce",  // signpost category from the fixture
            "WiFi",
            "stateEntries",
            "checkout",  // reported-state domain/label from the fixture
            "regionFormat",
            "\"GB\"",  // the region value itself
            "hasExceededStateLimit",
            "bundleIdentifier",  // carried as appBundleID only
            "24A5355p",  // OS build number deliberately dropped
        ] {
            #expect(json.contains(excluded) == false, "wire must never carry \(excluded)")
        }

        // The collected families in the same fixture still map.
        #expect(report.metrics.hangTime != nil)
        #expect(report.metrics.foregroundTermination?.normalTerminationCount == 40)
    }
    #endif

    @available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
    @Test func nilEnvironmentStillProducesReport() throws {
        let metricReport = try AppleFixture.metricReport("nil-environment-metric-report")
        let report = try #require(MetricsMapper.report(
            from: metricReport, collects: .performance
        ))

        #expect(report.appBundleID == nil)
        #expect(report.appVersion == nil)
        #expect(report.includesMultipleAppVersions == nil)
        #expect(report.buildNumber == nil)
        #expect(report.osVersion == nil)
        #expect(report.platform == nil)
        #expect(report.deviceModel == nil)
        #expect(report.platformArchitecture == nil)
        #expect(report.isTestFlightApp == nil)
        #expect(report.lowPowerModeEnabled == nil)

        #expect(report.windowStart == metricReport.timeRange.start)
        #expect(report.metrics.hangTime?.buckets.first?.count == 3)
        #expect(report.metrics.foregroundTermination?.normalTerminationCount == 40)
    }

    /// The fixture's hour-granularity breakdown entry (count 111) comes
    /// before the full-day entry (count 999); only the full-day entry may be
    /// mapped.
    @available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
    @Test func onlyFullDayEntryIsMapped() throws {
        let report = try #require(MetricsMapper.report(
            from: try AppleFixture.metricReport("hour-breakdown-metric-report"),
            collects: .performance
        ))
        #expect(report.metrics.hangTime?.buckets == [
            HistogramPayload.Bucket(lower: 0, upper: 1, count: 999)
        ])
    }

    /// A day entry containing only never-collected families maps to an empty
    /// payload, which is never queued.
    @available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
    @Test func excludedOnlyPayloadProducesNoReport() throws {
        let report = MetricsMapper.report(
            from: try AppleFixture.metricReport("empty-payload-metric-report"),
            collects: [.performance, .resource]
        )
        #expect(report == nil)
    }

    @available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
    @Test func emptyIntervalEntriesProduceNoReport() throws {
        let json = #"{"timeRange": {"begin": 773452800, "end": 773539200}, "stateEntries": [], "intervalEntries": []}"#
        let metricReport = try JSONDecoder().decode(
            MetricKit.MetricReport.self, from: Data(json.utf8)
        )
        #expect(MetricsMapper.report(from: metricReport, collects: .performance) == nil)
    }

    /// The server 422s any report over its hard limits, and a 422 is a
    /// permanent rejection that deletes the whole pending batch — so the
    /// mapper must clamp bucket counts, metalFrameRate entry counts, and
    /// layer-name lengths at map time. The fixture has a 101-bucket hang
    /// histogram and 17 metalFrameRate entries, the first with a 150-char
    /// layer name.
    @available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
    @Test func clampsHistogramsAndMetalFrameRateToServerLimits() throws {
        let report = try #require(MetricsMapper.report(
            from: try AppleFixture.metricReport("over-limit-metric-report"),
            collects: [.performance, .resource]
        ))

        let buckets = try #require(report.metrics.hangTime?.buckets)
        #expect(buckets.count == MetricsMapper.maxHistogramBuckets)
        // Ordered buckets: the low end of the distribution survives.
        #expect(buckets.first == HistogramPayload.Bucket(lower: 0, upper: 1, count: 1))
        #expect(buckets.last == HistogramPayload.Bucket(lower: 99, upper: 100, count: 100))

        let entries = try #require(report.metrics.metalFrameRate)
        #expect(entries.count == MetricsMapper.maxMetalFrameRateEntries)
        // First 16 of 17 kept, in delivery order.
        #expect(entries.last?.layerName == "Layer15")
        #expect(entries.first?.layerName == String(repeating: "L", count: 128))
        #expect(entries.allSatisfy { $0.layerName.count <= MetricsMapper.maxLayerNameLength })
    }

    /// `Int64(_: Double)` traps on these — a crash inside the crash reporter.
    @available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
    @Test func doubleToInt64NeverTraps() {
        #expect(MetricsMapper.int64(.nan) == nil)
        #expect(MetricsMapper.int64(.infinity) == nil)
        #expect(MetricsMapper.int64(-.infinity) == nil)
        #expect(MetricsMapper.int64(1e30) == .max)
        #expect(MetricsMapper.int64(-1e30) == .min)
        #expect(MetricsMapper.int64(0x1p63) == .max)
        #expect(MetricsMapper.int64(1_048_576.7) == 1_048_576)
    }

    @available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
    @Test func reportIDsAreUnique() throws {
        let metricReport = try AppleFixture.metricReport("nil-environment-metric-report")
        let a = try #require(MetricsMapper.report(from: metricReport, collects: .performance))
        let b = try #require(MetricsMapper.report(from: metricReport, collects: .performance))
        #expect(a.reportID != b.reportID)
    }
}
#endif
