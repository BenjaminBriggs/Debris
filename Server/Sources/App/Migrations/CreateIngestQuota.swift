import Fluent
import SQLKit

/// Per-app daily ingest row counters. The bundled ingest key is public, and
/// dedup is keyed on the client-minted report ID — fresh UUIDs would insert
/// rows forever. The counter is keyed on the authenticated app and the
/// day-coarse date only (never per-install; privacy invariant), and charges
/// only newly accepted rows, so idempotent retries stay free.
struct CreateIngestQuota: AsyncMigration {
    func prepare(on database: Database) async throws {
        try await database.transaction { database in
            try await database.schema("ingest_quotas")
                .id()
                .field("app_id", .uuid, .required, .references("apps", "id", onDelete: .cascade))
                .field("day", .date, .required)
                .field("rows", .int64, .required)
                .unique(on: "app_id", "day")
                .create()
        }
    }

    func revert(on database: Database) async throws {
        try await database.transaction { database in
            try await database.schema("ingest_quotas").delete()
        }
    }
}
