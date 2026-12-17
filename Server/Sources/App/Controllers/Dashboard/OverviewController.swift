import DebrisModels
import Fluent
import FluentSQL
import SQLKit
import Vapor

/// The fleet overview (landing page) and the single-app overview behind the
/// nav selector's ?app=<id>.
struct OverviewController: RouteCollection, DashboardHelpers {
    func boot(routes: RoutesBuilder) throws {
        routes.get(use: overview)
    }

    /// One app-health card on the fleet overview (the app switcher): identity,
    /// production crash-free sessions, the 30-day report trend, and count
    /// tiles. Empty strings render as em dashes.
    struct AppCard: Codable {
        let id: String
        let name: String
        let bundleID: String
        /// "" when the app has no versioned reports yet (no pill).
        let latestVersion: String
        /// "pill-latest" (solid moss) normally, "pill-beta" (dashed) when the
        /// latest version is TestFlight-only; "" leaves the default grey badge for an
        /// app with no signal yet.
        let pillClass: String
        /// "latest", or "beta" for a TestFlight-only latest version — the
        /// Releases page's pill, so the two pages never disagree.
        let pillLabel: String
        /// Regressed groups in the latest release — the card's red badge.
        let regressed: Int
        /// "5,204 diagnostics, shipped 3d ago" / "registered 2026-03-03".
        let meta: String
        /// True when the app has neither sessions nor reports in the window:
        /// the card collapses to a one-line "no reports yet" instead of
        /// dashes everywhere.
        let degraded: Bool
        /// Production crash-free sessions, "" without a denominator.
        let prodRate: String
        /// "good" | "warn" | "danger" tint for the rate ("" when missing).
        let rateClass: String
        let betaRate: String
        /// "4,231 sessions" (production), "" when none.
        let sessions: String
        /// 30-day reports sparkline, toned by direction; "" = no signal.
        let spark: String
        let trend: String
        // Production count tiles (grouped for display).
        let crashes: String
        /// Crashes tile goes danger ink while the latest release regressed.
        let crashesClass: String
        let ooms: String
        let openGroups: String
    }

    struct OverviewContext: Codable {
        let cards: [AppCard]
        let page: Int
        let hasNext: Bool
        let hasPrevious: Bool
        // Fleet summary strip: weighted production session rate leads.
        let appCount: Int
        let fleetRate: String
        let fleetRateClass: String
        let totalReports: String
        let totalOpenGroups: Int
        let totalRegressed: Int
        // Fleet diagnostics-per-day chart + its climbing/steady/falling
        // headline ("Steady", "Up 6% week on week").
        let fleetChart: String
        let fleetTrend: String
        let fleetTrendCaption: String
        let activeTab: String
        let navApps: [NavApp]
        let selectedAppID: String
        let email: String
        let csrfToken: String
    }

    /// The single-app overview (nav selector → `?app=<id>`): a crash-free hero,
    /// the app's latest release, distribution waffles, and its trend. Rates come
    /// from the same channel sums as the fleet view.
    struct SingleAppOverviewContext: Codable {
        let appName: String
        let appID: String
        let prodRate: String
        /// "good" | "warn" | "danger" tint for the hero rate ("" when missing).
        let prodRateClass: String
        /// Crash-free *users*: distinct production install tokens with no
        /// crash (OOMs count separately) ÷ distinct active tokens, last 30
        /// days. Em dash until token-carrying clients report.
        let usersRate: String
        let prodSessions: String
        let betaRate: String
        let betaSessions: Int
        let totalReports: String
        let crashes: Int
        let ooms: Int
        let betaCrashes: Int
        let betaOOMs: Int
        let openGroups: Int
        let latestVersion: String
        /// The latest version is TestFlight-only: a dashed "beta" pill, and
        /// the card says why its production figures are dashes.
        let latestIsBeta: Bool
        let latestRegressed: Int
        /// The latest version's own production crash-free sessions (its
        /// termination sums, not the app-wide rate) and tint; "" without a
        /// denominator — a TestFlight-only build has none yet.
        let latestRate: String
        let latestRateClass: String
        /// "62%" device share and "shipped 3d ago" for the latest release;
        /// empty (em dash) without a token denominator / release marker.
        let latestAdoption: String
        let latestShipped: String
        let perDayChart: String
        let perDayTrend: String
        let perDayCaption: String
        /// Horizontal bars tinted per kind — crash red, hang amber, CPU
        /// ink… — matching the kind badges.
        let kindBars: String
        let osWaffle: String
        let osFullBreakdown: String
        let versionWaffle: String
        let topGroups: [GroupRow]
        let activeTab: String
        let navApps: [NavApp]
        let selectedAppID: String
        let email: String
        let csrfToken: String
    }

