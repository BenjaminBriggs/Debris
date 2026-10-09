import Fluent

struct CreateSymbolMap: AsyncMigration {
    func prepare(on database: Database) async throws {
        try await database.transaction { database in
            try await database.schema("symbol_maps")
                .id()
                .field("app_id", .uuid, .required, .references("apps", "id"))
                .field("binary_uuid", .string, .required)
                .field("binary_name", .string, .required)
                .field("app_version", .string, .required)
                .field("build_number", .string, .required)
                // jsonb array of [offset, name] pairs. jsonb numerics are
                // arbitrary-precision, so offsets > 2^53 round-trip exactly.
                .field("symbols", .json, .required)
                .field("created_on", .date, .required) // day-coarse, like received_on
                // Idempotent upsert: re-uploading a binary UUID replaces its row.
                .unique(on: "app_id", "binary_uuid")
                .create()
        }
    }

    func revert(on database: Database) async throws {
        try await database.transaction { database in
            try await database.schema("symbol_maps").delete()
        }
    }
}
