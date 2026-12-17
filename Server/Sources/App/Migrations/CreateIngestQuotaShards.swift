import Fluent
import SQLKit

/// The daily ingest budget, spread over `IngestQuota.shards` rows per app.
/// One row per app made every upload for that app queue for it: with a
/// standby confirming each commit, one app managed about 165 uploads a
/// second however many connections it had.
///
/// A new table rather than a new column on `ingest_quotas`: a process still
/// running the previous version upserts on that table's (app_id, day) key
/// during a rolling upgrade. The day of the upgrade starts with a fresh
/// budget; `ingest_quotas` is unused from then on and ages out.
struct CreateIngestQuotaShards: AsyncMigration {
    func prepare(on database: Database) async throws {
        try await database.transaction { database in
            guard let sql = database as? SQLDatabase else { return }
            try await sql.raw(
                """
                CREATE TABLE ingest_quota_shards (
                    app_id uuid NOT NULL REFERENCES apps(id) ON DELETE CASCADE,
                    day date NOT NULL,
                    shard smallint NOT NULL,
                    rows bigint NOT NULL,
                    bytes bigint NOT NULL,
                    PRIMARY KEY (app_id, day, shard)
                )
                """
            ).run()
        }
    }

    func revert(on database: Database) async throws {
        try await database.transaction { database in
            guard let sql = database as? SQLDatabase else { return }
            try await sql.raw("DROP TABLE ingest_quota_shards").run()
        }
    }
}