    @Sendable
    func overview(_ req: Request) async throws -> View {
        let navApps = try await navAppList(on: req.dashboardDB)
        // The nav selector points a chosen app at ?app=<id>: the single-app
        // overview. An unknown/malformed id falls through to the fleet view.
        if let appParam = try? req.query.get(String.self, at: "app"),
           appParam.isEmpty == false,
           let appID = UUID(uuidString: appParam),
           let app = try await AppModel.find(appID, on: req.dashboardDB) {
            return try await singleAppOverview(req, app: app, navApps: navApps)
        }

        let page = pageNumber(req)
        let apps = try await AppModel.query(on: req.dashboardDB)
            .sort(\.$name)
            .sort(\.$id)
            .range(((page - 1) * DashboardController.pageSize)..<(page * DashboardController.pageSize + 1))
            .all()
        let pageApps = apps.prefix(DashboardController.pageSize)

        // One grouped query per stat family across all apps — never a query
        // per app card. (Release markers are the exception: one query scoped
        // to the page's ≤50 apps.)
        let channelSums = try await MetricsQueries.channelSums(on: req.dashboardDB)
        let openGroups = try await StatsQueries.openGroupCounts(on: req.dashboardDB)
        let latestVersions = try await StatsQueries.latestVersions(on: req.dashboardDB)
        let regressedCounts = try await StatsQueries.regressedCounts(on: req.dashboardDB)
        // Fleet-wide, not derived from the paginated card slice — the strip
        // presents these as fleet totals.
        let totalRegressed = try await StatsQueries.regressedGroupTotal(on: req.dashboardDB)
        let perDay30 = try await StatsQueries.crashesPerDay(on: req.dashboardDB, days: 30)
        // Reports can't predate an app's registration (ingest needs its key),
        // so the earliest registration bounds the fleet's history.
        let fleetSince = try await AppModel.query(on: req.dashboardDB).sort(\.$createdOn).first()?.createdOn
        let crashCounts = try await StatsQueries.crashOOMCounts(on: req.dashboardDB)
        let reportsByApp = try await StatsQueries.countsByApp(on: req.dashboardDB)
        let dailyByApp = Dictionary(
            grouping: try await StatsQueries.perAppDailyCounts(on: req.dashboardDB), by: \.appID
        )
        let pageAppIDs = pageApps.compactMap(\.id)
        let betaLatest = try await StatsQueries.testFlightOnly(
            on: req.dashboardDB, versions: latestVersions.filter { pageAppIDs.contains($0.key) }
        )
        let markers = pageAppIDs.isEmpty ? [] : try await ReleaseMarkerModel.query(on: req.dashboardDB)
            .filter(\.$app.$id ~~ pageAppIDs).all()

        func versionKey(_ appID: UUID, _ version: String) -> String {
            "\(appID.uuidString)\u{0}\(version)"
        }
        let releaseDates = Dictionary(
            markers.map { (versionKey($0.$app.id, $0.appVersion), $0.releasedOn) },
            uniquingKeysWith: { first, _ in first }
        )
        let regressedByVersion = Dictionary(
            uniqueKeysWithValues: regressedCounts.map {
                (versionKey($0.appID, $0.appVersion), $0.count)
            }
        )
        // Per-app session and crash sums, split by channel — beta never
        // blends into a headline figure.
        var prodSessions: [UUID: (sessions: Int, crashes: Int)] = [:]
        var betaSessions: [UUID: (sessions: Int, crashes: Int)] = [:]
        for row in channelSums {
            var entry = (row.isTestFlight ? betaSessions[row.appID] : prodSessions[row.appID]) ?? (0, 0)
            entry.sessions += row.sessions
            entry.crashes += row.crashes
            if row.isTestFlight { betaSessions[row.appID] = entry }
            else { prodSessions[row.appID] = entry }
        }
        var prodCrashes: [UUID: (crashes: Int, ooms: Int)] = [:]
        for row in crashCounts where row.isTestFlight == false {
            var entry = prodCrashes[row.appID] ?? (0, 0)
            entry.crashes += row.crashes
            entry.ooms += row.ooms
            prodCrashes[row.appID] = entry
        }

        let today = Date()
        let cards = pageApps.map { model -> AppCard in
            let id = model.id
            let latest = id.flatMap { latestVersions[$0] } ?? ""
            let latestIsBeta = id.map { betaLatest.contains($0) } ?? false
            let regressed = id.flatMap { regressedByVersion[versionKey($0, latest)] } ?? 0
            let prod = id.flatMap { prodSessions[$0] }
            let prodRateValue = prod.flatMap {
                MetricsQueries.crashFreeRate(sessions: $0.sessions, crashes: $0.crashes)
            }
            let prodRate = prod.flatMap {
                MetricsQueries.crashFreePercent(sessions: $0.sessions, crashes: $0.crashes)
            } ?? ""
            let betaRate = id.flatMap { betaSessions[$0] }.flatMap {
                MetricsQueries.crashFreePercent(sessions: $0.sessions, crashes: $0.crashes)
            } ?? ""
            let sessionCount = prod?.sessions ?? 0

            let series = paddedDays(
                (id.flatMap { dailyByApp[$0] } ?? [])
                    .map { StatsQueries.DayCount(day: $0.day, count: $0.count) },
                days: 30
            ).map(\.count)
            let reports30 = series.reduce(0, +)
            let trend = Trend.direction(
                of: series, hasBaseline: Trend.hasBaseline(firstSeen: model.createdOn)
            )

            // "shipped Nd ago" needs a release marker for the latest version;
            // otherwise the card falls back to the registration date.
            let shipped = id.flatMap { releaseDates[versionKey($0, latest)] }.map { date -> String in
                let days = UTCDay.days(from: date, to: today)
                return days <= 0 ? "shipped today" : "shipped \(days)d ago"
            }
            let totalReports = id.flatMap { reportsByApp[$0] } ?? 0
            var metaParts: [String] = []
            if totalReports > 0 { metaParts.append("\(groupedCount(totalReports)) diagnostics") }
            metaParts.append(shipped ?? "registered \(dayString(model.createdOn))")

            let counts = id.flatMap { prodCrashes[$0] }
            return AppCard(
                id: id?.uuidString ?? "",
                name: model.name,
                bundleID: model.bundleID,
                latestVersion: latest,
                pillClass: prodRate.isEmpty && reports30 == 0
                    ? "" : (latestIsBeta ? "pill-beta" : "pill-latest"),
                pillLabel: latestIsBeta ? "beta" : "latest",
                regressed: regressed,
                meta: metaParts.joined(separator: ", "),
                degraded: prodRate.isEmpty && reports30 == 0,
                prodRate: prodRate,
                rateClass: rateClass(prodRateValue),
                betaRate: betaRate,
                sessions: sessionCount > 0 ? "\(groupedCount(sessionCount)) sessions" : "",
                spark: SVGChart.sparkline(series, pixel: 4, tone: trend.rawValue),
                trend: trend.rawValue,
                crashes: groupedCount(counts?.crashes ?? 0),
                crashesClass: regressed > 0 ? "danger" : "",
                ooms: groupedCount(counts?.ooms ?? 0),
                openGroups: groupedCount(id.flatMap { openGroups[$0] } ?? 0)
            )
        }

        // Fleet crash-free sessions, weighted: production session sums across
        // every app. Em dash until metric-carrying clients report — never a
        // fabricated number.
        var fleetSessions = 0, fleetCrashes = 0
        for row in channelSums where row.isTestFlight == false {
            fleetSessions += row.sessions
            fleetCrashes += row.crashes
        }
        let fleetRateValue = MetricsQueries.crashFreeRate(sessions: fleetSessions, crashes: fleetCrashes)

        let paddedBars = paddedDays(perDay30, days: 30)
        let recentSeries = paddedBars.map(\.count)
        let headline = trendHeadline(
            padded30: recentSeries, hasBaseline: Trend.hasBaseline(firstSeen: fleetSince)
        )

        let context = OverviewContext(
            cards: cards,
            page: page,
            hasNext: apps.count > DashboardController.pageSize,
            hasPrevious: page > 1,
            appCount: navApps.count,
            fleetRate: MetricsQueries.crashFreePercent(
                sessions: fleetSessions, crashes: fleetCrashes) ?? "",
            fleetRateClass: rateClass(fleetRateValue),
            totalReports: groupedCount(recentSeries.reduce(0, +)),
            totalOpenGroups: openGroups.values.reduce(0, +),
            totalRegressed: totalRegressed,
            fleetChart: SVGChart.fragments(paddedBars),
            fleetTrend: headline.word,
            fleetTrendCaption: headline.caption,
            activeTab: "overview",
            navApps: navApps,
            selectedAppID: "",
            email: req.dashboardEmail,
            csrfToken: req.csrfToken()
        )
        return try await req.view.render("dashboard", context)
    }

