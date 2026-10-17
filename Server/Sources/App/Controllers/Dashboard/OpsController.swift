import DebrisModels
import Fluent
import FluentSQL
import SQLKit
import Vapor

/// The admin-only Ops page: operational state that otherwise lives only in
/// logs — currently the last retention-purge outcome and the configured
/// windows. Zero-JS like every other screen.
struct OpsController: RouteCollection, DashboardHelpers {
    func boot(routes: RoutesBuilder) throws {
        routes.get("ops", use: ops)
    }

    struct AdminEventRow: Codable {
        let day: String
        let actor: String
        let action: String
        let target: String
    }

    struct OpsContext: Codable {
        let retentionMonths: Int
        /// Empty string when no scheduled pass has recorded yet.
        let lastRunOn: String
        let lastRunOK: Bool
        let reportsPurged: Int
        let metricsPurged: Int
        let sessionsPurged: Int
        let failure: String
        let ingestDailyRowLimit: String
        let ingestDailyByteLimit: String
        /// Latest admin actions, newest day first.
        let events: [AdminEventRow]
        let activeTab: String
        let navApps: [NavApp]
        let selectedAppID: String
        let email: String
        let csrfToken: String
    }

    @Sendable
    func ops(_ req: Request) async throws -> View {
        try requireAdmin(req)
        let snapshot = try await RetentionState.load(on: req.db)
        let events = try await AdminEvents.recent(on: req.db)
        let context = OpsContext(
            retentionMonths: Retention.months(
                fromEnvironment: Environment.get("RETENTION_MONTHS")),
            lastRunOn: snapshot.map { dayString($0.lastRunOn) } ?? "",
            lastRunOK: snapshot?.ok ?? false,
            reportsPurged: snapshot?.reportsPurged ?? 0,
            metricsPurged: snapshot?.metricsPurged ?? 0,
            sessionsPurged: snapshot?.sessionsPurged ?? 0,
            failure: snapshot?.failure ?? "",
            ingestDailyRowLimit: groupedCount(IngestQuota.dailyRowLimit()),
            ingestDailyByteLimit: "\(IngestQuota.dailyByteLimit() / (1 << 20)) MiB",
            events: events.map {
                AdminEventRow(
                    day: dayString($0.day), actor: $0.actor,
                    action: $0.action, target: $0.target
                )
            },
            activeTab: "ops",
            navApps: try await navAppList(on: req.db),
            selectedAppID: "",
            email: req.dashboardEmail,
            csrfToken: req.csrfToken()
        )
        return try await req.view.render("ops", context)
    }
}
