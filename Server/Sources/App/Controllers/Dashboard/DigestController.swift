import DebrisModels
import Fluent
import FluentSQL
import SQLKit
import Vapor

/// "What changed since last Monday" without eyeballing sparklines: the last
/// 7 complete days against the 7 before, per app — report counts, crash-free delta,
/// groups that first appeared this week, currently regressed groups, and
/// the top climbers. Zero new collection; every query already took a days
/// parameter.
struct DigestController: RouteCollection, DashboardHelpers {
    func boot(routes: RoutesBuilder) throws {
        routes.get("digest", use: digest)
    }

    struct ClimberRow: Codable {
        let signature: String
        let shortSignature: String
        let title: String
        let thisWeek: Int
        let priorWeek: Int
    }

    struct AppDigest: Codable {
        let appID: String
        let appName: String
        let reportsThisWeek: Int
        let reportsPriorWeek: Int
        /// Production crash-free rates per window; "" renders an em dash.
        let crashFreeThisWeek: String
        let crashFreePriorWeek: String
        /// Groups whose first report EVER arrived in the last 7 days —
        /// deliberately from the groups CTE's first_seen, not
        /// newGroupCounts, which attributes first appearance to a version.
        let newGroups: Int
        let regressedGroups: Int
        let climbers: [ClimberRow]
    }

    struct DigestContext: Codable {
        let apps: [AppDigest]
        /// First day of the prior window (today − 14).
        let windowStart: String
        /// Last day of the prior window (today − 8).
        let priorEnd: String
        /// First day of this week (today − 7).
        let windowMiddle: String
        /// Last day of this week (today − 1): today is still filling.
        let weekEnd: String
        let activeTab: String
        let navApps: [NavApp]
        let selectedAppID: String
        let email: String
        let csrfToken: String
    }

    @Sendable
    func digest(_ req: Request) async throws -> View {
        let models = try await AppModel.query(on: req.dashboardDB).sort(\.$name).all()
        // Two complete 7-day weeks ending yesterday: this week is
        // today−7…today−1, the prior week today−14…today−8. Today is still
        // filling, so counting it would bias this week low. Report counts,
        // new groups, climbers and the channel-sum rates all compare the
        // same weeks.
        let today = UTCDay.today()
        let weekEnd = UTCDay.adding(days: -1, to: today)
        let weekStart = UTCDay.adding(days: -7, to: today)
        let priorStart = UTCDay.adding(days: -14, to: today)
        let priorEnd = UTCDay.adding(days: -8, to: today)

        // Additive channel sums: prior week = trailing 14 − trailing 7.
        let sums7 = Self.productionSums(
            try await MetricsQueries.channelSums(on: req.dashboardDB, days: 7, endingDaysAgo: 1))
        let sums14 = Self.productionSums(
            try await MetricsQueries.channelSums(on: req.dashboardDB, days: 14, endingDaysAgo: 1))

        var digests: [AppDigest] = []
        for model in models {
            guard let appID = model.id else { continue }

            let perDay = try await StatsQueries.crashesPerDay(on: req.dashboardDB, days: 15, appID: appID)
                .filter { $0.day < today }
            let reportsThisWeek = perDay.filter { $0.day >= weekStart }.reduce(0) { $0 + $1.count }
            let reportsPriorWeek = perDay.filter { $0.day < weekStart }.reduce(0) { $0 + $1.count }

            let this = sums7[appID] ?? (sessions: 0, crashes: 0)
            let both = sums14[appID] ?? (sessions: 0, crashes: 0)
            let prior = (sessions: both.sessions - this.sessions, crashes: both.crashes - this.crashes)

            let summaries = try await StatsQueries.groups(
                on: req.dashboardDB, limit: 10_000, filter: .all, appID: appID)
            let newGroups = summaries.count(where: { $0.firstSeen >= weekStart && $0.firstSeen < today })
            let regressed = summaries.count(where: { $0.state == "regressed" })

            digests.append(AppDigest(
                appID: appID.uuidString,
                appName: model.name,
                reportsThisWeek: reportsThisWeek,
                reportsPriorWeek: reportsPriorWeek,
                crashFreeThisWeek: Self.rate(this.sessions, this.crashes),
                crashFreePriorWeek: Self.rate(prior.sessions, prior.crashes),
                newGroups: newGroups,
                regressedGroups: regressed,
                climbers: try await climbers(
                    for: summaries, appID: appID, weekStart: weekStart, today: today, on: req.dashboardDB)
            ))
        }

        let day = Date.ISO8601FormatStyle(dateSeparator: .dash).year().month().day()
        let context = DigestContext(
            apps: digests,
            windowStart: priorStart.formatted(day),
            priorEnd: priorEnd.formatted(day),
            windowMiddle: weekStart.formatted(day),
            weekEnd: weekEnd.formatted(day),
            activeTab: "digest",
            navApps: models.map { NavApp(id: $0.id?.uuidString ?? "", name: $0.name) },
            selectedAppID: "",
            email: req.dashboardEmail,
            csrfToken: req.csrfToken()
        )
        return try await req.view.render("digest", context)
    }

