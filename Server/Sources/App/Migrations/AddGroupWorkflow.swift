import Fluent
import SQLKit

/// Group workflow fields: who owns the fix and where the ticket lives.
/// Free-text assignee (no user table to reference — dashboard identities
/// are OIDC emails) and an https issue URL validated at POST.
struct AddGroupWorkflow: AsyncMigration {
    func prepare(on database: Database) async throws {
        try await database.transaction { database in
            guard let sql = database as? SQLDatabase else { return }
            try await sql.raw("ALTER TABLE group_states ADD COLUMN assignee text").run()
            try await sql.raw("ALTER TABLE group_states ADD COLUMN issue_url text").run()
        }
    }

    func revert(on database: Database) async throws {
        try await database.transaction { database in
            guard let sql = database as? SQLDatabase else { return }
            try await sql.raw("ALTER TABLE group_states DROP COLUMN assignee").run()
            try await sql.raw("ALTER TABLE group_states DROP COLUMN issue_url").run()
        }
    }
}
