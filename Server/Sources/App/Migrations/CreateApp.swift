import Fluent

struct CreateApp: AsyncMigration {
    func prepare(on database: Database) async throws {
        try await database.transaction { database in
            try await database.schema("apps")
                .id()
                .field("name", .string, .required)
                .field("bundle_id", .string, .required)
                .field("api_key", .string, .required)
                .field("created_on", .date, .required)
                .unique(on: "bundle_id")
                .unique(on: "api_key")
                .create()
        }
    }

    func revert(on database: Database) async throws {
        try await database.transaction { database in
            try await database.schema("apps").delete()
        }
    }
}
