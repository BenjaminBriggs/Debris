import Fluent
import SQLKit

/// Converts the day-coarse-windows invariant from client-assumed to
/// server-enforced: `crash_reports.window_start/window_end` become DATE
/// (as `metrics_reports` already is), so a buggy or hostile client can no
/// longer persist wall-clock-precision windows. Honest clients send
/// midnight-UTC dates, which cast losslessly.
struct DayCoarseCrashWindows: AsyncMigration {
    func prepare(on database: Database) async throws {
        try await database.transaction { database in
            guard let sql = database as? SQLDatabase else { return }
            try await sql.raw(
                "ALTER TABLE crash_reports ALTER COLUMN window_start TYPE date USING window_start::date"
            ).run()
            try await sql.raw(
                "ALTER TABLE crash_reports ALTER COLUMN window_end TYPE date USING window_end::date"
            ).run()
        }
    }

    func revert(on database: Database) async throws {
        try await database.transaction { database in
            guard let sql = database as? SQLDatabase else { return }
            try await sql.raw(
                "ALTER TABLE crash_reports ALTER COLUMN window_start TYPE timestamptz USING window_start::timestamptz"
            ).run()
            try await sql.raw(
                "ALTER TABLE crash_reports ALTER COLUMN window_end TYPE timestamptz USING window_end::timestamptz"
            ).run()
        }
    }
}
