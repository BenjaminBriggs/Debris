import Fluent
import Vapor

/// The DB-backed dashboard access list (roadmap #14). Seeds itself from the
/// `DASHBOARD_ALLOWED_EMAILS` env allowlist it replaces, as admins — under
/// the env scheme every allowlisted user could already do everything — so
/// existing deployments keep their access across the upgrade. The env
/// variable is not consulted after this migration runs.
struct CreateDashboardAccess: AsyncMigration {
    func prepare(on database: Database) async throws {
        try await database.schema(DashboardAccessModel.schema)
            .id()
            .field("entry", .string, .required)
            .field("role", .string, .required)
            .field("created_on", .datetime, .required)
            .unique(on: "entry")
            .create()

        let raw = Environment.get("DASHBOARD_ALLOWED_EMAILS") ?? ""
        for value in raw.split(separator: ",") {
            let entry = value.trimmingCharacters(in: .whitespaces).lowercased()
            guard AccessList.isValid(entry: entry) else { continue }
            try await DashboardAccessModel(entry: entry, role: .admin).create(on: database)
        }
    }

    func revert(on database: Database) async throws {
        try await database.schema(DashboardAccessModel.schema).delete()
    }
}
