import Fluent

/// The client's 30-day rotating install token on both report tables, for
/// distinct-device counts (users affected per group, crash-free users).
/// Nullable — pre-token clients simply don't send one, and their reports
/// render as an em dash in the users columns. Linkability is capped by the
/// SDK's rotation, not by anything stored here.
struct AddInstallToken: AsyncMigration {
    func prepare(on database: Database) async throws {
        try await database.transaction { database in
            try await database.schema("crash_reports")
                .field("install_token", .uuid)
                .update()
            try await database.schema("metrics_reports")
                .field("install_token", .uuid)
                .update()
        }
    }

    func revert(on database: Database) async throws {
        try await database.transaction { database in
            try await database.schema("crash_reports")
                .deleteField("install_token")
                .update()
            try await database.schema("metrics_reports")
                .deleteField("install_token")
                .update()
        }
    }
}
