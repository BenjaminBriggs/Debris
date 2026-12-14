import Fluent
import SQLKit

struct CreateCrashReport: AsyncMigration {
    func prepare(on database: Database) async throws {
        try await database.transaction { database in
            try await database.schema("crash_reports")
                .id()
                .field("client_report_id", .uuid, .required)
                .field("diagnostic_index", .int, .required)
                .field("app_id", .uuid, .required, .references("apps", "id"))
                .field("kind", .string, .required)
                .field("app_version", .string, .required)
                .field("build_number", .string, .required)
                .field("os_version", .string, .required)
                .field("device_model", .string, .required)
                .field("signal", .int)
                .field("exception_type", .int)
                .field("exception_code", .int)
                .field("termination_reason", .string)
                .field("hang_duration_s", .double)
                .field("signature", .string)
                .field("window_start", .datetime, .required)
                .field("window_end", .datetime, .required)
                .field("received_on", .date, .required)
                .field("call_stack_tree", .json, .required)
                .field("diagnostic_raw", .json, .required)
                // Idempotent ingest: a retried batch inserts the same
                // (client_report_id, diagnostic_index) and is counted a duplicate.
                .unique(on: "client_report_id", "diagnostic_index")
                .create()

            if let sql = database as? SQLDatabase {
                try await sql.raw("CREATE INDEX idx_cr_app_day ON crash_reports (app_id, received_on)").run()
                try await sql.raw("CREATE INDEX idx_cr_signature ON crash_reports (signature)").run()
                try await sql.raw("CREATE INDEX idx_cr_kind ON crash_reports (kind)").run()
                try await sql.raw("CREATE INDEX idx_cr_app_version ON crash_reports (app_id, app_version)").run()
            }
        }
    }

    func revert(on database: Database) async throws {
        try await database.transaction { database in
            try await database.schema("crash_reports").delete()
        }
    }
}
