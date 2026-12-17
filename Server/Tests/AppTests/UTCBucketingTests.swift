import DebrisModels
import Fluent
import SQLKit
import XCTVapor

@testable import App

/// Day bucketing must agree with Postgres's own CURRENT_DATE whatever the
/// process time zone. CI runs this suite under non-UTC `TZ`s: a
/// process-local `startOfDay` stamps rows with the wrong DATE there, and
/// nothing here derives "today" from the helper under test.
final class UTCBucketingTests: XCTestCase {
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
        registeredApp = nil
    }

    struct Helpers: DashboardHelpers {}

    func post(_ path: String, body: Data) async throws {
        try await app.test(.POST, path, beforeRequest: { req in
            req.headers.replaceOrAdd(name: "X-API-Key", value: registeredApp.apiKey)
            req.headers.contentType = .json
            req.body = ByteBuffer(data: body)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .accepted)
        })
    }

    func countToday(_ sql: SQLQueryString) async throws -> Int {
        struct Row: Decodable { let count: Int }
        let db = try XCTUnwrap(app.db as? SQLDatabase)
        return try await db.raw(sql).first(decoding: Row.self)?.count ?? -1
    }

    func testIngestStampsPostgresCurrentDate() async throws {
        var submission = try TestFixtures.submission()
        submission.reports[0].reportID = UUID()
        try await post("/api/v1/reports", body: CrashReportCoding.encoder().encode(submission))
        try await post(
            "/api/v1/metrics",
            body: CrashReportCoding.encoder().encode(
                TestFixtures.metricsSubmission(reports: [TestFixtures.metricsReport()]))
        )

        let crashesToday = try await countToday(
            "SELECT count(*)::int AS count FROM crash_reports WHERE received_on = CURRENT_DATE")
        let metricsToday = try await countToday(
            "SELECT count(*)::int AS count FROM metrics_reports WHERE received_on = CURRENT_DATE")
        let quotaToday = try await countToday(
            "SELECT count(DISTINCT day)::int AS count FROM ingest_quota_shards WHERE day = CURRENT_DATE")
        XCTAssertEqual(crashesToday, 1)
        XCTAssertEqual(metricsToday, 1)
        XCTAssertEqual(quotaToday, 1)
    }

    func testStoredDayReadsBackAsUTCMidnightOfToday() async throws {
        var submission = try TestFixtures.submission()
        submission.reports[0].reportID = UUID()
        try await post("/api/v1/reports", body: CrashReportCoding.encoder().encode(submission))

        let stored = try await XCTUnwrapAsync(await CrashReportModel.query(on: app.db).first())
        XCTAssertEqual(stored.receivedOn, TestFixtures.utcDay())
    }

    /// The padded chart's last bucket is today's UTC date and holds today's
    /// rows — on a non-UTC host the local calendar shifted every bar a day.
    func testPaddedDaysEndOnTodayAndHoldTodaysCounts() throws {
        let today = TestFixtures.utcDay()
        let bars = Helpers().paddedDays(
            [StatsQueries.DayCount(day: today, count: 7),
             StatsQueries.DayCount(day: TestFixtures.utcDay(daysAgo: 2), count: 3)],
            days: 5
        )
        XCTAssertEqual(bars.map(\.count), [0, 0, 3, 0, 7])

        XCTAssertEqual(bars.last?.label, UTCDay.shortLabel(today))
        XCTAssertEqual(UTCDay.shortLabel(TestFixtures.utcDay().addingTimeInterval(86_399)), UTCDay.shortLabel(today))
    }

    func testSecondsUntilNextDayCountsToUTCMidnight() {
        let noonUTC = TestFixtures.utcDay().addingTimeInterval(12 * 3_600)
        XCTAssertEqual(IngestQuota.secondsUntilNextDay(now: noonUTC), 12 * 3_600)
    }

    func XCTUnwrapAsync<T>(
        _ expression: @autoclosure () async throws -> T?,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws -> T {
        let value = try await expression()
        return try XCTUnwrap(value, file: file, line: line)
    }
}