    /// The trend word plus its caption ("Up 6% week on week") for a 30-day
    /// padded daily series ending today. The 30-day total isn't repeated: the
    /// ledger above the chart already shows it. The word is
    /// `Trend.direction`'s — the last 7 complete days against the 7 before,
    /// the same rule as every app card and group row on the page — so a
    /// headline can't say climbing while every app below says steady.
    func trendHeadline(padded30: [Int], hasBaseline: Bool) -> (word: String, caption: String) {
        let complete = padded30.dropLast()
        let recent = complete.suffix(7).reduce(0, +)
        let prior = complete.dropLast(7).suffix(7).reduce(0, +)
        let word = Trend.direction(of: padded30, hasBaseline: hasBaseline).rawValue
        let caption: String
        if hasBaseline == false {
            caption = "Under two weeks of history to compare"
        } else if prior > 0 {
            let ratio = Double(recent) / Double(prior)
            let delta = Int((ratio - 1) * 100)
            if ratio >= 3 { caption = "About \(Int(ratio.rounded()))× the week before" }
            else if delta > 0 { caption = "Up \(delta)% week on week" }
            else if delta < 0 { caption = "Down \(-delta)% week on week" }
            else { caption = "Level week on week" }
        } else if recent > 0 {
            caption = "After a week with none"
        } else {
            caption = "None in the last two weeks"
        }
        return (word, caption)
    }

