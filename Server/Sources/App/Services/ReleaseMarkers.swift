import Fluent
import SQLKit
import Vapor

/// Release dates per (app, version) — see ReleaseMarkerModel.
enum ReleaseMarkers {
    /// Stamps today as the release date on the first symbols upload for a
    /// version. Never overwrites: re-uploads don't move the date, and a
    /// manually set date always wins.
    static func stampFromSymbols(appID: UUID, appVersion: String, on db: Database) async throws {
        guard let sql = db as? SQLDatabase else { return }
        try await sql.raw(
            """
            INSERT INTO release_markers (id, app_id, app_version, released_on, source)
            VALUES (\(bind: UUID()), \(bind: appID), \(bind: appVersion), CURRENT_DATE, 'symbols')
            ON CONFLICT (app_id, app_version) DO NOTHING
            """
        ).run()
    }

    /// Manual set/override from the dashboard (admin-only at the route).
    static func setManual(
        appID: UUID, appVersion: String, releasedOn: Date, on db: Database
    ) async throws {
        guard let sql = db as? SQLDatabase else { return }
        try await sql.raw(
            """
            INSERT INTO release_markers (id, app_id, app_version, released_on, source)
            VALUES (\(bind: UUID()), \(bind: appID), \(bind: appVersion), \(bind: releasedOn), 'manual')
            ON CONFLICT (app_id, app_version) DO UPDATE
            SET released_on = EXCLUDED.released_on, source = 'manual'
            """
        ).run()
    }

    static func dates(appID: UUID, on db: Database) async throws -> [String: Date] {
        let rows = try await ReleaseMarkerModel.query(on: db)
            .filter(\.$app.$id == appID).all()
        return Dictionary(uniqueKeysWithValues: rows.map { ($0.appVersion, $0.releasedOn) })
    }
}
