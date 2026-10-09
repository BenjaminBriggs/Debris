import Fluent
import SQLKit

/// Standalone `(received_on)` index on metrics_reports: `channelSums` and
/// the active half of `userCounts` filter on `received_on` alone (no
/// app_id), so the fleet overview seq-scanned the table — the composite
/// `idx_mr_app_day (app_id, received_on)` can't serve them. Plain
/// `(received_on)`, no `id` column: there is no keyset consumer here.
struct AddMetricsReceivedOnIndex: AsyncMigration {
    func prepare(on database: Database) async throws {
        try await database.transaction { database in
            guard let sql = database as? SQLDatabase else { return }
            try await sql.raw(
                "CREATE INDEX idx_mr_received_on ON metrics_reports (received_on)"
            ).run()
        }
    }

    func revert(on database: Database) async throws {
        try await database.transaction { database in
            guard let sql = database as? SQLDatabase else { return }
            try await sql.raw("DROP INDEX idx_mr_received_on").run()
        }
    }
}
