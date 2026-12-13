import Fluent
import SQLKit

/// Per-app counters of submissions rejected for an unsupported wire
/// `schemaVersion`. The SDK deletes reports on any non-429 4xx, so a schema
/// bump would otherwise show up only as unattributable traffic decay; this
/// table makes the decay visible per app and per rejected version on the
/// dashboard. Day-coarse dates only (privacy invariant).
struct CreateSchemaRejection: AsyncMigration {
    func prepare(on database: Database) async throws {
        try await database.transaction { database in
            try await database.schema("schema_rejections")
                .id()
                .field("app_id", .uuid, .required, .references("apps", "id", onDelete: .cascade))
                .field("schema_version", .int64, .required)
                .field("count", .int64, .required)
                .field("first_seen", .date, .required)
                .field("last_seen", .date, .required)
                .unique(on: "app_id", "schema_version")
                .create()
        }
    }

    func revert(on database: Database) async throws {
        try await database.transaction { database in
            try await database.schema("schema_rejections").delete()
        }
    }
}
