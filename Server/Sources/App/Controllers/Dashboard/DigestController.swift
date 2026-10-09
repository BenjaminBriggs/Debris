import DebrisModels
import Fluent
import FluentSQL
import SQLKit
import Vapor

/// "What changed since last Monday" without eyeballing sparklines: the last
/// 7 days against the prior 7, per app — report counts, crash-free delta,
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
        /// First day of the prior window (today − 13).
        let windowStart: String
        /// Last day of the prior window (today − 7).
        let priorEnd: String
        /// First day of this week (today − 6).
        let windowMiddle: String
        let today: String
        let activeTab: String
        let navApps: [NavApp]
        let selectedAppID: String
        let email: String
        let csrfToken: String
    }

    @Sendable
    func digest(_ req: Request) async throws -> View {
        let models = try await AppModel.query(on: req.db).sort(\.$name).all()
        // Two 7-day windows ending today: this week is today−6…today, the
        // prior week today−13…today−7 — exactly the days `received_on >
        // CURRENT_DATE − 7` and `− 14` cover, so report counts, new groups,
        // climbers and the channel-sum rates all compare the same weeks.
        let today = UTCDay.today()
        let weekStart = UTCDay.adding(days: -6, to: today)
        let priorStart = UTCDay.adding(days: -13, to: today)
        let priorEnd = UTCDay.adding(days: -7, to: today)

        // Additive channel sums: prior week = trailing 14 − trailing 7.
        let sums7 = Self.productionSums(try await MetricsQueries.channelSums(on: req.db, days: 7))
        let sums14 = Self.productionSums(try await MetricsQueries.channelSums(on: req.db, days: 14))

        var digests: [AppDigest] = []
        for model in models {
            guard let appID = model.id else { continue }

            let perDay = try await StatsQueries.crashesPerDay(on: req.db, days: 14, appID: appID)
            let reportsThisWeek = perDay.filter { $0.day >= weekStart }.reduce(0) { $0 + $1.count }
            let reportsPriorWeek = perDay.filter { $0.day < weekStart }.reduce(0) { $0 + $1.count }

            let this = sums7[appID] ?? (sessions: 0, crashes: 0)
            let both = sums14[appID] ?? (sessions: 0, crashes: 0)
            let prior = (sessions: both.sessions - this.sessions, crashes: both.crashes - this.crashes)

            let summaries = try await StatsQueries.groups(
                on: req.db, limit: 10_000, filter: .all, appID: appID)
            let newGroups = summaries.count(where: { $0.firstSeen >= weekStart })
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
                climbers: try await climbers(for: summaries, appID: appID, weekStart: weekStart, on: req.db)
            ))
        }

        let day = Date.ISO8601FormatStyle(dateSeparator: .dash).year().month().day()
        let context = DigestContext(
            apps: digests,
            windowStart: priorStart.formatted(day),
            priorEnd: priorEnd.formatted(day),
            windowMiddle: weekStart.formatted(day),
            today: today.formatted(day),
            activeTab: "digest",
            navApps: models.map { NavApp(id: $0.id?.uuidString ?? "", name: $0.name) },
            selectedAppID: "",
            email: req.dashboardEmail,
            csrfToken: req.csrfToken()
        )
        return try await req.view.render("digest", context)
    }

    /// The top groups climbing week over week: 14-day series says
    /// `Trend.climbing`, ranked by this-week minus prior-week count.
    private func climbers(
        for summaries: [StatsQueries.GroupSummary], appID: UUID, weekStart: Date, on db: Database
    ) async throws -> [ClimberRow] {
        // The candidate pool is the busiest groups; a group outside the top
        // 100 by total count isn't a headline climber.
        let pool = Array(summaries.prefix(100))
        guard pool.isEmpty == false else { return [] }
        let daily = try await StatsQueries.perGroupDailyCounts(
            on: db, signatures: pool.map(\.signature), days: 14, appID: appID)
        let bySignature = Dictionary(grouping: daily, by: \.signature)

        var rows: [ClimberRow] = []
        for summary in pool {
            let days = bySignature[summary.signature] ?? []
            let series = paddedDays(
                days.map { StatsQueries.DayCount(day: $0.day, count: $0.count) }, days: 14
            ).map(\.count)
            guard Trend.direction(of: series) == .climbing else { continue }
            let thisWeek = days.filter { $0.day >= weekStart }.reduce(0) { $0 + $1.count }
            let priorWeek = days.filter { $0.day < weekStart }.reduce(0) { $0 + $1.count }
            guard thisWeek > priorWeek else { continue }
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
        }.map(\.sampleID)
        let samples = sampleIDs.isEmpty
            ? []
            : try await CrashReportModel.query(on: db).filter(\.$id ~~ sampleIDs).all()
        let titleBySignature = Dictionary(
            uniqueKeysWithValues: samples.compactMap { model in
                model.signature.map { ($0, summary(for: model)) }
            }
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
        MetricsQueries.crashFreeRate(sessions: sessions, crashes: crashes)
            .map { String(format: "%.2f%%", $0 * 100) } ?? ""
    }
}
