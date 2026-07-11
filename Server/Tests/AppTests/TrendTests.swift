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

    func testSparklineEmptyWhenNoSignal() {
        XCTAssertEqual(SVGChart.sparkline([0, 0, 0]), "")
        XCTAssertEqual(SVGChart.sparkline([5]), "")
        XCTAssertTrue(SVGChart.sparkline([0, 2, 1]).contains("class=\"spark\""))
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
        let calendar = Calendar(identifier: .gregorian)
        let today = calendar.startOfDay(for: Date())
        return calendar.date(byAdding: .day, value: -offset, to: today)!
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
        model.callStackTree = TestFixtures.emptyTree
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
