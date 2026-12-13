import Fluent
import SQLKit
import XCTVapor

@testable import App

/// Fluent runs `prepare` outside any transaction, so a multi-statement
/// migration that failed half-way left its DDL behind with no migration-log
/// row, and every later boot died on "relation already exists". Each
/// migration wraps its body in one transaction (Postgres DDL is
/// transactional), so a failure rolls back to a clean, re-runnable state.
final class MigrationTests: XCTestCase {
    var app: Application!

    override func setUp() async throws {
        app = try await Application.make(.testing)
        try await configure(app)
        try await app.autoRevert()
    }

    override func tearDown() async throws {
        try await app.asyncShutdown()
        app = nil
        unsetenv("DASHBOARD_ALLOWED_EMAILS")
    }

    /// Creates a table, then fails — the shape of every multi-step migration.
    struct FailsHalfway: AsyncMigration {
        struct Boom: Error {}

        func prepare(on database: Database) async throws {
            try await database.transaction { database in
                try await database.schema("migration_probe").id().create()
                throw Boom()
            }
        }

        func revert(on database: Database) async throws {
            try await database.transaction { database in
                try await database.schema("migration_probe").delete()
            }
        }
    }

    func testFailedMigrationLeavesNoPartialSchema() async throws {
        try await app.autoMigrate()
        app.migrations.add(FailsHalfway())
        do {
            try await app.autoMigrate()
            XCTFail("the probe migration must fail")
        } catch {}

        struct Row: Decodable { let present: Bool }
        let sql = try XCTUnwrap(app.db as? SQLDatabase)
        let row = try await sql.raw(
            "SELECT to_regclass('migration_probe') IS NOT NULL AS present"
        ).first(decoding: Row.self)
        XCTAssertEqual(row?.present, false)
    }

    func testDuplicateCaseAllowlistEntriesSeedOnce() async throws {
        setenv(
            "DASHBOARD_ALLOWED_EMAILS",
            "Admin@Debris.dev, admin@debris.dev,@Allowed.com,@allowed.com,not-an-entry", 1)
        try await app.autoMigrate()

        let entries = try await DashboardAccessModel.query(on: app.db).all().map(\.entry).sorted()
        XCTAssertEqual(entries, ["@allowed.com", "admin@debris.dev"])
    }

    func testSeedEntriesNormalizeAndDedupeInOrder() {
        XCTAssertEqual(
            CreateDashboardAccess.seedEntries(" B@x.com,a@x.com,b@x.com ,A@X.COM,,bogus"),
            ["b@x.com", "a@x.com"]
        )
    }
}
