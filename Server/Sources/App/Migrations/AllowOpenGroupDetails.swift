import Fluent
import SQLKit

/// Lets a `group_states` row hold an assignee, notes or an issue link while
/// the group is open: a NULL state reads as open everywhere "no row" did
/// (`s.state IS NULL`, `COALESCE(s.state, 'open')`). Before, details could
/// only be saved by resolving, and Reopen deleted them.
struct AllowOpenGroupDetails: AsyncMigration {
    func prepare(on database: Database) async throws {
        try await database.transaction { database in
            guard let sql = database as? SQLDatabase else { return }
            try await sql.raw("ALTER TABLE group_states ALTER COLUMN state DROP NOT NULL").run()
        }
    }

    func revert(on database: Database) async throws {
        try await database.transaction { database in
            guard let sql = database as? SQLDatabase else { return }
            try await sql.raw("DELETE FROM group_states WHERE state IS NULL").run()
            try await sql.raw("ALTER TABLE group_states ALTER COLUMN state SET NOT NULL").run()
        }
    }
}
