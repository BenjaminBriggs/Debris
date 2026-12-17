import DebrisModels
import Fluent
import XCTVapor

@testable import App

/// Trend-direction rules (pure, no DB).
final class TrendDirectionTests: XCTestCase {
    func testDirectionCases() {
        // Quiet prior week, active recent week: climbing.
        XCTAssertEqual(Trend.direction(of: Array(repeating: 0, count: 23) + Array(repeating: 3, count: 7)), .climbing)
        // Active prior week, quiet recent week: falling.
        XCTAssertEqual(Trend.direction(of: Array(repeating: 0, count: 16) + Array(repeating: 3, count: 7) + Array(repeating: 0, count: 7)), .falling)
        // Flat weeks: steady.
        XCTAssertEqual(Trend.direction(of: Array(repeating: 2, count: 30)), .steady)
        // All zeros: steady, never a direction fabricated from no data.
        XCTAssertEqual(Trend.direction(of: Array(repeating: 0, count: 30)), .steady)
        // Just under the climb threshold stays steady: 8 vs 7 is noise.
        XCTAssertEqual(Trend.direction(of: Array(repeating: 0, count: 16) + [7] + Array(repeating: 0, count: 6) + [8] + Array(repeating: 0, count: 6)), .steady)
        // 25% growth climbs: 10 vs 8.
        XCTAssertEqual(Trend.direction(of: Array(repeating: 0, count: 16) + [8] + Array(repeating: 0, count: 6) + [10] + Array(repeating: 0, count: 6)), .climbing)
    }

    /// The last element is today's partial bucket and stays out of both
    /// windows. Counting it put a quiet morning in "this week": here the old
    /// windows (today−6…today vs today−13…today−7) read 6 vs 18, falling.
    func testTodaysPartialBucketIsLeftOut() {
        let series = Array(repeating: 0, count: 15)
            + Array(repeating: 2, count: 7)  // today−14…today−8: 14
            + [6] + Array(repeating: 1, count: 6)  // today−7…today−1: 12
            + [0]  // today, still filling
        XCTAssertEqual(series.count, 30)
        XCTAssertEqual(Trend.direction(of: series), .steady)
    }

    /// No baseline is "new", never "climbing": a fleet or app registered
    /// last week, or a group first seen in it, isn't getting worse.
    func testNoBaselineIsNewNotClimbing() {
        let active = Array(repeating: 0, count: 23) + Array(repeating: 3, count: 7)
        XCTAssertEqual(Trend.direction(of: active, hasBaseline: false), .new)
        // Today's reports alone still make it new.
        XCTAssertEqual(Trend.direction(of: Array(repeating: 0, count: 29) + [3], hasBaseline: false), .new)
        XCTAssertEqual(Trend.direction(of: Array(repeating: 0, count: 30), hasBaseline: false), .steady)
        // With a baseline, a quiet week then an active one is a real climb.
        XCTAssertEqual(Trend.compare(recent: 4, prior: 0), .climbing)
        XCTAssertEqual(Trend.compare(recent: 4, prior: 0, hasBaseline: false), .new)
    }

    /// A baseline needs history back to the first day of the prior window
    /// of complete days: today − 14.
    func testBaselineNeedsTwoCompleteWeeks() {
        let today = TestFixtures.utcDay(daysAgo: 0)
        XCTAssertTrue(Trend.hasBaseline(firstSeen: TestFixtures.utcDay(daysAgo: 14), today: today))
        XCTAssertTrue(Trend.hasBaseline(firstSeen: TestFixtures.utcDay(daysAgo: 40), today: today))
        XCTAssertFalse(Trend.hasBaseline(firstSeen: TestFixtures.utcDay(daysAgo: 13), today: today))
        XCTAssertFalse(Trend.hasBaseline(firstSeen: nil, today: today))
    }

