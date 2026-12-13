import Foundation
import Testing

@testable import DebrisModels

enum MetricsFixture {
    static func submission() throws -> MetricsSubmission {
        try CrashReportCoding.decoder()
            .decode(MetricsSubmission.self, from: Fixture.data("metrics-submission"))
    }

    /// A report with every field and family populated (privacy tests rely on
    /// this being maximal: anything excluded here can never be on the wire).
    static func maximalReport(reportID: UUID = UUID()) -> MetricsReport {
        MetricsReport(
            reportID: reportID,
            windowStart: Date(timeIntervalSince1970: 1_752_000_000),
            windowEnd: Date(timeIntervalSince1970: 1_752_086_400),
            appBundleID: "com.example.demo",
            appVersion: "1.2.0",
            includesMultipleAppVersions: true,
            buildNumber: "42",
            osVersion: "27.0",
            platform: "iOS",
            deviceModel: "iPhone15,3",
            platformArchitecture: "arm64",
            isTestFlightApp: true,
            lowPowerModeEnabled: false,
            metrics: MetricsPayload(
                hangTime: HistogramPayload(buckets: [
                    HistogramPayload.Bucket(lower: 0, upper: 1, count: 12),
                    HistogramPayload.Bucket(lower: 1, upper: 2, count: 3),
                ]),
                hitchTime: HitchPayload(
                    hitchRatio: 3.5,
                    totalHitchTimeSeconds: 0.7,
                    totalAnimationTimeSeconds: 200
                ),
                scrollHitchTime: ScrollHitchPayload(
                    hitchRatio: 1.25,
                    totalHitchTimeSeconds: 0.25,
                    totalScrollTimeSeconds: 200
                ),
                applicationResumeTime: HistogramPayload(buckets: [
                    HistogramPayload.Bucket(lower: 0, upper: 0.5, count: 9)
                ]),
                timeToFirstDraw: HistogramPayload(buckets: [
                    HistogramPayload.Bucket(lower: 0.5, upper: 1, count: 4)
                ]),
                optimizedTimeToFirstDraw: HistogramPayload(buckets: [
                    HistogramPayload.Bucket(lower: 0.25, upper: 0.5, count: 6)
                ]),
                extendedLaunch: HistogramPayload(buckets: [
                    HistogramPayload.Bucket(lower: 1, upper: 2, count: 2)
                ]),
                foregroundTermination: ForegroundTerminationCounts(
                    normalTerminationCount: 40,
                    memoryLimitTerminationCount: 1,
                    badAccessTerminationCount: 2,
                    abnormalTerminationCount: 3,
                    illegalInstructionTerminationCount: 0,
                    watchdogTerminationCount: 1
                ),
                backgroundTermination: BackgroundTerminationCounts(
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
                ),
                cpuTimeSeconds: 1234.5,
                cpuInstructionsCount: 987_654_321,
                peakMemoryBytes: 524_288_000,
                suspendedMemoryBytes: AveragePayload(
                    average: 104_857_600, count: 12, standardDeviation: 1_048_576
                ),
                gpuTimeSeconds: 45.25,
                metalFrameRate: [
                    MetalFrameRatePayload(
                        framesPerSecond: 59.5,
                        frameCount: 42_840,
                        activeDrawingSeconds: 720,
                        layerName: "GameLayer"
                    )
                ]
            )
        )
    }
}

@Suite struct MetricsRoundTripTests {
    @Test func submissionRoundTripsLosslessly() throws {
        let submission = MetricsSubmission(reports: [MetricsFixture.maximalReport()])
        #expect(submission.schemaVersion == 2)
        let data = try CrashReportCoding.encoder().encode(submission)
        let decoded = try CrashReportCoding.decoder().decode(MetricsSubmission.self, from: data)
        #expect(decoded == submission)
    }

    /// Pins the wire contract shared with the server: Server/'s tests
    /// decode the same shape.
    @Test func fixtureDecodesAndRoundTrips() throws {
        let submission = try MetricsFixture.submission()
        #expect(submission.schemaVersion == 2)

        let report = try #require(submission.reports.first)
        #expect(report.reportID == UUID(uuidString: "0A1B2C3D-4E5F-6071-8293-A4B5C6D7E8F9"))
        #expect(report.appBundleID == "com.example.demo")
        #expect(report.appVersion == "1.2.0")
        #expect(report.includesMultipleAppVersions == true)
        #expect(report.buildNumber == "42")
        #expect(report.osVersion == "27.0")
        #expect(report.platform == "iOS")
        #expect(report.deviceModel == "iPhone15,3")
        #expect(report.platformArchitecture == "arm64")
        #expect(report.isTestFlightApp == true)
        #expect(report.lowPowerModeEnabled == false)
        #expect(report.windowStart == Date(timeIntervalSince1970: 1_751_932_800))
        #expect(report.windowEnd == Date(timeIntervalSince1970: 1_752_019_200))

        let metrics = report.metrics
        #expect(metrics.hangTime?.buckets.count == 2)
        #expect(metrics.hangTime?.buckets.first
            == HistogramPayload.Bucket(lower: 0, upper: 1, count: 12))
        #expect(metrics.hitchTime?.hitchRatio == 3.5)
        #expect(metrics.scrollHitchTime?.totalScrollTimeSeconds == 200)
        #expect(metrics.applicationResumeTime?.buckets.count == 1)
        #expect(metrics.timeToFirstDraw?.buckets.count == 1)
        #expect(metrics.optimizedTimeToFirstDraw?.buckets.count == 1)
        #expect(metrics.extendedLaunch?.buckets.count == 1)
        #expect(metrics.foregroundTermination?.normalTerminationCount == 40)
        #expect(metrics.foregroundTermination?.memoryLimitTerminationCount == 1)
        #expect(metrics.backgroundTermination?.taskTimeoutTerminationCount == 2)
        #expect(metrics.cpuTimeSeconds == 1234.5)
        #expect(metrics.cpuInstructionsCount == 987_654_321)
        #expect(metrics.peakMemoryBytes == 524_288_000)
        #expect(metrics.suspendedMemoryBytes?.average == 104_857_600)
        #expect(metrics.suspendedMemoryBytes?.count == 12)
        #expect(metrics.gpuTimeSeconds == 45.25)
        #expect(metrics.metalFrameRate?.count == 1)
        #expect(metrics.metalFrameRate?.first?.layerName == "GameLayer")
        #expect(metrics.isEmpty == false)

