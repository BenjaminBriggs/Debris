import Fluent
import SQLKit

/// Last-purge bookkeeping for the Ops page. A retention purge that has
/// failed nightly since a migration is a compliance incident nobody notices
/// when the only trace is a log line; this single upserted row (day-coarse,
/// like every other timestamp) makes the outcome visible.
struct CreateRetentionState: AsyncMigration {
    func prepare(on database: Database) async throws {
        try await database.transaction { database in
            try await database.schema("retention_state")
                .id()
                .field("key", .string, .required)
                .field("last_run_on", .date, .required)
                .field("ok", .bool, .required)
                .field("reports_purged", .int64, .required)
                .field("metrics_purged", .int64, .required)
                .field("sessions_purged", .int64, .required)
                .field("failure", .string)
                .unique(on: "key")
                .create()
        }
    }

    func revert(on database: Database) async throws {
        try await database.transaction { database in
            try await database.schema("retention_state").delete()
        }
    }
}
