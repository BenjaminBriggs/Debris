import Fluent
import Vapor

/// The DB-backed dashboard access list (roadmap #14). Seeds itself from the
/// `DASHBOARD_ALLOWED_EMAILS` env allowlist it replaces, as admins — under
/// the env scheme every allowlisted user could already do everything — so
/// existing deployments keep their access across the upgrade. The env
/// variable is not consulted after this migration runs.
struct CreateDashboardAccess: AsyncMigration {
    func prepare(on database: Database) async throws {
        try await database.transaction { database in
            try await database.schema(DashboardAccessModel.schema)
                .id()
                .field("entry", .string, .required)
                .field("role", .string, .required)
                .field("created_on", .datetime, .required)
                .unique(on: "entry")
                .create()

            let raw = Environment.get("DASHBOARD_ALLOWED_EMAILS") ?? ""
            for entry in Self.seedEntries(raw) {
                try await DashboardAccessModel(entry: entry, role: .admin).create(on: database)
            }
        }
    }

    /// The env list's valid entries, lowercased and deduplicated in order.
    /// `a@x.com,A@x.com` must seed one row: a second insert would violate
    /// the unique constraint and fail the migration on every boot.
    static func seedEntries(_ raw: String) -> [String] {
        var seen = Set<String>()
        return raw.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .filter { AccessList.isValid(entry: $0) && seen.insert($0).inserted }
    }

    func revert(on database: Database) async throws {
        try await database.transaction { database in
            try await database.schema(DashboardAccessModel.schema).delete()
        }
    }
}