        let reencoded = try CrashReportCoding.encoder().encode(submission)
        let decoded = try CrashReportCoding.decoder()
            .decode(MetricsSubmission.self, from: reencoded)
        #expect(decoded == submission)
    }

    /// Only present families encode: absent ones must omit their keys, not
    /// write nulls, so the server's jsonb payload stays sparse.
    @Test func absentFamiliesOmitKeys() throws {
        let report = MetricsReport(
            windowStart: Date(timeIntervalSince1970: 1_752_000_000),
            windowEnd: Date(timeIntervalSince1970: 1_752_086_400),
            metrics: MetricsPayload(
                hangTime: HistogramPayload(buckets: [
                    HistogramPayload.Bucket(lower: 0, upper: 1, count: 3)
                ])
            )
        )
        let data = try CrashReportCoding.encoder().encode(report)
        let object = try #require(
            try JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        #expect(Set(object.keys) == ["reportID", "windowStart", "windowEnd", "metrics"])

        let metrics = try #require(object["metrics"] as? [String: Any])
        #expect(Set(metrics.keys) == ["hangTime"])
    }

    @Test func emptyPayloadReportsIsEmpty() {
        #expect(MetricsPayload().isEmpty)
        #expect(MetricsPayload(gpuTimeSeconds: 1).isEmpty == false)
    }
}

@Suite struct MetricsPrivacyExclusionTests {
    /// Recursively collects every JSON object key.
    private func allKeys(in value: Any) -> Set<String> {
        var keys: Set<String> = []
        if let object = value as? [String: Any] {
            for (key, nested) in object {
                keys.insert(key)
                keys.formUnion(allKeys(in: nested))
            }
        } else if let array = value as? [Any] {
            for element in array {
                keys.formUnion(allKeys(in: element))
            }
        }
        return keys
    }

    /// The wire types have no fields for the excluded families — structural,
    /// but this pins the contract: a maximal submission's flattened key set
    /// is exactly the allowlist, so no location/cellular/luminance/file/
    /// WiFi/signpost/StateReporting key can ever exist.
    @Test func maximalSubmissionKeysAreExactlyTheAllowlist() throws {
        let submission = MetricsSubmission(reports: [MetricsFixture.maximalReport()])
        let data = try CrashReportCoding.encoder().encode(submission)
        let keys = allKeys(in: try JSONSerialization.jsonObject(with: data))

        let allowlist: Set<String> = [
            // Submission + report envelope.
            "schemaVersion", "reports",
            "reportID", "windowStart", "windowEnd",
            "appBundleID", "appVersion", "includesMultipleAppVersions",
            "buildNumber", "osVersion", "platform", "deviceModel",
            "platformArchitecture", "isTestFlightApp", "lowPowerModeEnabled",
            "metrics",
            // Families.
            "hangTime", "hitchTime", "scrollHitchTime",
            "applicationResumeTime", "timeToFirstDraw",
            "optimizedTimeToFirstDraw", "extendedLaunch",
            "foregroundTermination", "backgroundTermination",
            "cpuTimeSeconds", "cpuInstructionsCount", "peakMemoryBytes",
            "suspendedMemoryBytes", "gpuTimeSeconds", "metalFrameRate",
            // Histograms.
            "buckets", "lower", "upper", "count",
            // Hitches.
            "hitchRatio", "totalHitchTimeSeconds",
            "totalAnimationTimeSeconds", "totalScrollTimeSeconds",
            // Termination counts.
            "normalTerminationCount", "memoryLimitTerminationCount",
            "badAccessTerminationCount", "abnormalTerminationCount",
            "illegalInstructionTerminationCount", "watchdogTerminationCount",
            "highCPUTerminationCount", "systemPressureTerminationCount",
            "fileLockTerminationCount", "taskTimeoutTerminationCount",
            // Averages.
            "average", "standardDeviation",
            // Metal frame rate.
            "framesPerSecond", "frameCount", "activeDrawingSeconds",
            "layerName",
        ]
        #expect(keys == allowlist)
    }

    @Test func onlyWallClockValuesAreTheDayCoarseWindowDates() throws {
        let submission = MetricsSubmission(reports: [MetricsFixture.maximalReport()])
        let data = try CrashReportCoding.encoder().encode(submission)
        let json = try #require(String(data: data, encoding: .utf8))

        // Exactly two ISO-8601 timestamps per report: windowStart + windowEnd.
        let isoDates = json.matches(of: /\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}/)
        #expect(isoDates.count == 2)
    }
}
