import FluentPostgresDriver
import SQLKit
import XCTVapor

@testable import App

final class DatabaseSettingsTests: XCTestCase {
    func testPoolSizeDefaultsToFourAndIsOverridable() {
        XCTAssertEqual(DatabaseSettings.maxConnectionsPerEventLoop(nil), 4)
        XCTAssertEqual(DatabaseSettings.maxConnectionsPerEventLoop("8"), 8)
        XCTAssertEqual(DatabaseSettings.maxConnectionsPerEventLoop("0"), 4)
        XCTAssertEqual(DatabaseSettings.maxConnectionsPerEventLoop("lots"), 4)
    }

    func testCAFileForcesVerifiedTLS() throws {
        let url = "postgres://admin:secret@db.internal:5432/debris?sslmode=disable"
        let plain = try DatabaseSettings.postgresConfiguration(url: url, caFile: nil)
        XCTAssertFalse(plain.coreConfiguration.tls.isAllowed)

        // Any PEM bundle will do; use the system's.
        let bundle = try XCTUnwrap(
            ["/etc/ssl/certs/ca-certificates.crt", "/etc/ssl/cert.pem"]
                .first { FileManager.default.fileExists(atPath: $0) },
            "no system CA bundle to test with"
        )
        let pinned = try DatabaseSettings.postgresConfiguration(url: url, caFile: bundle)
        XCTAssertTrue(pinned.coreConfiguration.tls.isEnforced)

        XCTAssertThrowsError(
            try DatabaseSettings.postgresConfiguration(url: url, caFile: "/nonexistent/ca.pem")
        )
    }

    /// Day buckets come from CURRENT_DATE and ::date casts, which follow the
    /// session zone: every pooled connection must be in UTC regardless of
    /// the server's default.
    func testEverySessionRunsInUTC() async throws {
        let harness = try await DashboardHarness.make()
        do {
            struct Zone: Decodable { let zone: String }
            let sql = try XCTUnwrap(harness.app.db as? SQLDatabase)
            let zone = try await sql.raw("SELECT current_setting('TimeZone') AS zone")
                .first(decoding: Zone.self)
            XCTAssertEqual(zone?.zone, "UTC")
        } catch {
            try? await harness.shutdown()
            throw error
        }
        try await harness.shutdown()
    }

    /// The entrypoint runs `migrate-locked` first. With one event loop and a
    /// one-connection pool (a 1-vCPU host on the old defaults), holding a
    /// pooled connection for the lock starved the migrator: it waited out the
    /// pool timeout and the container exited. The lock now lives on its own
    /// connection.
    func testMigrateLockedCompletesOnASingleEventLoopWithAOneConnectionPool() async throws {
        setenv("DATABASE_MAX_CONNECTIONS_PER_EVENT_LOOP", "1", 1)
        defer { unsetenv("DATABASE_MAX_CONNECTIONS_PER_EVENT_LOOP") }
        setenv("PUBLIC_BASE_URL", "http://localhost:8080", 1)
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let app = try await Application.make(.testing, .shared(group))
        do {
            try await configure(app)
            try await app.autoRevert()

            var context = CommandContext(console: Terminal(), input: CommandInput(arguments: ["App"]))
            context.application = app
            try await MigrateLockedCommand().run(using: context, signature: .init())

            let pending = try await app.migrator.previewPrepareBatch().get()
            XCTAssertTrue(pending.isEmpty, "every migration should have run")
        } catch {
            try? await app.asyncShutdown()
            try? await group.shutdownGracefully()
            throw error
        }
        try await app.asyncShutdown()
        try await group.shutdownGracefully()
    }
}
