import DebrisModels
import Fluent
import FluentSQL
import SQLKit
import Vapor

/// The admin-only Ops page: operational state that otherwise lives only in
/// logs — the last retention-purge outcome, how current the daily summaries
/// are, and the configured limits. Zero-JS like every other screen.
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
        let rawMetricsDays: Int
        /// "14:05 UTC, took 0.2 s", or "" before the first refresh.
        let summariesRefreshed: String
        let summariesPending: Int
        let summariesEvery: String
        let ingestDailyRowLimit: String
        let ingestDailyByteLimit: String
        let metricsStored: String
        let stacksPerGroup: Int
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
        let snapshot = try await RetentionState.load(on: req.dashboardDB)
        let events = try await AdminEvents.recent(on: req.dashboardDB)
        let summaries = try await SummaryRefresher.state(on: req.dashboardDB)
        let pending = try await SummaryRefresher.pendingDays(on: req.dashboardDB).count
        let months = Retention.months(fromEnvironment: Environment.get("RETENTION_MONTHS"))
        let context = OpsContext(
            retentionMonths: months,
            lastRunOn: snapshot.map { dayString($0.lastRunOn) } ?? "",
            lastRunOK: snapshot?.ok ?? false,
            reportsPurged: snapshot?.reportsPurged ?? 0,
            metricsPurged: snapshot?.metricsPurged ?? 0,
            sessionsPurged: snapshot?.sessionsPurged ?? 0,
            failure: snapshot?.failure ?? "",
            rawMetricsDays: Retention.rawMetricsDays(retentionDays: months * Retention.daysPerMonth),
            summariesRefreshed: summaries.map(Self.refreshed) ?? "",
            summariesPending: pending,
            summariesEvery: summaries.map(Self.cadence) ?? "",
            ingestDailyRowLimit: groupedCount(IngestQuota.dailyRowLimit()),
            ingestDailyByteLimit: "\(IngestQuota.dailyByteLimit() / (1 << 20)) MiB",
            metricsStored: IngestThinning.metricsRate().formatted(
                .percent.precision(.fractionLength(0...1)).locale(Locale(identifier: "en_US_POSIX"))),
            stacksPerGroup: StackLimiter.limit(),
            events: events.map {
                AdminEventRow(
                    day: dayString($0.day), actor: $0.actor,
                    action: $0.action, target: $0.target
                )
            },
            activeTab: "ops",
            navApps: try await navAppList(on: req.dashboardDB),
            selectedAppID: "",
            email: req.dashboardEmail,
            csrfToken: req.csrfToken()
        )
        return try await req.view.render("ops", context)
    }

    static func refreshed(_ state: SummaryRefresher.State) -> String {
        var style = Date.ISO8601FormatStyle(timeZone: UTCDay.calendar.timeZone)
            .year().month().day().dateTimeSeparator(.space).time(includingFractionalSeconds: false)
        style = style.dateSeparator(.dash)
        return "\(state.refreshedAt.formatted(style)) UTC"
    }

    /// How current pages are, from how long the last refresh took.
    static func cadence(_ state: SummaryRefresher.State) -> String {
        let took = String(format: "%.1f s", Double(state.tookMS) / 1000)
        if state.tookMS <= SummaryRefresher.longestPageWaitMS {
            return "When a page is opened. The last one took \(took)."
        }
        let minutes = Int((SummaryRefresher.interval(tookMS: state.tookMS) / 60).rounded(.up))
        return "About every \(minutes) min. The last one took \(took)."
    }
}
