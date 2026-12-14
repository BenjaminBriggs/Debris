import Fluent
import Foundation
import SQLKit

/// Erases one app and everything stored for it — the per-app erasure path
/// (an app retired, a customer's data on request). Every app-owned table
/// cascades from `apps` (see `CascadeAppDeletes`), so one DELETE removes
/// reports, metrics, triage state, symbol maps, release markers, quota
/// rows and schema-rejection counters in a single transaction.
enum AppDeletion {
    /// Rows held per app-owned table, for the dry run and the receipt.
    static let ownedTables = [
        "crash_reports", "metrics_reports", "group_states", "symbol_maps",
        "release_markers", "ingest_quotas", "schema_rejections",
    ]

    struct Inventory {
        let app: AppModel
        let rows: [(table: String, count: Int)]
    }

    static func inventory(bundleID: String, on db: Database) async throws -> Inventory? {
        guard
            let app = try await AppModel.query(on: db).filter(\.$bundleID == bundleID).first(),
            let appID = app.id,
            let sql = db as? SQLDatabase
        else { return nil }
        struct Count: Decodable { let count: Int }
        var rows: [(table: String, count: Int)] = []
        for table in ownedTables {
            let count = try await sql.raw(
                "SELECT count(*)::bigint AS count FROM \(ident: table) WHERE app_id = \(bind: appID)"
            ).first(decoding: Count.self)?.count ?? 0
            rows.append((table, count))
        }
        return Inventory(app: app, rows: rows)
    }

    /// Deletes the app (cascading) and records the erasure in the audit
    /// trail, atomically. Returns false when no such app exists.
    static func delete(bundleID: String, actor: String, on db: Database) async throws -> Bool {
        try await db.transaction { database in
            guard
                let app = try await AppModel.query(on: database)
                    .filter(\.$bundleID == bundleID).first()
            else { return false }
            try await app.delete(on: database)
            try await AdminEvents.record(
                actor: actor, action: "app.delete", target: bundleID, on: database)
            return true
        }
    }
}
