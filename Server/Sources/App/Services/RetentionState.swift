import Fluent
import Foundation
import SQLKit

/// The persisted outcome of the most recent scheduled retention pass — one
/// upserted row, day-coarse. Read by the Ops page; written by
/// `Retention.runScheduledPass`.
enum RetentionState {
    struct Snapshot: Codable {
        let lastRunOn: Date
        let ok: Bool
        let reportsPurged: Int
        let metricsPurged: Int
        let sessionsPurged: Int
        let failure: String?

        enum CodingKeys: String, CodingKey {
            case lastRunOn = "last_run_on"
            case ok
            case reportsPurged = "reports_purged"
            case metricsPurged = "metrics_purged"
            case sessionsPurged = "sessions_purged"
            case failure
        }
    }

    static func record(_ snapshot: Snapshot, on database: any Database) async throws {
        guard let sql = database as? SQLDatabase else { return }
        let failure: any SQLExpression = snapshot.failure.map { SQLBind($0) } ?? SQLLiteral.null
        // Day-coarse on write, like every other stored timestamp.
        let day = Calendar(identifier: .gregorian).startOfDay(for: snapshot.lastRunOn)
        try await sql.raw(
            """
            INSERT INTO retention_state
                (id, key, last_run_on, ok, reports_purged, metrics_purged, sessions_purged, failure)
            VALUES
                (\(bind: UUID()), 'retention', \(bind: day), \(bind: snapshot.ok),
                 \(bind: snapshot.reportsPurged), \(bind: snapshot.metricsPurged),
                 \(bind: snapshot.sessionsPurged), \(failure))
            ON CONFLICT (key) DO UPDATE SET
                last_run_on = EXCLUDED.last_run_on,
                ok = EXCLUDED.ok,
                reports_purged = EXCLUDED.reports_purged,
                metrics_purged = EXCLUDED.metrics_purged,
                sessions_purged = EXCLUDED.sessions_purged,
                failure = EXCLUDED.failure
            """
        ).run()
    }

    static func load(on database: any Database) async throws -> Snapshot? {
        guard let sql = database as? SQLDatabase else { return nil }
        return try await sql.raw(
            """
            SELECT last_run_on, ok, reports_purged, metrics_purged, sessions_purged, failure
            FROM retention_state WHERE key = 'retention'
            """
        ).first(decoding: Snapshot.self)
    }
}
