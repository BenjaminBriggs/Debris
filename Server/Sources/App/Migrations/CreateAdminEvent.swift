import Fluent

/// Admin audit trail: who did what to which target, day-coarse (consistent
/// with every other stored timestamp). Answers "who rotated the key" and
/// "who resolved this group" at month six.
struct CreateAdminEvent: AsyncMigration {
    func prepare(on database: Database) async throws {
        try await database.transaction { database in
            try await database.schema("admin_events")
                .id()
                .field("actor", .string, .required)
                .field("action", .string, .required)
                .field("target", .string, .required)
                .field("day", .date, .required)
                .create()
        }
    }

    func revert(on database: Database) async throws {
        try await database.transaction { database in
            try await database.schema("admin_events").delete()
        }
    }
}
