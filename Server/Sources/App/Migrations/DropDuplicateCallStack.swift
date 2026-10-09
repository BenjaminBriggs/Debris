import Fluent
import SQLKit

/// Every crash row stored its call stack twice: `call_stack_tree` and
/// `diagnostic_raw.callStackTree`. The stack is the largest field by far, so
/// the copy doubled storage (and what the byte quota has to allow) for
/// nothing; queries read the stack from `diagnostic_raw`.
struct DropDuplicateCallStack: AsyncMigration {
    func prepare(on database: Database) async throws {
        try await database.transaction { database in
            guard let sql = database as? SQLDatabase else { return }
            try await sql.raw("ALTER TABLE crash_reports DROP COLUMN call_stack_tree").run()
        }
    }

    func revert(on database: Database) async throws {
        try await database.transaction { database in
            guard let sql = database as? SQLDatabase else { return }
            try await sql.raw("ALTER TABLE crash_reports ADD COLUMN call_stack_tree jsonb").run()
            try await sql.raw(
                """
                UPDATE crash_reports
                SET call_stack_tree = COALESCE(diagnostic_raw->'callStackTree', '{}'::jsonb)
                """
            ).run()
            try await sql.raw(
                "ALTER TABLE crash_reports ALTER COLUMN call_stack_tree SET NOT NULL"
            ).run()
        }
    }
}
