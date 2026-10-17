import Fluent
import XCTVapor

@testable import App

final class DemoDataTests: XCTestCase {
    var app: Application!

    override func setUp() async throws {
        app = try await Application.make(.testing)
        try await configure(app)
        try await app.autoRevert()
        try await app.autoMigrate()
    }

    override func tearDown() async throws {
        try await app.asyncShutdown()
        app = nil
    }

    func testSeedPopulatesRealisticData() async throws {
        let seeded: Bool
        do {
            seeded = try await DemoData.seed(on: app.db, force: true)
        } catch {
            XCTFail(String(reflecting: error))
            return
        }
        XCTAssertTrue(seeded)

        // Three demo apps, each with many back-dated crashes and per-device
        // metric reports.
        let appCount = try await AppModel.query(on: app.db).count()
        let crashCount = try await CrashReportModel.query(on: app.db).count()
        let metricsCount = try await MetricsReportModel.query(on: app.db).count()
        let stateCount = try await GroupStateModel.query(on: app.db).count()
        let markerCount = try await ReleaseMarkerModel.query(on: app.db).count()
        XCTAssertEqual(appCount, 3)
        XCTAssertGreaterThan(crashCount, 100)
        XCTAssertGreaterThan(metricsCount, 0)
        XCTAssertGreaterThan(stateCount, 0)
        XCTAssertGreaterThan(markerCount, 0)

        // Reports are spread across the last 30 days (not all stamped today).
        let distinctDays = try await CrashReportModel.query(on: app.db).all(\.$receivedOn)
        XCTAssertGreaterThan(Set(distinctDays).count, 5)

        // Each app is registered no later than its oldest report, as ingest
        // requires — so the demo's trends have a baseline instead of
        // reading "new" for a fortnight.
        let oldest = try XCTUnwrap(distinctDays.min())
        let registrations = try await AppModel.query(on: app.db).all(\.$createdOn)
        XCTAssertTrue(registrations.allSatisfy { $0 <= oldest })
        XCTAssertTrue(registrations.allSatisfy { Trend.hasBaseline(firstSeen: $0) })

        // Signatures cluster crashes into multiple groups.
        let groups = try await StatsQueries.groups(on: app.db, limit: 100, filter: .all)
        XCTAssertGreaterThan(groups.count, 1)

        // Install tokens flow through, so crash-free users is computable.
        let userCounts = try await StatsQueries.userCounts(on: app.db)
        XCTAssertFalse(userCounts.isEmpty)
        XCTAssertTrue(userCounts.values.allSatisfy { $0.active >= $0.crashed })
    }

    func testSeedIsIdempotentWithoutForce() async throws {
        let first = try await DemoData.seed(on: app.db, force: true)
        XCTAssertTrue(first)
        let before = try await AppModel.query(on: app.db).count()
        // A second seed without force is a no-op (apps already exist).
        let second = try await DemoData.seed(on: app.db, force: false)
        let after = try await AppModel.query(on: app.db).count()
        XCTAssertFalse(second)
        XCTAssertEqual(before, after)
    }

    func testOSVersionCountsSplitMajorAndFull() async throws {
        try await DemoData.seed(on: app.db, force: true)

        let major = try await StatsQueries.osVersionCounts(on: app.db, major: true)
        let full = try await StatsQueries.osVersionCounts(on: app.db, major: false, limit: nil)

        XCTAssertFalse(major.isEmpty)
        // Major labels are platform-prefixed integers, e.g. "iOS 27" — no dot.
        XCTAssertTrue(major.allSatisfy { $0.label.contains(" ") && !$0.label.contains(".") })
        XCTAssertTrue(major.contains { $0.label == "iOS 27" })
        // Full labels keep the dotted version, e.g. "iOS 27.0".
        XCTAssertTrue(full.contains { $0.label.contains(".") })
        // Folding to the major component yields no more buckets than the full set.
        XCTAssertLessThanOrEqual(major.count, full.count)
    }

    func testEnabledReadsTruthyEnvValues() {
        XCTAssertTrue(DemoData.isEnabled(["DEMO_SEED": "true"]))
        XCTAssertTrue(DemoData.isEnabled(["DEMO_SEED": "1"]))
        XCTAssertFalse(DemoData.isEnabled(["DEMO_SEED": "false"]))
        XCTAssertFalse(DemoData.isEnabled([:]))
    }
}
