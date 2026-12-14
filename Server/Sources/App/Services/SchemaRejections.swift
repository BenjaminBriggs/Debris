import DebrisModels
import Fluent
import Foundation
import SQLKit
import Vapor

/// Records and reads the per-app wire-schema rejection counters (see the
/// `CreateSchemaRejection` migration). Recording is best-effort: the 422 the
/// client receives is the contract, the counter is bookkeeping — a failure
/// to count must never turn into a different ingest response.
enum SchemaRejections {
    /// Versions worth counting: anything an SDK has shipped or could plausibly
    /// ship next. The bundled ingest key is public, so without this bound
    /// every distinct `schemaVersion` integer would be a new row — unbounded
    /// table growth outside the ingest quota, all rendered on the Apps page.
    static let recordedVersions = 1...(CrashReportSchema.current + 5)
    /// Rows the Apps page reads; with the version bound this only bites on
    /// fleets with hundreds of apps, where it keeps the page cheap.
    static let displayLimit = 500

    static func record(on database: Database, appID: UUID?, schemaVersion: Int) async {
        guard
            recordedVersions.contains(schemaVersion),
            let appID, let sql = database as? SQLDatabase
        else { return }
        try? await sql.raw(
            """
            INSERT INTO schema_rejections
                (id, app_id, schema_version, count, first_seen, last_seen)
            VALUES
                (\(bind: UUID()), \(bind: appID), \(bind: schemaVersion), 1,
                 CURRENT_DATE, CURRENT_DATE)
            ON CONFLICT (app_id, schema_version)
            DO UPDATE SET count = schema_rejections.count + 1,
                          last_seen = CURRENT_DATE
            """
        ).run()
    }

    struct Row: Codable {
        let appID: UUID
        let schemaVersion: Int
        let count: Int
        let lastSeen: Date

        enum CodingKeys: String, CodingKey {
            case appID = "app_id"
            case schemaVersion = "schema_version"
            case count
            case lastSeen = "last_seen"
        }
    }

    static func perApp(on database: Database) async throws -> [Row] {
        guard let sql = database as? SQLDatabase else { return [] }
        return try await sql.raw(
            """
            SELECT app_id, schema_version, count, last_seen
            FROM schema_rejections
            ORDER BY last_seen DESC, schema_version DESC
            LIMIT \(bind: displayLimit)
            """
        ).all(decoding: Row.self)
    }
}