    /// The top groups climbing week over week — `Trend.compare` on the two
    /// complete weeks says `.climbing` — ranked by this-week minus
    /// prior-week count. A group first seen inside the two weeks has no
    /// baseline: it's new (counted above), not climbing.
    private func climbers(
        for summaries: [StatsQueries.GroupSummary], appID: UUID, weekStart: Date, today: Date,
        on db: Database
    ) async throws -> [ClimberRow] {
        // The candidate pool is the busiest groups; a group outside the top
        // 100 by total count isn't a headline climber.
        let pool = Array(summaries.prefix(100))
        guard pool.isEmpty == false else { return [] }
        let daily = try await StatsQueries.perGroupDailyCounts(
            on: db, signatures: pool.map(\.signature), days: 15, appID: appID
        ).filter { $0.day < today }
        let bySignature = Dictionary(grouping: daily, by: \.signature)

        var rows: [ClimberRow] = []
        for summary in pool {
            let days = bySignature[summary.signature] ?? []
            let thisWeek = days.filter { $0.day >= weekStart }.reduce(0) { $0 + $1.count }
            let priorWeek = days.filter { $0.day < weekStart }.reduce(0) { $0 + $1.count }
            let trend = Trend.compare(
                recent: thisWeek, prior: priorWeek,
                hasBaseline: Trend.hasBaseline(firstSeen: summary.firstSeen, today: today)
            )
            guard trend == .climbing, thisWeek > priorWeek else { continue }
            rows.append(ClimberRow(
                signature: summary.signature,
                shortSignature: String(summary.signature.prefix(12)),
                title: "",
                thisWeek: thisWeek,
                priorWeek: priorWeek
            ))
        }
        rows.sort { ($0.thisWeek - $0.priorWeek) > ($1.thisWeek - $1.priorWeek) }
        rows = Array(rows.prefix(5))

        // Titles from each climber's sample crash, one batched fetch.
        let sampleIDs = pool.filter { summary in
            rows.contains { $0.signature == summary.signature }
        }.compactMap(\.sampleID)
        let samples = try await CrashSummary.fetch(ids: sampleIDs, on: db)
        let titleBySignature = Dictionary(
            samples.compactMap { row in row.signature.map { ($0, summary(for: row)) } },
            uniquingKeysWith: { first, _ in first }
        )
        return rows.map { row in
            ClimberRow(
                signature: row.signature,
                shortSignature: row.shortSignature,
                title: titleBySignature[row.signature] ?? row.shortSignature,
                thisWeek: row.thisWeek,
                priorWeek: row.priorWeek
            )
        }
    }

    private static func productionSums(
        _ sums: [MetricsQueries.ChannelSums]
    ) -> [UUID: (sessions: Int, crashes: Int)] {
        var byApp: [UUID: (sessions: Int, crashes: Int)] = [:]
        for row in sums where row.isTestFlight == false {
            var entry = byApp[row.appID] ?? (0, 0)
            entry.sessions += row.sessions
            entry.crashes += row.crashes
            byApp[row.appID] = entry
        }
        return byApp
    }

    private static func rate(_ sessions: Int, _ crashes: Int) -> String {
        MetricsQueries.crashFreePercent(sessions: sessions, crashes: crashes) ?? ""
    }
}