    /// The headline uses the same 7-day rule as the cards and rows, and says
    /// so; without a baseline it says there's nothing to compare yet.
    func testHeadlineMatchesTheRowRule() {
        let doubled = Array(repeating: 0, count: 15)
            + Array(repeating: 1, count: 7) + Array(repeating: 2, count: 7) + [5]
        let headline = OverviewController().trendHeadline(padded30: doubled, hasBaseline: true)
        XCTAssertEqual(headline.word, Trend.direction(of: doubled).rawValue)
        XCTAssertEqual(headline.word, "climbing")
        XCTAssertEqual(headline.caption, "Up 100% week on week")

        let fresh = OverviewController().trendHeadline(padded30: doubled, hasBaseline: false)
        XCTAssertEqual(fresh.word, "new")
        XCTAssertEqual(fresh.caption, "Under two weeks of history to compare")
    }

    func testSparklineEmptyWhenNoSignal() {
        XCTAssertEqual(SVGChart.sparkline([0, 0, 0]), "")
        XCTAssertEqual(SVGChart.sparkline([5]), "")
        XCTAssertTrue(SVGChart.sparkline([0, 2, 1]).contains("class=\"spark\""))
    }

    /// No arrowhead: its orientation followed the last segment, so it
    /// pointed up beside "falling" whenever the final day ticked up.
    func testSparklineDrawsNoArrowhead() {
        let svg = SVGChart.sparkline([4, 4, 3, 1, 2, 5], tone: "falling")
        XCTAssertTrue(svg.contains("class=\"spark falling\""))
        XCTAssertFalse(svg.contains("marker"))
    }

