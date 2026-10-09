import Fluent
import SQLKit

/// Triage state overlay for crash groups. Groups stay derived from
/// `crash_reports GROUP BY signature`; a row here marks a `(app_id, signature)`
/// pair as resolved/ignored/regressed. Absence of a row means open.
/// `updated_on` is deliberately day-coarse (privacy invariant).
struct CreateGroupState: AsyncMigration {
    func prepare(on database: Database) async throws {
        try await database.transaction { database in
            try await database.schema("group_states")
                .id()
                .field("app_id", .uuid, .required, .references("apps", "id"))
                .field("signature", .string, .required)
                .field("state", .string, .required) // 'resolved' | 'ignored' | 'regressed'
                .field("resolved_in_app_version", .string)
                .field("notes", .string)
                .field("updated_on", .date, .required)
                .unique(on: "app_id", "signature")
                .create()
            // The dashboard aggregates per signature across apps.
            if let sql = database as? SQLDatabase {
                try await sql.raw("CREATE INDEX idx_gs_signature ON group_states (signature)").run()
            }
        }
    }

    func revert(on database: Database) async throws {
        try await database.transaction { database in
            try await database.schema("group_states").delete()
        }
    }
}
