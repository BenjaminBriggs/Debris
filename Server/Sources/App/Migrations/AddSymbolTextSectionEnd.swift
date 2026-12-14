import Fluent
import SQLKit

/// The end of each map's `__TEXT,__text` section (same basis as its symbol
/// offsets), when debris-symbols sends it: an offset past the last function
/// otherwise resolved to the last symbol — with a stripped binary's sparse
/// map, every frame read as `main`.
struct AddSymbolTextSectionEnd: AsyncMigration {
    func prepare(on database: Database) async throws {
        try await database.transaction { database in
            guard let sql = database as? SQLDatabase else { return }
            try await sql.raw("ALTER TABLE symbol_maps ADD COLUMN text_section_end bigint").run()
        }
    }

    func revert(on database: Database) async throws {
        try await database.transaction { database in
            guard let sql = database as? SQLDatabase else { return }
            try await sql.raw("ALTER TABLE symbol_maps DROP COLUMN text_section_end").run()
        }
    }
}
