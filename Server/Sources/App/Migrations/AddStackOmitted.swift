import Fluent
import SQLKit

/// Marks a report stored without its call stack because its group already
/// had `STACKS_PER_GROUP_PER_DAY` of them that day (off by default). The
/// report still counts everywhere; only the stack is missing.
struct AddStackOmitted: AsyncMigration {
    func prepare(on database: Database) async throws {
        try await database.transaction { database in
            guard let sql = database as? SQLDatabase else { return }
            try await sql.raw(
                "ALTER TABLE crash_reports ADD COLUMN stack_omitted boolean NOT NULL DEFAULT false"
            ).run()
        }
    }

    func revert(on database: Database) async throws {
        try await database.transaction { database in
            guard let sql = database as? SQLDatabase else { return }
            try await sql.raw("ALTER TABLE crash_reports DROP COLUMN stack_omitted").run()
        }
    }
}
