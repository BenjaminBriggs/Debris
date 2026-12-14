import DebrisModels
import Fluent
import SQLKit
import XCTVapor

@testable import App

/// Three app-owned tables referenced apps with NO ACTION, so an app could
/// not be deleted at all — no supported per-app erasure. Every owned table
/// cascades now, and `delete-app` erases one app atomically.
final class AppDeletionTests: DashboardTestCase {
    var other: AppModel!

    override func setUp() async throws {
        try await super.setUp()
        other = AppModel(name: "Other", bundleID: "com.example.other")
        try await other.create(on: app.db)
    }

    override func tearDown() async throws {
        other = nil
        try await super.tearDown()
    }

    /// Reports, metrics, quota rows, triage state, a symbol map and its
    /// release marker for `owner`.
    func seed(_ owner: AppModel) async throws {
        try await postReports([try crashReport(bundleID: owner.bundleID)], apiKey: owner.apiKey)
        try await postMetrics(
            [TestFixtures.metricsReport(appBundleID: owner.bundleID)], apiKey: owner.apiKey)
        let state = GroupStateModel()
        state.$app.id = owner.id!
        state.signature = "sig-\(owner.bundleID)"
        state.state = "resolved"
        state.updatedOn = TestFixtures.utcDay()
        try await state.create(on: app.db)
        let sql = try XCTUnwrap(app.db as? SQLDatabase)
        try await sql.raw(
            """
            INSERT INTO symbol_maps
                (id, app_id, binary_uuid, binary_name, app_version, build_number, symbols, created_on)
            VALUES (\(bind: UUID()), \(bind: owner.id!), \(bind: UUID().uuidString), 'App',
                    '1.0', '1', '[[0, "main"]]'::jsonb, CURRENT_DATE)
            """
        ).run()
        try await ReleaseMarkers.stampFromSymbols(appID: owner.id!, appVersion: "1.0", on: app.db)
    }

    func ownedRows(_ owner: AppModel) async throws -> Int {
        let inventory = try await AppDeletion.inventory(bundleID: owner.bundleID, on: app.db)
        return inventory?.rows.reduce(0) { $0 + $1.count } ?? 0
    }

    func run(_ arguments: [String]) async throws {
        var input = CommandInput(arguments: ["delete-app"] + arguments)
        let signature = try DeleteAppCommand.Signature(from: &input)
        var context = CommandContext(console: app.console, input: input)
        context.application = app
        try await DeleteAppCommand().run(using: context, signature: signature)
    }

    func testDeleteAppErasesEveryOwnedRowAndNothingElse() async throws {
        try await seed(registeredApp)
        try await seed(other)
        let mineBefore = try await ownedRows(registeredApp)
        let theirsBefore = try await ownedRows(other)
        XCTAssertGreaterThanOrEqual(mineBefore, 6)

        let deleted = try await AppDeletion.delete(
            bundleID: registeredApp.bundleID, actor: "cli", on: app.db)
        XCTAssertTrue(deleted)

        let sql = try XCTUnwrap(app.db as? SQLDatabase)
        struct Count: Decodable { let count: Int }
        for table in AppDeletion.ownedTables {
            let left = try await sql.raw(
                "SELECT count(*)::int AS count FROM \(ident: table) WHERE app_id = \(bind: registeredApp.id!)"
            ).first(decoding: Count.self)
            XCTAssertEqual(left?.count, 0, table)
        }
        let gone = try await AppModel.find(registeredApp.id!, on: app.db)
        XCTAssertNil(gone)
        let theirsAfter = try await ownedRows(other)
        XCTAssertEqual(theirsAfter, theirsBefore)

        let events = try await AdminEvents.recent(on: app.db)
        XCTAssertEqual(events.first?.action, "app.delete")
        XCTAssertEqual(events.first?.target, registeredApp.bundleID)
    }

    func testCommandIsADryRunWithoutYes() async throws {
        try await seed(registeredApp)
        try await run(["--bundle-id", registeredApp.bundleID])
        let still = try await AppModel.find(registeredApp.id!, on: app.db)
        XCTAssertNotNil(still)

        try await run(["--bundle-id", registeredApp.bundleID, "--yes"])
        let gone = try await AppModel.find(registeredApp.id!, on: app.db)
        XCTAssertNil(gone)
        let crashes = try await CrashReportModel.query(on: app.db).count()
        XCTAssertEqual(crashes, 0)
    }

    func testUnknownBundleIDDeletesNothing() async throws {
        let deleted = try await AppDeletion.delete(bundleID: "com.example.none", actor: "cli", on: app.db)
        XCTAssertFalse(deleted)
        let apps = try await AppModel.query(on: app.db).count()
        XCTAssertEqual(apps, 2)
    }
}
