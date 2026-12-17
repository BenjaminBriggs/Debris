import DebrisModels
import Fluent
import XCTVapor

@testable import App

final class MetricsQueriesTests: XCTestCase {
    var app: Application!
    var registeredApp: AppModel!

    override func setUp() async throws {
        app = try await Application.make(.testing)
        try await configure(app)
        try await app.autoRevert()
        try await app.autoMigrate()

        registeredApp = AppModel(name: "Demo", bundleID: "com.example.demo")
        try await registeredApp.create(on: app.db)
    }

    override func tearDown() async throws {
        try await app.asyncShutdown()
        app = nil
    }

    @discardableResult
    func seed(_ report: MetricsReport, daysAgo: Int = 0) async throws -> MetricsReportModel {
        let model = MetricsReportModel(report: report, appID: registeredApp.id!)
        model.receivedOn = TestFixtures.utcDay(daysAgo: daysAgo)
        try await model.create(on: app.db)
        return model
    }

    // MARK: - Merged histograms

    func testMergedHistogramsSumAcrossReportsAndSkipAbsentFamilies() async throws {
        // Two reports with hangTime; neither has extendedLaunch buckets from a
        // third empty-family report.
        var first = TestFixtures.metricsPayload()
        first.extendedLaunch = nil
        var second = TestFixtures.metricsPayload()
        second.extendedLaunch = nil
        second.timeToFirstDraw = nil
        second.hangTime = HistogramPayload(buckets: [
            .init(lower: 0.25, upper: 0.5, count: 8),
            .init(lower: 1.0, upper: 2.0, count: 1),
        ])
        try await seed(TestFixtures.metricsReport(metrics: first))
        try await seed(TestFixtures.metricsReport(metrics: second))

        try await Summaries.rebuildEverything(on: app.db)
        let merged = try await MetricsQueries.mergedHistograms(
            on: app.db, appID: registeredApp.id!
        )
        XCTAssertEqual(merged.hangTime, HistogramPayload(buckets: [
            .init(lower: 0.25, upper: 0.5, count: 20),
            .init(lower: 0.5, upper: 1.0, count: 3),
            .init(lower: 1.0, upper: 2.0, count: 1),
        ]))
        XCTAssertNil(merged.extendedLaunch)
        // A single-report family passes through unchanged.
        XCTAssertEqual(merged.timeToFirstDraw, first.timeToFirstDraw)
    }

    func testMergedHistogramsLeaveOutTestFlightAndWeighSampledReports() async throws {
        try await seed(TestFixtures.metricsReport(isTestFlight: true))
        var sampled = TestFixtures.metricsReport(metrics: MetricsPayload(
            hangTime: HistogramPayload(buckets: [
                .init(lower: 4, upper: 8, count: 1), .init(lower: 0, upper: 1, count: 3),
            ])))
        sampled.sampleRate = 0.1
        try await seed(sampled)
        try await Summaries.rebuildEverything(on: app.db)

        let merged = try await MetricsQueries.mergedHistograms(on: app.db, appID: registeredApp.id!)
        XCTAssertEqual(merged.hangTime, HistogramPayload(buckets: [
            .init(lower: 0, upper: 1, count: 30), .init(lower: 4, upper: 8, count: 10),
        ]))
        XCTAssertNil(merged.timeToFirstDraw)
    }

    func testMergedHistogramsExcludeReportsOutsideWindow() async throws {
        try await seed(TestFixtures.metricsReport(), daysAgo: 60)
        try await Summaries.rebuildEverything(on: app.db)
        let merged = try await MetricsQueries.mergedHistograms(
            on: app.db, appID: registeredApp.id!, days: 30
        )
        XCTAssertNil(merged.hangTime)
    }

    // MARK: - Termination sums and crash-free rate

