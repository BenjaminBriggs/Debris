import DebrisModels
import Fluent
import FluentPostgresDriver
import SQLKit
import XCTVapor

@testable import App

/// The tables retention didn't cover, and the lock that keeps replicas from
/// running overlapping passes.
final class RetentionPurgeTests: XCTestCase {
    var harness: DashboardHarness!
    var sql: (any SQLDatabase)!
    var registered: AppModel!

    let days = 180
    var old: Date { Calendar(identifier: .gregorian).date(byAdding: .day, value: -(days + 10), to: Date())! }
    var recent: Date { Calendar(identifier: .gregorian).date(byAdding: .day, value: -1, to: Date())! }

    override func setUp() async throws {
        harness = try await DashboardHarness.make()
        sql = try XCTUnwrap(harness.app.db as? SQLDatabase)
        registered = AppModel(name: "Demo", bundleID: "com.example.demo")
        try await registered.create(on: harness.app.db)
    }

    override func tearDown() async throws {
        try await harness.shutdown()
        harness = nil
    }

    func testAdminEventsAgeOut() async throws {
        for (actor, day) in [("old@example.com", old), ("new@example.com", recent)] {
            try await sql.raw(
                """
                INSERT INTO admin_events (id, actor, action, target, day)
                VALUES (\(bind: UUID()), \(bind: actor), 'access.add', \(bind: actor), \(bind: day))
                """
            ).run()
        }
        let purged = try await Retention.purgeAdminEvents(olderThanDays: days, on: harness.app.db)
        XCTAssertEqual(purged, 1)
        let actors = try await AdminEvents.recent(on: harness.app.db).map(\.actor)
        XCTAssertEqual(actors, ["new@example.com"])
    }

    func testStaleSchemaRejectionsAgeOut() async throws {
        for (version, lastSeen) in [(1, old), (3, recent)] {
            try await sql.raw(
                """
                INSERT INTO schema_rejections (id, app_id, schema_version, count, first_seen, last_seen)
                VALUES (\(bind: UUID()), \(bind: registered.id!), \(bind: version), 4,
                        \(bind: old), \(bind: lastSeen))
                """
            ).run()
        }
        let purged = try await Retention.purgeSchemaRejections(olderThanDays: days, on: harness.app.db)
        XCTAssertEqual(purged, 1)
        let versions = try await SchemaRejections.perApp(on: harness.app.db).map(\.schemaVersion)
        XCTAssertEqual(versions, [3])
    }

    func testSymbolMapsGoWhenTheirVersionStopsReporting() async throws {
        // 1.0: uploaded long ago, nothing reports it any more → purged.
        // 1.1: uploaded long ago, still crashing → kept.
        // 1.2: uploaded long ago, still sending metrics → kept.
        // 1.3: uploaded yesterday, no reports yet → kept.
        for (version, created) in [("1.0", old), ("1.1", old), ("1.2", old), ("1.3", recent)] {
            try await sql.raw(
                """
                INSERT INTO symbol_maps
                    (id, app_id, binary_uuid, binary_name, app_version, build_number, symbols, created_on)
                VALUES (\(bind: UUID()), \(bind: registered.id!), \(bind: UUID().uuidString), 'Demo',
                        \(bind: version), '1', '[]'::jsonb, \(bind: created))
                """
            ).run()
        }
        var crash = try TestFixtures.submission()
        crash.reports[0].appVersion = "1.1"
        try await post("/api/v1/reports", try CrashReportCoding.encoder().encode(crash))
        let metrics = TestFixtures.metricsSubmission(reports: [TestFixtures.metricsReport(appVersion: "1.2")])
        try await post("/api/v1/metrics", try CrashReportCoding.encoder().encode(metrics))

        let purged = try await Retention.purgeSymbolMaps(olderThanDays: days, on: harness.app.db)
        XCTAssertEqual(purged, 1)
        struct Version: Decodable { let app_version: String }
        let remaining = try await sql.raw("SELECT app_version FROM symbol_maps ORDER BY app_version")
            .all(decoding: Version.self).map(\.app_version)
        XCTAssertEqual(remaining, ["1.1", "1.2", "1.3"])
    }

    /// Every replica runs its own scheduler; the pass lock makes all but one
    /// skip their turn instead of purging the same rows concurrently.
    func testPassIsSkippedWhileAnotherInstanceHoldsTheLock() async throws {
        let logger = harness.app.logger
        let db = harness.app.db
        let days = days
        // Another instance's lock, held on a connection of its own.
        let holder = try await PostgresConnection.connect(
            on: harness.app.eventLoopGroup.any(),
            configuration: try XCTUnwrap(harness.app.postgresConfiguration).coreConfiguration,
            id: 99, logger: logger
        )
        try await holder.query("SELECT pg_advisory_lock(\(Retention.passLockKey))", logger: logger)
        await Retention.runScheduledPass(days: days, months: 6, on: db, logger: logger)
        let skipped = try await RetentionState.load(on: db)
        XCTAssertNil(skipped, "a pass ran despite the lock being held elsewhere")
        try await holder.close()

        await Retention.runScheduledPass(days: days, months: 6, on: db, logger: logger)
        let ran = try await RetentionState.load(on: db)
        XCTAssertEqual(ran?.ok, true)
    }

    private func post(_ path: String, _ body: Data) async throws {
        try await harness.app.test(.POST, path, beforeRequest: { req in
            req.headers.replaceOrAdd(name: "X-API-Key", value: self.registered.apiKey)
            req.headers.contentType = .json
            req.body = ByteBuffer(data: body)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .accepted, "\(path): \(res.body.string)")
        })
    }
}