    /// Builds the single-app overview. Reuses the fleet aggregates scoped to one
    /// app; the distribution waffles and trend use the app-filtered queries.
    private func singleAppOverview(
        _ req: Request, app: AppModel, navApps: [NavApp]
    ) async throws -> View {
        guard let appID = app.id else { throw Abort(.notFound) }

        let channelSums = try await MetricsQueries.channelSums(on: req.dashboardDB)
        let crashCounts = try await StatsQueries.crashOOMCounts(on: req.dashboardDB)
        let openGroups = try await StatsQueries.openGroupCounts(on: req.dashboardDB)
        let latestVersions = try await StatsQueries.latestVersions(on: req.dashboardDB)
        let regressedCounts = try await StatsQueries.regressedCounts(on: req.dashboardDB)
        let reportsByApp = try await StatsQueries.countsByApp(on: req.dashboardDB)

        let perDay30 = try await StatsQueries.crashesPerDay(on: req.dashboardDB, days: 30, appID: appID)
        let byKind = try await StatsQueries.countsByKind(on: req.dashboardDB, appID: appID)
        let osMajor = try await StatsQueries.osVersionCounts(on: req.dashboardDB, appID: appID, major: true)
        let osFull = try await StatsQueries.osVersionCounts(on: req.dashboardDB, appID: appID, major: false, limit: nil)
        let byVersion = try await StatsQueries.countsByVersion(on: req.dashboardDB, appID: appID)
        let groupSummaries = try await StatsQueries.groups(on: req.dashboardDB, limit: 10, appID: appID)

        func rate(sessions: Int, crashes: Int) -> String {
            MetricsQueries.crashFreePercent(sessions: sessions, crashes: crashes) ?? ""
        }
        // Session-metric sums (termination counts), distinct from the
        // crash-report counts below.
        var prodSessions = 0, prodSessionCrashes = 0, betaSessions = 0, betaSessionCrashes = 0
        for row in channelSums where row.appID == appID {
            if row.isTestFlight { betaSessions += row.sessions; betaSessionCrashes += row.crashes }
            else { prodSessions += row.sessions; prodSessionCrashes += row.crashes }
        }
        var crashes = 0, ooms = 0, betaCrashes = 0, betaOOMs = 0
        for row in crashCounts where row.appID == appID {
            if row.isTestFlight { betaCrashes += row.crashes; betaOOMs += row.ooms }
            else { crashes += row.crashes; ooms += row.ooms }
        }

        // Crash-free users from distinct install tokens; em dash without an
        // active-device denominator (pre-token or metrics-less clients).
        let userCounts = try await StatsQueries.userCounts(on: req.dashboardDB)[appID]
        let usersRate = userCounts.flatMap {
            MetricsQueries.crashFreePercent(sessions: $0.active, crashes: $0.crashed)
        } ?? ""

        let latestVersion = latestVersions[appID] ?? ""
        let latestIsBeta = latestVersion.isEmpty ? false : try await StatsQueries.testFlightOnly(
            on: req.dashboardDB, versions: [appID: latestVersion]
        ).contains(appID)
        let latestRegressed = regressedCounts.first {
            $0.appID == appID && $0.appVersion == latestVersion
        }?.count ?? 0
        let latestSums = latestVersion.isEmpty ? nil : try await MetricsQueries.terminationSums(
            on: req.dashboardDB, appID: appID, version: latestVersion
        )
        let adoption = try await StatsQueries.versionAdoption(on: req.dashboardDB, appID: appID)
        let latestShipped = try await ReleaseMarkers.dates(appID: appID, on: req.dashboardDB)[latestVersion]
            .map { releasedOn -> String in
                let days = UTCDay.days(from: releasedOn, to: Date())
                return days <= 0 ? "shipped today" : "shipped \(days)d ago"
            } ?? ""

        func bars(_ counts: [StatsQueries.LabelCount]) -> [SVGChart.Bar] {
            counts.map { .init(label: $0.label, count: $0.count) }
        }
        let paddedBars = paddedDays(perDay30, days: 30)
        let headline = trendHeadline(
            padded30: paddedBars.map(\.count),
            hasBaseline: Trend.hasBaseline(firstSeen: app.createdOn)
        )

        let context = SingleAppOverviewContext(
            appName: app.name,
            appID: appID.uuidString,
            prodRate: rate(sessions: prodSessions, crashes: prodSessionCrashes),
            prodRateClass: rateClass(
                MetricsQueries.crashFreeRate(sessions: prodSessions, crashes: prodSessionCrashes)
            ),
            usersRate: usersRate,
            prodSessions: groupedCount(prodSessions),
            betaRate: rate(sessions: betaSessions, crashes: betaSessionCrashes),
            betaSessions: betaSessions,
            totalReports: groupedCount(reportsByApp[appID] ?? 0),
            crashes: crashes,
            ooms: ooms,
            betaCrashes: betaCrashes,
            betaOOMs: betaOOMs,
            openGroups: openGroups[appID] ?? 0,
            latestVersion: latestVersion,
            latestIsBeta: latestIsBeta,
            latestRegressed: latestRegressed,
            latestRate: latestSums.map { rate(sessions: $0.sessions, crashes: $0.crashes) } ?? "",
            latestRateClass: rateClass(latestSums.flatMap {
                MetricsQueries.crashFreeRate(sessions: $0.sessions, crashes: $0.crashes)
            }),
            latestAdoption: adoptionShare(adoption, version: latestVersion),
            latestShipped: latestShipped,
            perDayChart: SVGChart.fragments(paddedBars),
            perDayTrend: headline.word,
            perDayCaption: headline.caption,
            kindBars: SVGChart.rows(byKind.map {
                .init(
                    label: DiagnosticKind.displayName(for: $0.label), count: $0.count,
                    barClass: "kind-\($0.label)"
                )
            }),
            osWaffle: SVGChart.waffle(
                bars(osMajor),
                total: groupedCount(osMajor.reduce(0) { $0 + $1.count })
            ),
            osFullBreakdown: SVGChart.rows(bars(osFull)),
            versionWaffle: SVGChart.waffle(
                bars(byVersion),
                total: groupedCount(byVersion.reduce(0) { $0 + $1.count })
            ),
            topGroups: try await groupRows(groupSummaries, on: req.dashboardDB, appID: appID),
            activeTab: "overview",
            navApps: navApps,
            selectedAppID: appID.uuidString,
            email: req.dashboardEmail,
            csrfToken: req.csrfToken()
        )
        return try await req.view.render("dashboard-app", context)
    }
}
