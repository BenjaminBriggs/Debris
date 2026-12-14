import Fluent
import SQLKit

/// Composite index backing the crashes list's keyset pagination: the
/// row-value cursor comparison and its `(received_on, id)` ORDER BY walk this
/// index directly (backward for the newest-first direction). Replaces the
/// standalone `received_on` index, which this one also covers.
struct AddReceivedOnIdIndex: AsyncMigration {
    func prepare(on database: Database) async throws {
        try await database.transaction { database in
            guard let sql = database as? SQLDatabase else { return }
            try await sql.raw("CREATE INDEX idx_cr_received_on_id ON crash_reports (received_on, id)").run()
            try await sql.raw("DROP INDEX idx_cr_received_on").run()
        }
    }

    func revert(on database: Database) async throws {
        try await database.transaction { database in
            guard let sql = database as? SQLDatabase else { return }
            try await sql.raw("CREATE INDEX idx_cr_received_on ON crash_reports (received_on)").run()
            try await sql.raw("DROP INDEX idx_cr_received_on_id").run()
        }
    }
}
