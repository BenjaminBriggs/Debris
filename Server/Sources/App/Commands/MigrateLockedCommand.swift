import Fluent
import FluentPostgresDriver
import Vapor

/// `swift run App migrate-locked` — Fluent's migrator with a Postgres
/// advisory lock around it. Fluent has no cross-instance lock of its own, so
/// two replicas booting through docker-entrypoint.sh could race CREATE
/// TABLE/INDEX; the loser exits and restarts, which makes rolling deploys
/// flaky. The lock serializes them: the second replica blocks until the
/// winner finishes, then finds nothing left to do.
struct MigrateLockedCommand: AsyncCommand {
    struct Signature: CommandSignature {}

    /// Arbitrary fixed key identifying "Debris migrations" cluster-wide.
    static let lockKey: Int64 = 0x6465_6272_6973  // "debris"

    var help: String {
        "Runs migrations under a Postgres advisory lock so concurrent replicas can't race"
    }

    func run(using context: CommandContext, signature: Signature) async throws {
        let app = context.application
        guard let configuration = app.postgresConfiguration else {
            throw Abort(.internalServerError, reason: "Migrations require a Postgres database")
        }
        // The advisory lock is session-scoped, so lock and unlock need one
        // connection held throughout — a dedicated one, outside the pool.
        // Holding a *pooled* connection starved the migrator wherever the
        // pool had a single connection on the migrator's event loop (any
        // 1-vCPU host): it waited out the pool timeout, the command threw,
        // and the entrypoint's `set -e` stopped the container. The lock only
        // serializes replicas; it doesn't wrap the DDL.
        let connection = try await PostgresConnection.connect(
            on: app.eventLoopGroup.any(),
            configuration: configuration.coreConfiguration,
            id: 0,
            logger: app.logger
        )
        do {
            context.console.print("Waiting for the migration advisory lock…")
            try await connection.query("SELECT pg_advisory_lock(\(Self.lockKey))", logger: app.logger)
            try await app.migrator.setupIfNeeded().get()
            try await app.migrator.prepareBatch().get()
        } catch {
            // Closing the session releases its advisory lock too.
            try? await connection.close()
            throw error
        }
        _ = try? await connection.query("SELECT pg_advisory_unlock(\(Self.lockKey))", logger: app.logger)
        try await connection.close()
        context.console.print("Migrations complete")
    }
}