    func testTerminationSumsAndCrashFreeRate() async throws {
        try await seed(TestFixtures.metricsReport(
            metrics: TestFixtures.metricsPayload(
                fgNormal: 90, fgMemoryLimit: 2, fgAbnormal: 6, fgBadAccess: 3, fgWatchdog: 1)
        ))
        try await seed(TestFixtures.metricsReport(
            metrics: TestFixtures.metricsPayload(
                fgNormal: 6, fgMemoryLimit: 1, fgAbnormal: 2, fgBadAccess: 1, fgIllegalInstruction: 1)
        ))

        try await Summaries.rebuildEverything(on: app.db)
        let sums = try await MetricsQueries.terminationSums(on: app.db, appID: registeredApp.id!)
        XCTAssertEqual(sums.foreground.normalTerminationCount, 96)
        XCTAssertEqual(sums.foreground.memoryLimitTerminationCount, 3)
        XCTAssertEqual(sums.foreground.badAccessTerminationCount, 4)
        XCTAssertEqual(sums.foreground.abnormalTerminationCount, 8)
        XCTAssertEqual(sums.foreground.illegalInstructionTerminationCount, 1)
        XCTAssertEqual(sums.foreground.watchdogTerminationCount, 1)
        XCTAssertEqual(sums.background.normalTerminationCount, 40)
        XCTAssertEqual(sums.background.memoryLimitTerminationCount, 6)
        XCTAssertEqual(sums.background.taskTimeoutTerminationCount, 2)
        // Foreground only. Crashes = badAccess 4 + abnormal 8 + illegal 1 +
        // watchdog 1 = 14; sessions = normal 96 + OOM 3 + crashes 14 = 113.
        XCTAssertEqual(sums.foreground.crashes, 14)
        XCTAssertEqual(sums.foreground.sessions, 113)
        XCTAssertEqual(sums.crashFreeRate!, 99.0 / 113.0, accuracy: 0.0001)
    }

    func testCrashFreeRateCountsEveryForegroundCrashKind() async throws {
        // An app whose crashes are all SIGSEGV must not read 100%: bad
        // access, illegal instruction, and watchdog are crashes exactly like
        // abnormal terminations.
        try await seed(TestFixtures.metricsReport(
            metrics: TestFixtures.metricsPayload(
                fgNormal: 90, fgMemoryLimit: 0, fgAbnormal: 0, fgBadAccess: 10)
        ))
        try await Summaries.rebuildEverything(on: app.db)
        let badAccessOnly = try await MetricsQueries.terminationSums(on: app.db, appID: registeredApp.id!)
        XCTAssertEqual(badAccessOnly.crashFreeRate!, 0.9, accuracy: 0.0001)

        // OOM terminations are sessions but not crashes: they widen the
        // denominator (adding 10 sessions) without touching the numerator.
        try await seed(TestFixtures.metricsReport(
            metrics: TestFixtures.metricsPayload(
                fgNormal: 0, fgMemoryLimit: 10, fgAbnormal: 0)
        ))
        try await Summaries.rebuildEverything(on: app.db)
        let withOOMs = try await MetricsQueries.terminationSums(on: app.db, appID: registeredApp.id!)
        XCTAssertEqual(withOOMs.crashFreeRate!, 100.0 / 110.0, accuracy: 0.0001)
    }

    func testChannelSumsAgreeWithTerminationSums() async throws {
        // The SQL-side sums the overview and digest use must count exactly
        // what the metrics page counts: production only, weighted by
        // 1/sample_rate, rounded once on the total. A 0.3 rate makes
        // per-field rounding (3 + 3 = 6 sessions) differ from rounding the
        // weighted total (6.67 → 7), so both paths must round the same way.
        var sampled = TestFixtures.metricsReport(
            metrics: TestFixtures.metricsPayload(
                fgNormal: 1, fgMemoryLimit: 0, fgAbnormal: 0, fgBadAccess: 1)
        )
        sampled.sampleRate = 0.3
        try await seed(sampled)
        try await seed(TestFixtures.metricsReport(
            isTestFlight: true,
            metrics: TestFixtures.metricsPayload(fgNormal: 50, fgMemoryLimit: 0, fgAbnormal: 50)
        ))

        try await Summaries.rebuildEverything(on: app.db)
        let production = try await MetricsQueries.channelSums(on: app.db)
            .first(where: { $0.appID == registeredApp.id! && $0.isTestFlight == false })
        let sums = try await MetricsQueries.terminationSums(on: app.db, appID: registeredApp.id!)
        XCTAssertEqual(production?.sessions, sums.sessions)
        XCTAssertEqual(production?.crashes, sums.crashes)
        XCTAssertEqual(sums.sessions, 7)
        XCTAssertEqual(sums.crashes, 3)
        XCTAssertEqual(sums.crashFreeRate!, 4.0 / 7.0, accuracy: 0.0001)

        // The TestFlight report is its own channel, never blended in.
        let beta = try await MetricsQueries.terminationSums(
            on: app.db, appID: registeredApp.id!, testFlight: true)
        XCTAssertEqual(beta.sessions, 100)
        XCTAssertEqual(beta.crashes, 50)
    }

