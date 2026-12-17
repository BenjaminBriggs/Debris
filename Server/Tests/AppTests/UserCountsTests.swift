import DebrisModels
import Fluent
import SQLKit
import XCTVapor

@testable import App

/// Distinct-device counting via the 30-day rotating install token.
final class UserCountsTests: XCTestCase {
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
        kind: DiagnosticKind = .crash, signature: String? = "A",
        receivedOn: Date, token: UUID?, testFlight: Bool? = nil
    ) async throws -> CrashReportModel {
        let model = CrashReportModel()
        model.clientReportID = UUID()
        model.diagnosticIndex = 0
        model.$app.id = registeredApp.id!
        model.kind = kind.rawValue
        model.appVersion = "1.0.0"
        model.buildNumber = "1"
        model.osVersion = "iPhone OS 27.0 (27A100)"
        model.deviceModel = "iPhone15,3"
        model.isTestFlightApp = testFlight
        model.installToken = token
        model.signature = signature
        model.windowStart = receivedOn
        model.windowEnd = receivedOn
        model.receivedOn = receivedOn
        model.diagnosticRaw = Diagnostic(kind: kind, callStackTree: TestFixtures.emptyTree)
        try await model.create(on: app.db)
        return model
    }

    func makeMetrics(
        receivedOn: Date, token: UUID?, testFlight: Bool? = false, version: String = "1.2.0"
    ) async throws {
        let model = MetricsReportModel(
            report: TestFixtures.metricsReport(
                installToken: token, appVersion: version, isTestFlight: testFlight ?? false
            ),
            appID: registeredApp.id!
        )
        model.receivedOn = receivedOn
        model.isTestFlightApp = testFlight
        try await model.create(on: app.db)
    }

    func testFleetCrashFreeUsersCountsCrashOnlyDevicesInTheDenominator() async throws {
        // Four devices send metrics, one of which also crashed; three more
        // crashed without ever sending metrics. They used the app, so the
        // denominator is the union (7) and 4 crashed: 3/7 crash-free — not
        // the 0% a metrics-only denominator clamped to.
        let crasherWithMetrics = UUID()
        for token in [crasherWithMetrics, UUID(), UUID(), UUID()] {
            try await makeMetrics(receivedOn: daysAgo(1), token: token, testFlight: false)
        }
        try await makeReport(receivedOn: daysAgo(1), token: crasherWithMetrics, testFlight: false)
        for _ in 0..<3 {
            try await makeReport(receivedOn: daysAgo(1), token: UUID(), testFlight: false)
        }

        // An app with crash reports but no metric-carrying device has no
        // denominator at all: absent (an em dash), never 0%.
        let other = AppModel(name: "Other", bundleID: "com.example.other")
        try await other.create(on: app.db)
        let crashOnly = try await makeReport(receivedOn: daysAgo(1), token: UUID(), testFlight: false)
        crashOnly.$app.id = other.id!
        try await crashOnly.save(on: app.db)

        try await Summaries.rebuildEverything(on: app.db)
        let counts = try await StatsQueries.userCounts(on: app.db)
        let mine = try XCTUnwrap(counts[registeredApp.id!])
        XCTAssertEqual(mine.active, 7)
        XCTAssertEqual(mine.crashed, 4)
        XCTAssertNil(counts[other.id!])
    }

    func testTokenAuditCollectsAndPurgesOnlyTheToken() async throws {
        let target = UUID(), other = UUID()
        try await makeReport(receivedOn: daysAgo(1), token: target)
        try await makeReport(receivedOn: daysAgo(2), token: target)
        try await makeReport(receivedOn: daysAgo(1), token: other)
        try await makeMetrics(receivedOn: daysAgo(1), token: target)
        try await makeMetrics(receivedOn: daysAgo(1), token: nil)

        let rows = try await TokenAudit.collect(token: target, on: app.db)
        XCTAssertEqual(rows.count, 3)
        XCTAssertEqual(rows.count(where: { $0.table == "crash_reports" }), 2)
        XCTAssertEqual(rows.count(where: { $0.table == "metrics_reports" }), 1)

        let purged = try await TokenAudit.purge(token: target, on: app.db)
        XCTAssertEqual(purged.crashes, 2)
        XCTAssertEqual(purged.metrics, 1)
        let remaining = try await TokenAudit.collect(token: target, on: app.db)
        XCTAssertEqual(remaining.count, 0)
        // Rows for other tokens (and token-less rows) are untouched.
        let crashes = try await CrashReportModel.query(on: app.db).count()
        let metrics = try await MetricsReportModel.query(on: app.db).count()
        XCTAssertEqual(crashes, 1)
        XCTAssertEqual(metrics, 1)
    }

    func testTokenLookupsAreIndexed() async throws {
        struct Row: Decodable { let indexname: String }
        let sql = try XCTUnwrap(app.db as? SQLDatabase)
        let names = try await sql.raw(
            "SELECT indexname FROM pg_indexes WHERE indexdef LIKE '%(install_token)%'"
        ).all(decoding: Row.self).map(\.indexname)
        XCTAssertEqual(Set(names), ["idx_cr_install_token", "idx_mr_install_token"])
    }

    func testUsersPerGroupCountsDistinctTokens() async throws {
        let device1 = UUID(), device2 = UUID()
        // Device 1 hits group A twice — one user, not two.
        try await makeReport(signature: "A", receivedOn: daysAgo(1), token: device1)
        try await makeReport(signature: "A", receivedOn: daysAgo(3), token: device1)
        try await makeReport(signature: "A", receivedOn: daysAgo(2), token: device2)
        // Token-less (old client) reports never count.
        try await makeReport(signature: "A", receivedOn: daysAgo(1), token: nil)
        // Outside the window.
        try await makeReport(signature: "A", receivedOn: daysAgo(40), token: UUID())
        // Group B has only token-less reports: absent from the result.
        try await makeReport(signature: "B", receivedOn: daysAgo(1), token: nil)

        try await Summaries.rebuildEverything(on: app.db)
        let users = try await StatsQueries.usersPerGroup(on: app.db, signatures: ["A", "B"])
        XCTAssertEqual(users["A"], .init(estimated: 2, distinct: 2))
        XCTAssertNil(users["B"])
    }

    func testCrashFreeUserCountsAreProductionOnly() async throws {
        let healthy = UUID(), crasher = UUID(), oomOnly = UUID(), betaDevice = UUID()
        // Four active production devices (NULL channel counts as production)…
        try await makeMetrics(receivedOn: daysAgo(1), token: healthy, testFlight: false)
        try await makeMetrics(receivedOn: daysAgo(1), token: crasher, testFlight: nil)
        try await makeMetrics(receivedOn: daysAgo(2), token: UUID(), testFlight: false)
        try await makeMetrics(receivedOn: daysAgo(2), token: oomOnly, testFlight: false)
        // …one of which crashed twice (still one crashed device).
        try await makeReport(receivedOn: daysAgo(1), token: crasher, testFlight: false)
        try await makeReport(receivedOn: daysAgo(2), token: crasher, testFlight: nil)
        // OOMs are counted separately from crashes: a device that was only
        // jetsam-killed is still crash-free.
        try await makeReport(kind: .memoryException, receivedOn: daysAgo(2), token: oomOnly, testFlight: false)
        // TestFlight activity and crashes stay out of both sides.
        try await makeMetrics(receivedOn: daysAgo(1), token: betaDevice, testFlight: true)
        try await makeReport(receivedOn: daysAgo(1), token: betaDevice, testFlight: true)
        // Hangs are not crashes: a hanging device is still crash-free.
        try await makeReport(kind: .hang, receivedOn: daysAgo(1), token: healthy, testFlight: false)

        try await Summaries.rebuildEverything(on: app.db)
        let counts = try await StatsQueries.userCounts(on: app.db)
        let mine = try XCTUnwrap(counts[registeredApp.id!])
        XCTAssertEqual(mine.active, 4)
        XCTAssertEqual(mine.crashed, 1)
    }

    func testVersionAdoptionSharesDistinctDevices() async throws {
        let d1 = UUID(), d2 = UUID()
        // d1 updated, so it counts under the version it runs now and once in
        // the total; the beta device stays out entirely.
        try await makeMetrics(receivedOn: daysAgo(2), token: d1, version: "1.0.0")
        try await makeMetrics(receivedOn: daysAgo(1), token: d1, version: "1.1.0")
        try await makeMetrics(receivedOn: daysAgo(1), token: d2, version: "1.1.0")
        try await makeMetrics(receivedOn: daysAgo(1), token: UUID(), testFlight: true, version: "1.1.0")
        // Token-less and out-of-window rows don't count.
        try await makeMetrics(receivedOn: daysAgo(1), token: nil, version: "1.1.0")
        try await makeMetrics(receivedOn: daysAgo(40), token: UUID(), version: "1.0.0")

        try await Summaries.rebuildEverything(on: app.db)
        let adoption = try await StatsQueries.versionAdoption(on: app.db, appID: registeredApp.id!)
        XCTAssertEqual(adoption.total, 2)
        XCTAssertEqual(adoption.byVersion["1.1.0"], 2)
        XCTAssertNil(adoption.byVersion["1.0.0"])
    }

    func testIngestPersistsInstallTokenFromWire() async throws {
        // The shared fixture carries a token; both endpoints store it.
        let submission = try TestFixtures.submission()
        let expected = try XCTUnwrap(submission.reports[0].installToken)
        let body = try CrashReportCoding.encoder().encode(submission)
        try await app.test(.POST, "/api/v1/reports", beforeRequest: { req in
            req.headers.replaceOrAdd(name: "X-API-Key", value: registeredApp.apiKey)
            req.headers.contentType = .json
            req.body = ByteBuffer(data: body)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .accepted)
        })
        let stored = try await XCTUnwrapAsync(
            await CrashReportModel.query(on: app.db).first()
        )
        XCTAssertEqual(stored.installToken, expected)

        let token = UUID()
        let metricsBody = try CrashReportCoding.encoder().encode(
            TestFixtures.metricsSubmission(reports: [TestFixtures.metricsReport(installToken: token)])
        )
        try await app.test(.POST, "/api/v1/metrics", beforeRequest: { req in
            req.headers.replaceOrAdd(name: "X-API-Key", value: registeredApp.apiKey)
            req.headers.contentType = .json
            req.body = ByteBuffer(data: metricsBody)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .accepted)
        })
        let storedMetrics = try await XCTUnwrapAsync(
            await MetricsReportModel.query(on: app.db).first()
        )
        XCTAssertEqual(storedMetrics.installToken, token)
    }

    /// XCTUnwrap over an async optional expression.
    func XCTUnwrapAsync<T>(
        _ expression: @autoclosure () async throws -> T?,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws -> T {
        let value = try await expression()
        return try XCTUnwrap(value, file: file, line: line)
    }
}
