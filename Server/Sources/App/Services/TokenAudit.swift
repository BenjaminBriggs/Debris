import Fluent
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
        return crashes + metrics
    }

    /// Deletes every row carrying the token. Returns (crashRows, metricsRows).
    static func purge(token: UUID, on db: Database) async throws -> (crashes: Int, metrics: Int) {
        let crashes = try await CrashReportModel.query(on: db)
            .filter(\.$installToken == token)
            .count()
        try await CrashReportModel.query(on: db)
            .filter(\.$installToken == token)
            .delete()
        let metrics = try await MetricsReportModel.query(on: db)
            .filter(\.$installToken == token)
            .count()
        try await MetricsReportModel.query(on: db)
            .filter(\.$installToken == token)
            .delete()
        return (crashes, metrics)
    }
}
