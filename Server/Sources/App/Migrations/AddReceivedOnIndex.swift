import Fluent
import SQLKit

/// Standalone index on `received_on`. The composite `(app_id, received_on)`
/// index can't serve `crashesPerDay` or the default unfiltered crash-list sort,
/// which don't constrain `app_id`.
struct AddReceivedOnIndex: AsyncMigration {
    func prepare(on database: Database) async throws {
        try await database.transaction { database in
            guard let sql = database as? SQLDatabase else { return }
            try await sql.raw("CREATE INDEX idx_cr_received_on ON crash_reports (received_on)").run()
        }
    }

    func revert(on database: Database) async throws {
        try await database.transaction { database in
            guard let sql = database as? SQLDatabase else { return }
            try await sql.raw("DROP INDEX idx_cr_received_on").run()
        }
    }
}
