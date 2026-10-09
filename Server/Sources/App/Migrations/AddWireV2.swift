import Fluent
import SQLKit

/// Wire schema v2: typed call-stack tree plus four new environment columns.
///
/// Wipes all existing rows first — a greenfield decision, stated plainly:
/// v1 rows' `diagnostic_raw`/`call_stack_tree` jsonb cannot decode under the
/// v2 `Diagnostic`/`CallStackTree` types, and a single old row would break any
/// page that fetches it. Dev-DB data is disposable; the migration wipes it
/// rather than asking operators to remember to. `group_states` is kept —
/// signatures are formula-compatible across v1/v2, so resolved/ignored states
/// remain valid.
///
/// No DDL is needed for the jsonb shape change itself; the four new columns
/// are nullable. `exception_code` keeps its signed BIGINT column — the wire's
/// UInt64 is stored via `Int64(bitPattern:)` (see CrashReportModel).
struct AddWireV2: AsyncMigration {
    func prepare(on database: Database) async throws {
        try await database.transaction { database in
            if let sql = database as? SQLDatabase {
                try await sql.raw("DELETE FROM crash_reports").run()
            }
            try await database.schema("crash_reports")
                .field("termination_category", .string)
                .field("is_testflight_app", .bool)
                .field("platform", .string)
                .field("low_power_mode", .bool)
                .update()
        }
    }

    /// Deleted rows are not restorable — acceptable, greenfield.
    func revert(on database: Database) async throws {
        try await database.transaction { database in
            try await database.schema("crash_reports")
                .deleteField("termination_category")
                .deleteField("is_testflight_app")
                .deleteField("platform")
                .deleteField("low_power_mode")
                .update()
        }
    }
}
