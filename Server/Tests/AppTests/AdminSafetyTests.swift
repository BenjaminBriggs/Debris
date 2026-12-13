import Fluent
import XCTVapor

@testable import App

/// The two ways the dashboard could end up owned by the wrong person: an
/// unattended first-login bootstrap in production, and a race that empties
/// the admin list (which re-opens that bootstrap).
final class AdminSafetyTests: XCTestCase {
    func testBootstrapPolicy() {
        XCTAssertTrue(AccessList.bootstrapPermitted(in: .development, flag: nil))
        XCTAssertTrue(AccessList.bootstrapPermitted(in: .testing, flag: nil))
        XCTAssertFalse(AccessList.bootstrapPermitted(in: .production, flag: nil))
        XCTAssertFalse(AccessList.bootstrapPermitted(in: .production, flag: "false"))
        XCTAssertTrue(AccessList.bootstrapPermitted(in: .production, flag: "true"))
    }

    func testProductionRefusesFirstLoginBootstrapWithoutTheFlag() async throws {
        unsetenv("DASHBOARD_BOOTSTRAP")
        let harness = try await DashboardHarness.make(DashboardHarness.production)
        do {
            try await DashboardAccessModel.query(on: harness.app.db).delete()
            let (cookie, state, nonce) = try await harness.startLogin()
            let result = try await harness.callback(
                cookie: cookie, state: state,
                idToken: harness.idToken(nonce: nonce, email: "stranger@example.com")
            )
            XCTAssertEqual(result.status, .forbidden)
            XCTAssertTrue(result.body.contains("Access list not initialized"))
            let isEmpty = try await AccessList.isEmpty(on: harness.app.db)
            XCTAssertTrue(isEmpty, "a refused bootstrap must not create an entry")
        } catch {
            try? await harness.shutdown()
            throw error
        }
        try await harness.shutdown()
    }

    func testProductionBootstrapsWithTheFlagAndAuditsIt() async throws {
        setenv("DASHBOARD_BOOTSTRAP", "true", 1)
        defer { unsetenv("DASHBOARD_BOOTSTRAP") }
        let harness = try await DashboardHarness.make(DashboardHarness.production)
        do {
            try await DashboardAccessModel.query(on: harness.app.db).delete()
            let cookie = try await harness.login(email: "founder@example.com")
            XCTAssertNotNil(cookie)
            let role = try await AccessList.role(for: "founder@example.com", on: harness.app.db)
            XCTAssertEqual(role, .admin)
            let events = try await AdminEvents.recent(on: harness.app.db)
            XCTAssertTrue(events.contains { $0.action == "access.bootstrap" && $0.actor == "founder@example.com" })
            // The flag only matters while the list is empty.
            let second = try await harness.login(email: "second@example.com")
            XCTAssertNil(second)
        } catch {
            try? await harness.shutdown()
            throw error
        }
        try await harness.shutdown()
    }

    /// Two admins removed at the same moment. Removal A deletes inside an
    /// open transaction while removal B runs: without the lock B counts two
    /// admins (A's delete is uncommitted), deletes too, and both commit —
    /// zero admins. With it, B waits for A and then sees the last admin.
    func testConcurrentRemovalsNeverLeaveZeroAdmins() async throws {
        let harness = try await DashboardHarness.make()
        let db = harness.app.db
        do {
            try await DashboardAccessModel.query(on: db).delete()
            try await AccessList.add(entry: "a@example.com", role: .admin, on: db)
            try await AccessList.add(entry: "b@example.com", role: .admin, on: db)
            let ids = try await DashboardAccessModel.query(on: db).sort(\.$entry).all().compactMap(\.id)
            XCTAssertEqual(ids.count, 2)

            // B runs on another event loop's pool, so it can't merely queue
            // behind A's connection (which would hide the race).
            let otherLoop = try XCTUnwrap(
                harness.app.eventLoopGroup.makeIterator().first { $0 !== db.eventLoop }
            )
            let dbB = try XCTUnwrap(
                harness.app.databases.database(logger: harness.app.logger, on: otherLoop)
            )
            let removalB = try await db.transaction { tx -> Task<Bool, Error> in
                try await AccessList.remove(id: ids[0], inTransaction: tx)
                let removalB = Task { try await Self.removed(ids[1], on: dbB) }
                // Long enough for B to finish outright if nothing stops it.
                try await Task.sleep(for: .milliseconds(500))
                return removalB
            }
            let bRemoved = try await removalB.value

            XCTAssertFalse(bRemoved, "the second removal must see the first and refuse")
            let admins = try await DashboardAccessModel.query(on: db)
                .filter(\.$role == DashboardRole.admin.rawValue).count()
            XCTAssertEqual(admins, 1)
        } catch {
            try? await harness.shutdown()
            throw error
        }
        try await harness.shutdown()
    }

    /// True when the removal went through, false when it was refused as the
    /// last admin.
    static func removed(_ id: UUID, on db: Database) async throws -> Bool {
        do {
            try await AccessList.remove(id: id, on: db)
            return true
        } catch AccessListError.lastAdmin {
            return false
        }
    }
}
