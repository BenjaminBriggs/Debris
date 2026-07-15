import Fluent
import SQLKit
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
        // The advisory lock is session-scoped, so lock and unlock must run on
        // the same pooled connection — hold one for the duration. The
        // migrator uses its own connections; the lock only serializes
        // replicas, it doesn't wrap the DDL.
        try await app.db.withConnection { connection in
            guard let sql = connection as? SQLDatabase else {
                throw Abort(.internalServerError, reason: "Migrations require a SQL database")
            }
            context.console.print("Waiting for the migration advisory lock…")
            _ = try await sql.raw("SELECT pg_advisory_lock(\(bind: Self.lockKey))").all()
            do {
                try await app.migrator.setupIfNeeded().get()
                try await app.migrator.prepareBatch().get()
            } catch {
                // Explicit unlock: pooled connections outlive the command's
                // work, and a session lock survives release to the pool.
                _ = try? await sql.raw("SELECT pg_advisory_unlock(\(bind: Self.lockKey))").all()
                throw error
            }
            _ = try await sql.raw("SELECT pg_advisory_unlock(\(bind: Self.lockKey))").all()
            context.console.print("Migrations complete")
        }
    }
}
