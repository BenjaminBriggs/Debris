import Fluent
import SQLKit
import Foundation
import Vapor

/// Transparency: everything the server holds for one install token — the
/// demonstrable maximum blast radius of a single token (one app, one ≤30-day
/// epoch; rotation is client-enforced, so nothing here can extend it).
/// Powers the `token-audit` CLI command. Note the SDK never shows the token
/// to end users, so a full GDPR Art. 15/17 flow would additionally need
/// SDK-side token visibility — this is the operator half.
enum TokenAudit {
    struct RowSummary {
        let table: String
        let id: UUID?
        let appID: UUID
        let kind: String
        let appVersion: String
        let receivedOn: Date
    }

    static func collect(token: UUID, on db: Database) async throws -> [RowSummary] {
        let crashes = try await CrashReportModel.query(on: db)
            .filter(\.$installToken == token)
            .sort(\.$receivedOn)
            .all()
            .map { model in
                RowSummary(
                    table: "crash_reports", id: model.id, appID: model.$app.id,
                    kind: model.kind, appVersion: model.appVersion,
                    receivedOn: model.receivedOn
                )
            }
        let metrics = try await MetricsReportModel.query(on: db)
            .filter(\.$installToken == token)
            .sort(\.$receivedOn)
            .all()
            .map { model in
                RowSummary(
                    table: "metrics_reports", id: model.id, appID: model.$app.id,
                    kind: "metrics", appVersion: model.appVersion ?? "",
                    receivedOn: model.receivedOn
                )
            }
        struct Known: Decodable {
            let appID: UUID
            let appVersion: String?
            let lastSeen: Date

            enum CodingKeys: String, CodingKey {
                case appID = "app_id"
                case appVersion = "app_version"
                case lastSeen = "last_seen"
            }
        }
        let known = try await (db as? any SQLDatabase)?.raw(
            """
            SELECT app_id, app_version, GREATEST(metrics_on, crash_on) AS last_seen
            FROM install_tokens WHERE install_token = \(bind: token)
            """
        ).all(decoding: Known.self) ?? []
        return crashes + metrics + known.map {
            RowSummary(
                table: "install_tokens", id: nil, appID: $0.appID, kind: "last seen",
                appVersion: $0.appVersion ?? "", receivedOn: $0.lastSeen
            )
        }
    }

    /// Deletes every row carrying the token, and adds up again the days those
    /// rows counted towards. Returns (crashRows, metricsRows).
    /// One transaction, and each count is the DELETE's own RETURNING tally,
    /// so a row arriving mid-purge can't be counted without being deleted
    /// (or the reverse).
    static func purge(token: UUID, on db: Database) async throws -> (crashes: Int, metrics: Int) {
        try await db.transaction { database in
            guard let sql = database as? SQLDatabase else {
                throw Abort(.internalServerError, reason: "Token purge requires a SQL database")
            }
            struct Deleted: Decodable {
                let appID: UUID
                let day: Date
                let signature: String

                enum CodingKeys: String, CodingKey {
                    case appID = "app_id"
                    case day = "received_on"
                    case signature
                }
            }
            let crashes = try await sql.raw(
                """
                DELETE FROM crash_reports WHERE install_token = \(bind: token)
                RETURNING app_id, received_on, COALESCE(signature, '') AS signature
                """
            ).all(decoding: Deleted.self)
            let metrics = try await sql.raw(
                """
                DELETE FROM metrics_reports WHERE install_token = \(bind: token)
                RETURNING app_id, received_on, '' AS signature
                """
            ).all(decoding: Deleted.self)
            let groups = Dictionary(grouping: crashes) { "\($0.appID) \($0.signature)" }
                .values.compactMap(\.first).map { (appID: $0.appID, signature: $0.signature) }
            try await Summaries.forget(
                token: token, days: Array(Set((crashes + metrics).map(\.day))), groups: groups,
                on: database)
            return (crashes.count, metrics.count)
        }
    }
}
