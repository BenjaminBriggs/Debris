import Fluent
import SQLKit

/// Splits symbol upload off the bundled ingest key: `POST /api/v1/symbols`
/// authenticates against this separate digest, a secret that lives on CI /
/// developer machines and never ships in an app bundle. Nullable — apps
/// registered before the split have no symbols key until one is rotated
/// into existence, and their symbol uploads 401 (default deny).
struct AddSymbolsKey: AsyncMigration {
    func prepare(on database: Database) async throws {
        try await database.transaction { database in
            guard let sql = database as? SQLDatabase else { return }
            try await sql.raw("ALTER TABLE apps ADD COLUMN symbols_key_digest text").run()
        }
    }

    func revert(on database: Database) async throws {
        try await database.transaction { database in
            guard let sql = database as? SQLDatabase else { return }
            try await sql.raw("ALTER TABLE apps DROP COLUMN symbols_key_digest").run()
        }
    }
}
