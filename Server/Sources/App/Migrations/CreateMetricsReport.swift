import Fluent
import SQLKit

/// Daily metric reports (roadmap #2). One row per submitted `MetricsReport`
/// — metric reports are already one per day per device, so there is no
/// per-diagnostic explosion to normalize away.
///
/// The whole `MetricsPayload` lives in one jsonb column rather than
/// per-family columns: termination sums (the only SQL-side aggregation)
/// extract fine with jsonb operators, histogram bucket-merging happens in
/// Swift after fetching the window's payloads (rows/day = devices/day —
/// trivially small at Debris's scale, and buckets don't sum sanely in SQL),
/// and new families need no DDL.
struct CreateMetricsReport: AsyncMigration {
    func prepare(on database: Database) async throws {
        try await database.transaction { database in
            try await database.schema("metrics_reports")
                .id()
                // Idempotent ingest: a retried batch reuses the client-generated
                // reportID and is counted a duplicate.
                .field("client_report_id", .uuid, .required)
                .field("app_id", .uuid, .required, .references("apps", "id", onDelete: .cascade))
                // Retention/index parity with crash_reports (day-coarse, privacy).
                .field("received_on", .date, .required)
                .field("window_start", .date, .required)
                .field("window_end", .date, .required)
                // Environment-derived fields are optional on the wire (MetricKit's
                // metric environment is optional), so every column is nullable.
                .field("app_version", .string)
                .field("build_number", .string)
                .field("os_version", .string)
                .field("platform", .string)
                .field("device_model", .string)
                .field("is_testflight_app", .bool)
                .field("includes_multiple_app_versions", .bool)
                .field("payload", .json, .required)
                .unique(on: "client_report_id")
                .create()

            if let sql = database as? SQLDatabase {
                try await sql.raw(
                    "CREATE INDEX idx_mr_app_day ON metrics_reports (app_id, received_on)"
                ).run()
            }
        }
    }

    func revert(on database: Database) async throws {
        try await database.transaction { database in
            try await database.schema("metrics_reports").delete()
        }
    }
}
