import Fluent
import SQLKit

/// The daily ingest budget charges stored bytes as well as rows (see
/// `IngestQuota`): rows alone let the public key fill a day's row budget
/// with maximum-size diagnostics.
struct AddIngestQuotaBytes: AsyncMigration {
    func prepare(on database: Database) async throws {
        try await database.transaction { database in
            guard let sql = database as? SQLDatabase else { return }
            try await sql.raw(
                "ALTER TABLE ingest_quotas ADD COLUMN bytes bigint NOT NULL DEFAULT 0"
            ).run()
        }
    }

    func revert(on database: Database) async throws {
        try await database.transaction { database in
            guard let sql = database as? SQLDatabase else { return }
            try await sql.raw("ALTER TABLE ingest_quotas DROP COLUMN bytes").run()
        }
    }
}
