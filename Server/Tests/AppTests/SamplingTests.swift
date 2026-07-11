import DebrisModels
import Fluent
import XCTVapor

@testable import App

/// Install-cohort sampling: rate validation at ingest and 1/rate scaling in
/// the count aggregates.
final class SamplingTests: XCTestCase {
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
        return calendar.date(byAdding: .day, value: -offset, to: calendar.startOfDay(for: Date()))!
    }

    @discardableResult
    func makeReport(
        kind: DiagnosticKind = .crash, signature: String? = "A",
        receivedOn: Date, token: UUID? = nil, rate: Double?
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
        model.installToken = token
        model.sampleRate = rate
        model.signature = signature
        model.windowStart = receivedOn
        model.windowEnd = receivedOn
        model.receivedOn = receivedOn
        model.callStackTree = TestFixtures.emptyTree
        model.diagnosticRaw = Diagnostic(kind: kind, callStackTree: TestFixtures.emptyTree)
        try await model.create(on: app.db)
        return model
    }

    func testCountsScaleByInverseRate() async throws {
        // Two sampled crashes at 10% and one unsampled → 10 + 10 + 1 = 21.
        try await makeReport(receivedOn: daysAgo(1), rate: 0.1)
        try await makeReport(receivedOn: daysAgo(1), rate: 0.1)
        try await makeReport(receivedOn: daysAgo(1), rate: nil)

        let perDay = try await StatsQueries.crashesPerDay(on: app.db)
        XCTAssertEqual(perDay.map(\.count).reduce(0, +), 21)

        let crashCounts = try await StatsQueries.crashOOMCounts(on: app.db)
            .filter { $0.appID == registeredApp.id }
        XCTAssertEqual(crashCounts.map(\.crashes).reduce(0, +), 21)

        let groups = try await StatsQueries.groups(on: app.db)
        XCTAssertEqual(groups.first?.count, 21)
    }

    func testUsersWeightByInverseRate() async throws {
        // One sampled device at 10% → estimated 10 users; two reports from it
        // still weigh once.
        let device = UUID()
        try await makeReport(receivedOn: daysAgo(1), token: device, rate: 0.1)
        try await makeReport(receivedOn: daysAgo(2), token: device, rate: 0.1)
        try await makeReport(receivedOn: daysAgo(1), token: UUID(), rate: nil)

        let users = try await StatsQueries.usersPerGroup(on: app.db, signatures: ["A"])
        XCTAssertEqual(users["A"], 11)
    }

    func testIngestRejectsInvalidRateAndPersistsValid() async throws {
        func submission(rate: Double?) -> CrashReportSubmission {
            CrashReportSubmission(reports: [CrashReport(
                sampleRate: rate,
                appBundleID: "com.example.demo", appVersion: "1.0.0", buildNumber: "1",
                osVersion: "27.0", deviceModel: "iPhone15,3",
                windowStart: daysAgo(1), windowEnd: daysAgo(1),
                diagnostics: [Diagnostic(kind: .hang, callStackTree: TestFixtures.emptyTree)]
            )])
        }
        for bad in [0.0, -0.5, 1.5] {
            let body = try CrashReportCoding.encoder().encode(submission(rate: bad))
            try await app.test(.POST, "/api/v1/reports", beforeRequest: { req in
                req.headers.replaceOrAdd(name: "X-API-Key", value: registeredApp.apiKey)
                req.headers.contentType = .json
                req.body = ByteBuffer(data: body)
            }, afterResponse: { res async in
                XCTAssertEqual(res.status, .unprocessableEntity, "rate \(bad)")
            })
        }
        let body = try CrashReportCoding.encoder().encode(submission(rate: 0.25))
        try await app.test(.POST, "/api/v1/reports", beforeRequest: { req in
            req.headers.replaceOrAdd(name: "X-API-Key", value: registeredApp.apiKey)
            req.headers.contentType = .json
            req.body = ByteBuffer(data: body)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .accepted)
        })
        let stored = try await CrashReportModel.query(on: app.db).first()
        XCTAssertEqual(stored?.sampleRate, 0.25)
    }

    func testPlistCarriesSampleRateOnlyWhenBelowOne() {
        let sampled = DashboardController.configPlist(apiKey: "dbr_x", sampleRate: 0.1)
        XCTAssertTrue(sampled.contains("<key>sample_rate</key>"))
        XCTAssertTrue(sampled.contains("<real>0.1</real>"))
        let unsampled = DashboardController.configPlist(apiKey: "dbr_x", sampleRate: 1)
        XCTAssertFalse(unsampled.contains("sample_rate"))
    }
}
