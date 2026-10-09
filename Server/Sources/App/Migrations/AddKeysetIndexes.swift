import Fluent
import SQLKit

/// Indexes for the shipped query shapes. The crashes list is app-scoped
/// keyset pagination on (received_on, id), but the only keyset index was
/// (received_on, id) — every app's rows interleaved. Group detail pages
/// one (app, signature) the same way. (app_id, received_on, id) also covers
/// everything the older (app_id, received_on) index served.
struct AddKeysetIndexes: AsyncMigration {
    func prepare(on database: Database) async throws {
        try await database.transaction { database in
            guard let sql = database as? SQLDatabase else { return }
            try await sql.raw(
                "CREATE INDEX idx_cr_app_received_on_id ON crash_reports (app_id, received_on, id)"
            ).run()
            try await sql.raw(
                """
                CREATE INDEX idx_cr_app_signature_received_on_id
                ON crash_reports (app_id, signature, received_on, id)
                """
            ).run()
            try await sql.raw("DROP INDEX idx_cr_app_day").run()
        }
    }

    func revert(on database: Database) async throws {
        try await database.transaction { database in
            guard let sql = database as? SQLDatabase else { return }
            try await sql.raw("CREATE INDEX idx_cr_app_day ON crash_reports (app_id, received_on)").run()
            try await sql.raw("DROP INDEX idx_cr_app_signature_received_on_id").run()
            try await sql.raw("DROP INDEX idx_cr_app_received_on_id").run()
        }
    }
}