    /// A line in solid pixels: a jump from the bottom row to the top is split
    /// between the two days, so it never breaks; the SVG is drawn at its own
    /// size, plus room for today's head, slipped half a pixel.
    func testSparklineIsDrawnInPixels() {
        let svg = SVGChart.sparkline([0, 7, 7])
        XCTAssertTrue(svg.contains(#"viewBox="0 0 10 24" width="10" height="24""#))
        // Day one fills rows 0–3, day two rows 4–7, today only its own.
        XCTAssertTrue(svg.contains(#"<path class="spark" d="M0 12h3v12h-3zM3 0h3v12h-3z"/>"#))
        XCTAssertTrue(svg.contains(#"<path class="spark-head" d="M7 0h3v3h-3z"/>"#))
        XCTAssertFalse(svg.contains("spark-today"))

        // Today's half of a fall is faint; its own row is the head.
        let falling = SVGChart.sparkline([7, 7, 0])
        XCTAssertTrue(falling.contains(#"<path class="spark-today" d="M6 12h3v9h-3z"/>"#))
        XCTAssertTrue(falling.contains(#"<path class="spark-head" d="M7 21h3v3h-3z"/>"#))

        // Two days are both history: no today, no head, no room for one.
        let history = SVGChart.sparkline([1, 2], pixel: 4)
        XCTAssertTrue(history.contains(#"width="8" height="32""#))
        XCTAssertFalse(history.contains("spark-head"))
    }
}

/// The grouped daily-series queries and the channel-split counts (DB).
final class TrendStatsTests: XCTestCase {
    var app: Application!
    var registeredApp: AppModel!

    override func setUp() async throws {
        setenv("OIDC_ISSUER", "https://idp.test", 1)
        setenv("OIDC_CLIENT_ID", "debris-dashboard", 1)
        setenv("OIDC_CLIENT_SECRET", "test-secret", 1)
        setenv("DASHBOARD_ALLOWED_EMAILS", "admin@debris.dev", 1)
        setenv("PUBLIC_BASE_URL", "http://localhost:8080", 1)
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

    func daysAgo(_ offset: Int) -> Date {
        TestFixtures.utcDay(daysAgo: offset)
    }

    @discardableResult
    func makeReport(
        app owner: AppModel, kind: DiagnosticKind = .crash, signature: String? = "A",
        receivedOn: Date, testFlight: Bool? = nil
    ) async throws -> CrashReportModel {
        let model = CrashReportModel()
        model.clientReportID = UUID()
        model.diagnosticIndex = 0
        model.$app.id = owner.id!
        model.kind = kind.rawValue
        model.appVersion = "1.0.0"
        model.buildNumber = "1"
        model.osVersion = "iPhone OS 27.0 (27A100)"
        model.deviceModel = "iPhone15,3"
        model.isTestFlightApp = testFlight
        model.signature = signature
        model.windowStart = receivedOn
        model.windowEnd = receivedOn
        model.receivedOn = receivedOn
        model.diagnosticRaw = Diagnostic(kind: kind, callStackTree: TestFixtures.emptyTree)
        try await model.create(on: app.db)
        return model
    }

    func testPerGroupDailyCountsGroupsAndScopes() async throws {
        let other = AppModel(name: "Other", bundleID: "com.example.other")
        try await other.create(on: app.db)

        try await makeReport(app: registeredApp, signature: "A", receivedOn: daysAgo(1))
        try await makeReport(app: registeredApp, signature: "A", receivedOn: daysAgo(1))
        try await makeReport(app: registeredApp, signature: "A", receivedOn: daysAgo(5))
        try await makeReport(app: registeredApp, signature: "B", receivedOn: daysAgo(2))
        try await makeReport(app: other, signature: "A", receivedOn: daysAgo(1))
        // Outside the 30-day window: never returned.
        try await makeReport(app: registeredApp, signature: "A", receivedOn: daysAgo(40))

        try await Summaries.rebuildEverything(on: app.db)
        let rows = try await StatsQueries.perGroupDailyCounts(
            on: app.db, signatures: ["A", "B"]
        )
        let aCounts = rows.filter { $0.signature == "A" }.map(\.count)
        XCTAssertEqual(aCounts.reduce(0, +), 4, "both apps, window only")
        XCTAssertEqual(rows.filter { $0.signature == "B" }.map(\.count), [1])

        // App-scoped: the other app's report drops out.
        let scoped = try await StatsQueries.perGroupDailyCounts(
            on: app.db, signatures: ["A"], appID: registeredApp.id!
        )
        XCTAssertEqual(scoped.map(\.count).reduce(0, +), 3)

        // Unlisted signatures are not fetched.
        let none = try await StatsQueries.perGroupDailyCounts(on: app.db, signatures: [])
        XCTAssertTrue(none.isEmpty)
    }

    func testPerAppDailyCountsGroupsPerApp() async throws {
        let other = AppModel(name: "Other", bundleID: "com.example.other")
        try await other.create(on: app.db)
        try await makeReport(app: registeredApp, receivedOn: daysAgo(1))
        try await makeReport(app: registeredApp, receivedOn: daysAgo(1))
        try await makeReport(app: other, receivedOn: daysAgo(3))

        try await Summaries.rebuildEverything(on: app.db)
        let rows = try await StatsQueries.perAppDailyCounts(on: app.db)
        let mine = rows.filter { $0.appID == registeredApp.id }
        XCTAssertEqual(mine.count, 1)
        XCTAssertEqual(mine.first?.count, 2)
        XCTAssertEqual(rows.filter { $0.appID == other.id }.first?.count, 1)
    }

    func testCrashOOMCountsSplitByChannel() async throws {
        try await makeReport(app: registeredApp, kind: .crash, receivedOn: daysAgo(1), testFlight: false)
        // NULL channel counts as production, matching the rate split.
        try await makeReport(app: registeredApp, kind: .crash, receivedOn: daysAgo(1), testFlight: nil)
        try await makeReport(app: registeredApp, kind: .crash, receivedOn: daysAgo(1), testFlight: true)
        try await makeReport(app: registeredApp, kind: .memoryException, receivedOn: daysAgo(2), testFlight: true)

        try await Summaries.rebuildEverything(on: app.db)
        let rows = try await StatsQueries.crashOOMCounts(on: app.db)
            .filter { $0.appID == registeredApp.id }
        let production = rows.first { $0.isTestFlight == false }
        let beta = rows.first { $0.isTestFlight == true }
        XCTAssertEqual(production?.crashes, 2)
        XCTAssertEqual(production?.ooms, 0)
        XCTAssertEqual(beta?.crashes, 1)
        XCTAssertEqual(beta?.ooms, 1)
    }
}
