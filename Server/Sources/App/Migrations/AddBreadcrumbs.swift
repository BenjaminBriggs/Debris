import Fluent

/// Nullable `breadcrumbs` jsonb column: the diagnostic's app-recorded event
/// trail, oldest first. Present on crashes only. `.json` maps to jsonb here,
/// matching `call_stack_tree` and `diagnostic_raw`.
struct AddBreadcrumbs: AsyncMigration {
    func prepare(on database: Database) async throws {
        try await database.transaction { database in
            try await database.schema("crash_reports")
                .field("breadcrumbs", .json)
                .update()
        }
    }

    func revert(on database: Database) async throws {
        try await database.transaction { database in
            try await database.schema("crash_reports")
                .deleteField("breadcrumbs")
                .update()
        }
    }
}
