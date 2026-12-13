import Fluent

struct CreateReleaseMarker: AsyncMigration {
    func prepare(on database: Database) async throws {
        try await database.transaction { database in
            try await database.schema(ReleaseMarkerModel.schema)
                .id()
                .field("app_id", .uuid, .required, .references("apps", "id", onDelete: .cascade))
                .field("app_version", .string, .required)
                .field("released_on", .date, .required)
                .field("source", .string, .required)
                .unique(on: "app_id", "app_version")
                .create()
        }
    }

    func revert(on database: Database) async throws {
        try await database.transaction { database in
            try await database.schema(ReleaseMarkerModel.schema).delete()
        }
    }
}