    func testCrashFreeRateNilWhenNoDenominator() async throws {
        // No reports at all.
        try await Summaries.rebuildEverything(on: app.db)
        let empty = try await MetricsQueries.terminationSums(on: app.db, appID: registeredApp.id!)
        XCTAssertNil(empty.crashFreeRate)

        // A report whose payload carries no termination families.
        try await seed(TestFixtures.metricsReport(metrics: MetricsPayload(
            hangTime: HistogramPayload(buckets: [.init(lower: 0, upper: 1, count: 1)])
        )))
        try await Summaries.rebuildEverything(on: app.db)
        let sums = try await MetricsQueries.terminationSums(on: app.db, appID: registeredApp.id!)
        XCTAssertNil(sums.crashFreeRate)
        XCTAssertEqual(sums.foreground.normalTerminationCount, 0)
    }

    func testTerminationSumsSurviveInt64WideStoredValues() async throws {
        // Seeded directly, bypassing the ingest range check — simulates rows
        // stored before the check existed. 3e9 breaks a per-row ::int cast and
        // the 5e9 sum breaks an ::int on the result; both must aggregate via
        // bigint instead of 500ing the metrics page.
        try await seed(TestFixtures.metricsReport(
            metrics: TestFixtures.metricsPayload(fgNormal: 3_000_000_000, fgAbnormal: 0)
        ))
        try await seed(TestFixtures.metricsReport(
            metrics: TestFixtures.metricsPayload(fgNormal: 2_000_000_000, fgAbnormal: 0)
        ))

        try await Summaries.rebuildEverything(on: app.db)
        let sums = try await MetricsQueries.terminationSums(on: app.db, appID: registeredApp.id!)
        XCTAssertEqual(sums.foreground.normalTerminationCount, 5_000_000_000)
    }

    /// The heaviest row ingest accepts: every foreground field at the count
    /// cap, sampled at the 0.001 floor. It weighs 6e11 sessions, the figure
    /// `testRateSurvivesWeightedSumsAtTheCountCap` scales up to the overflow.
    func testHeaviestAcceptedRowWeighsAsExpected() async throws {
        let cap = MetricsController.maxCountValue
        var report = TestFixtures.metricsReport(
            metrics: TestFixtures.metricsPayload(
                fgNormal: cap, fgMemoryLimit: cap, fgAbnormal: cap,
                fgBadAccess: cap, fgIllegalInstruction: cap, fgWatchdog: cap)
        )
        report.sampleRate = SampleRateLimits.range.lowerBound
        try await seed(report)

        try await Summaries.rebuildEverything(on: app.db)
        let sums = try await MetricsQueries.terminationSums(on: app.db, appID: registeredApp.id!)
        XCTAssertEqual(sums.sessions, 6 * cap * 1_000)
        XCTAssertEqual(sums.crashes, 4 * cap * 1_000)
        XCTAssertEqual(
            MetricsQueries.crashFreePercent(sessions: sums.sessions, crashes: sums.crashes),
            "33.33%")
    }

    func testVersionFilterScopesSumsAndHistograms() async throws {
        try await seed(TestFixtures.metricsReport(
            appVersion: "1.0.0",
            metrics: TestFixtures.metricsPayload(fgNormal: 10, fgMemoryLimit: 0, fgAbnormal: 10)
        ))
        try await seed(TestFixtures.metricsReport(
            appVersion: "2.0.0",
            metrics: TestFixtures.metricsPayload(fgNormal: 99, fgMemoryLimit: 0, fgAbnormal: 1)
        ))

        try await Summaries.rebuildEverything(on: app.db)
        let v2 = try await MetricsQueries.terminationSums(
            on: app.db, appID: registeredApp.id!, version: "2.0.0"
        )
        XCTAssertEqual(v2.foreground.normalTerminationCount, 99)
        XCTAssertEqual(v2.crashFreeRate!, 0.99, accuracy: 0.0001)

        let v1Histograms = try await MetricsQueries.mergedHistograms(
            on: app.db, appID: registeredApp.id!, version: "1.0.0"
        )
        XCTAssertEqual(v1Histograms.hangTime, TestFixtures.metricsPayload().hangTime)

        let versions = try await MetricsQueries.versions(on: app.db, appID: registeredApp.id!)
        XCTAssertEqual(Set(versions), ["1.0.0", "2.0.0"])
    }
}
