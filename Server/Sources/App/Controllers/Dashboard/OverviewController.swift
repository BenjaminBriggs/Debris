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

    /// One app's 30-day health line: crash-free rates, session counts, and
    /// crash/OOM counts split by channel (beta and production never blend),
    /// plus a daily-trend sparkline. Empty rate strings render as an em dash
    /// with a quiet caption.
    struct AppHealthRow: Codable {
        let id: String
        let name: String
        let prodRate: String
        let prodSessions: Int
        let betaRate: String
        let betaSessions: Int
        let crashes: Int
        let ooms: Int
        let betaCrashes: Int
        let betaOOMs: Int
        let openGroups: Int
        let trendSpark: String
        let trend: String
    }

    /// The latest version (by last-seen) of one app, with that version's own
    /// 30-day figures. Rates are per-version metric sums — attribution is
    /// approximate, as on the metrics page.
    struct LatestReleaseRow: Codable {
        let appID: String
        let appName: String
        let version: String
        let prodRate: String
        let betaRate: String
        let crashes: Int
        let ooms: Int
        let betaCrashes: Int
        let betaOOMs: Int
        let regressed: Int
    }

    struct OverviewContext: Codable {
        let appRows: [AppHealthRow]
        let releaseRows: [LatestReleaseRow]
        let page: Int
        let hasNext: Bool
        let hasPrevious: Bool
        let perDayChart: String
        let topGroups: [GroupRow]
        // Fleet summary strip. `fleetRate` is production-only (beta never blends
        // into a headline); em dash when there is no production denominator.
        let appCount: Int
        let fleetRate: String
        let crashFreeUsers: String
        let totalReports: Int
        let totalOpenGroups: Int
        let totalRegressed: Int
        // Fleet distributions + trend for the rich overview (matches the design).
        // OS is split: a major-version donut (the decision-driving view) plus a
        // separate full-version breakdown.
        let osDonut: String
        let osFullBreakdown: String
        let versionDonut: String
        let reportsTrend: String
        let activeTab: String
        let navApps: [NavApp]
        let selectedAppID: String
        let email: String
        let csrfToken: String
    }

    /// The single-app overview (nav selector → `?app=<id>`): a crash-free hero,
    /// the app's latest release, distribution donuts, and its trend. Rates come
    /// from the same channel sums as the fleet view.
    struct SingleAppOverviewContext: Codable {
        let appName: String
        let appID: String
        let prodRate: String
        /// Crash-free *users*: distinct production install tokens with no
        /// crash/OOM ÷ distinct active tokens, last 30 days. Em dash until
        /// token-carrying clients report.
        let usersRate: String
        let prodSessions: Int
        let betaRate: String
        let betaSessions: Int
        let totalReports: Int
        let crashes: Int
        let ooms: Int
        let betaCrashes: Int
        let betaOOMs: Int
        let openGroups: Int
        let latestVersion: String
        let latestRegressed: Int
        /// "62%" device share and "shipped 3d ago" for the latest release;
        /// empty (em dash) without a token denominator / release marker.
        let latestAdoption: String
        let latestShipped: String
        let perDayChart: String
        let kindDonut: String
        let osDonut: String
        let osFullBreakdown: String
        let versionDonut: String
        let topGroups: [GroupRow]
        let activeTab: String
        let navApps: [NavApp]
        let selectedAppID: String
        let email: String
        let csrfToken: String
    }

    @Sendable
    func overview(_ req: Request) async throws -> View {
        let navApps = try await navAppList(on: req.db)
        // The nav selector points a chosen app at ?app=<id>: the single-app
        // overview. An unknown/malformed id falls through to the fleet view.
        if let appParam = try? req.query.get(String.self, at: "app"),
           appParam.isEmpty == false,
           let appID = UUID(uuidString: appParam),
           let app = try await AppModel.find(appID, on: req.db) {
            return try await singleAppOverview(req, app: app, navApps: navApps)
        }

        let page = pageNumber(req)
        let apps = try await AppModel.query(on: req.db)
            .sort(\.$name)
            .sort(\.$id)
            .range(((page - 1) * DashboardController.pageSize)..<(page * DashboardController.pageSize + 1))
            .all()
        let pageApps = apps.prefix(DashboardController.pageSize)

        // One grouped query per stat family across all apps (countsByApp
        // pattern) — never a query per app row.
        let channelSums = try await MetricsQueries.channelSums(on: req.db)
        let crashCounts = try await StatsQueries.crashOOMCounts(on: req.db)
        let openGroups = try await StatsQueries.openGroupCounts(on: req.db)
        let latestVersions = try await StatsQueries.latestVersions(on: req.db)
        let regressedCounts = try await StatsQueries.regressedCounts(on: req.db)
        // Fleet-wide, not derived from the paginated app slice or latest
        // versions only — the hero presents it as a fleet total.
        let totalRegressed = try await StatsQueries.regressedGroupTotal(on: req.db)
        let perDay = try await StatsQueries.crashesPerDay(on: req.db)
        let perAppDays = try await StatsQueries.perAppDailyCounts(on: req.db)
        let groupSummaries = try await StatsQueries.groups(on: req.db, limit: 10)
        // Fleet-wide distributions for the overview's OS / App version.
        let osMajor = try await StatsQueries.osVersionCounts(on: req.db, major: true)
        let osFull = try await StatsQueries.osVersionCounts(on: req.db, major: false, limit: nil)
        let byAppVersion = try await StatsQueries.countsByColumn(on: req.db, column: "app_version")

        struct Channel {
            var normal = 0
            var abnormal = 0
            var sessions: Int { normal + abnormal }
            var rate: String {
                MetricsQueries.crashFreeRate(normal: normal, abnormal: abnormal)
                    .map { String(format: "%.2f%%", $0 * 100) } ?? ""
            }
        }
        struct Aggregate {
            var production = Channel()
            var testFlight = Channel()
            var crashes = 0
            var ooms = 0
            var betaCrashes = 0
            var betaOOMs = 0
        }
        func versionKey(_ appID: UUID, _ version: String) -> String {
            "\(appID.uuidString)\u{0}\(version)"
        }

        var byApp: [UUID: Aggregate] = [:]
        var byVersion: [String: Aggregate] = [:]
        for row in channelSums {
            func add(_ aggregate: inout Aggregate) {
                if row.isTestFlight {
                    aggregate.testFlight.normal += row.normal
                    aggregate.testFlight.abnormal += row.abnormal
                } else {
                    aggregate.production.normal += row.normal
                    aggregate.production.abnormal += row.abnormal
                }
            }
            add(&byApp[row.appID, default: Aggregate()])
            // A version-less metric report counts toward the app, no version.
            if let version = row.appVersion {
                add(&byVersion[versionKey(row.appID, version), default: Aggregate()])
            }
        }
        for row in crashCounts {
            // Beta counts stay out of the headline columns, so TestFlight
            // noise never reads as a production regression.
            func add(_ aggregate: inout Aggregate) {
                if row.isTestFlight {
                    aggregate.betaCrashes += row.crashes
                    aggregate.betaOOMs += row.ooms
                } else {
                    aggregate.crashes += row.crashes
                    aggregate.ooms += row.ooms
                }
            }
            add(&byApp[row.appID, default: Aggregate()])
            add(&byVersion[versionKey(row.appID, row.appVersion), default: Aggregate()])
        }
        let regressedByVersion = Dictionary(
            uniqueKeysWithValues: regressedCounts.map {
                (versionKey($0.appID, $0.appVersion), $0.count)
            }
        )
        let daysByApp = Dictionary(grouping: perAppDays, by: \.appID)

        let appRows = pageApps.map { model -> AppHealthRow in
            let aggregate = model.id.flatMap { byApp[$0] } ?? Aggregate()
            let series = paddedDays(
                (model.id.flatMap { daysByApp[$0] } ?? [])
                    .map { StatsQueries.DayCount(day: $0.day, count: $0.count) },
                days: 30
            ).map(\.count)
            return AppHealthRow(
                id: model.id?.uuidString ?? "",
                name: model.name,
                prodRate: aggregate.production.rate,
                prodSessions: aggregate.production.sessions,
                betaRate: aggregate.testFlight.rate,
                betaSessions: aggregate.testFlight.sessions,
                crashes: aggregate.crashes,
                ooms: aggregate.ooms,
                betaCrashes: aggregate.betaCrashes,
                betaOOMs: aggregate.betaOOMs,
                openGroups: model.id.flatMap { openGroups[$0] } ?? 0,
                trendSpark: SVGChart.sparkline(series),
                trend: Trend.direction(of: series).rawValue
            )
        }
        let releaseRows = pageApps.compactMap { model -> LatestReleaseRow? in
            guard let id = model.id, let version = latestVersions[id] else { return nil }
            let key = versionKey(id, version)
            let aggregate = byVersion[key] ?? Aggregate()
            return LatestReleaseRow(
                appID: id.uuidString,
                appName: model.name,
                version: version,
                prodRate: aggregate.production.rate,
                betaRate: aggregate.testFlight.rate,
                crashes: aggregate.crashes,
                ooms: aggregate.ooms,
                betaCrashes: aggregate.betaCrashes,
                betaOOMs: aggregate.betaOOMs,
                regressed: regressedByVersion[key] ?? 0
            )
        }

        // Fleet totals for the summary strip. The rate blends production only,
        // across every app's channel sums — beta stays out of the headline.
        var fleetProdNormal = 0, fleetProdAbnormal = 0
        for aggregate in byApp.values {
            fleetProdNormal += aggregate.production.normal
            fleetProdAbnormal += aggregate.production.abnormal
        }
        let fleetRate = MetricsQueries.crashFreeRate(normal: fleetProdNormal, abnormal: fleetProdAbnormal)
            .map { String(format: "%.2f%%", $0 * 100) } ?? ""

        // Fleet crash-free users: distinct production install tokens with no
        // crash/OOM ÷ active tokens. Em dash until pre-token clients report.
        // Same min(crashed, active) clamp per app as the single-app path: a
        // device that crash-reports without ever sending metrics must not
        // push the fleet figure negative — the rule demands an em dash or a
        // true rate, never a fabricated number.
        let userCounts = try await StatsQueries.userCounts(on: req.db)
        var fleetActive = 0, fleetCrashed = 0
        for counts in userCounts.values {
            fleetActive += counts.active
            fleetCrashed += min(counts.crashed, counts.active)
        }
        let crashFreeUsers = fleetActive > 0
            ? String(format: "%.2f%%", Double(fleetActive - fleetCrashed) / Double(fleetActive) * 100)
            : ""

        let context = OverviewContext(
            appRows: appRows,
            releaseRows: releaseRows,
            page: page,
            hasNext: apps.count > DashboardController.pageSize,
            hasPrevious: page > 1,
            perDayChart: SVGChart.area(paddedDays(perDay, days: 30).map(\.count), id: "fleet"),
            topGroups: try await groupRows(groupSummaries, on: req.db),
            appCount: navApps.count,
            fleetRate: fleetRate,
            crashFreeUsers: crashFreeUsers,
            totalReports: perDay.reduce(0) { $0 + $1.count },
            totalOpenGroups: openGroups.values.reduce(0, +),
            totalRegressed: totalRegressed,
            osDonut: SVGChart.donut(osMajor.map { .init(label: $0.label, count: $0.count) }),
            osFullBreakdown: SVGChart.rows(osFull.map { .init(label: $0.label, count: $0.count) }),
            versionDonut: SVGChart.donut(byAppVersion.map { .init(label: $0.label, count: $0.count) }),
            reportsTrend: Trend.direction(of: paddedDays(perDay, days: 30).map(\.count)).rawValue,
            activeTab: "overview",
            navApps: navApps,
            selectedAppID: "",
            email: req.dashboardEmail,
            csrfToken: req.csrfToken()
        )
        return try await req.view.render("dashboard", context)
    }

    /// Builds the single-app overview. Reuses the fleet aggregates scoped to one
    /// app; the distribution donuts and trend use the app-filtered queries.
    private func singleAppOverview(
        _ req: Request, app: AppModel, navApps: [NavApp]
    ) async throws -> View {
        guard let appID = app.id else { throw Abort(.notFound) }

        let channelSums = try await MetricsQueries.channelSums(on: req.db)
        let crashCounts = try await StatsQueries.crashOOMCounts(on: req.db)
        let openGroups = try await StatsQueries.openGroupCounts(on: req.db)
        let latestVersions = try await StatsQueries.latestVersions(on: req.db)
        let regressedCounts = try await StatsQueries.regressedCounts(on: req.db)
        let reportsByApp = try await StatsQueries.countsByApp(on: req.db)

        let perDay = try await StatsQueries.crashesPerDay(on: req.db, appID: appID)
        let byKind = try await StatsQueries.countsByKind(on: req.db, appID: appID)
        let osMajor = try await StatsQueries.osVersionCounts(on: req.db, appID: appID, major: true)
        let osFull = try await StatsQueries.osVersionCounts(on: req.db, appID: appID, major: false, limit: nil)
        let byVersion = try await StatsQueries.countsByColumn(on: req.db, column: "app_version", appID: appID)
        let groupSummaries = try await StatsQueries.groups(on: req.db, limit: 10, appID: appID)

        func rate(normal: Int, abnormal: Int) -> String {
            MetricsQueries.crashFreeRate(normal: normal, abnormal: abnormal)
                .map { String(format: "%.2f%%", $0 * 100) } ?? ""
        }
        var prodNormal = 0, prodAbnormal = 0, betaNormal = 0, betaAbnormal = 0
        for row in channelSums where row.appID == appID {
            if row.isTestFlight { betaNormal += row.normal; betaAbnormal += row.abnormal }
            else { prodNormal += row.normal; prodAbnormal += row.abnormal }
        }
        var crashes = 0, ooms = 0, betaCrashes = 0, betaOOMs = 0
        for row in crashCounts where row.appID == appID {
            if row.isTestFlight { betaCrashes += row.crashes; betaOOMs += row.ooms }
            else { crashes += row.crashes; ooms += row.ooms }
        }

        // Crash-free users from distinct install tokens; em dash without an
        // active-device denominator (pre-token clients).
        let userCounts = try await StatsQueries.userCounts(on: req.db)[appID]
        let usersRate = userCounts.flatMap { counts -> String? in
            guard counts.active > 0 else { return nil }
            let fraction = 1 - Double(min(counts.crashed, counts.active)) / Double(counts.active)
            return String(format: "%.2f%%", fraction * 100)
        } ?? ""

        let latestVersion = latestVersions[appID] ?? ""
        let latestRegressed = regressedCounts.first {
            $0.appID == appID && $0.appVersion == latestVersion
        }?.count ?? 0
        let adoption = try await StatsQueries.versionAdoption(on: req.db, appID: appID)
        let latestShipped = try await ReleaseMarkers.dates(appID: appID, on: req.db)[latestVersion]
            .map { releasedOn -> String in
                let days = Calendar(identifier: .gregorian)
                    .dateComponents([.day], from: releasedOn, to: Date()).day ?? 0
                return days <= 0 ? "shipped today" : "shipped \(days)d ago"
            } ?? ""

        func bars(_ counts: [StatsQueries.LabelCount]) -> [SVGChart.Bar] {
            counts.map { .init(label: $0.label, count: $0.count) }
        }

        let context = SingleAppOverviewContext(
            appName: app.name,
            appID: appID.uuidString,
            prodRate: rate(normal: prodNormal, abnormal: prodAbnormal),
            usersRate: usersRate,
            prodSessions: prodNormal + prodAbnormal,
            betaRate: rate(normal: betaNormal, abnormal: betaAbnormal),
            betaSessions: betaNormal + betaAbnormal,
            totalReports: reportsByApp[appID] ?? 0,
            crashes: crashes,
            ooms: ooms,
            betaCrashes: betaCrashes,
            betaOOMs: betaOOMs,
            openGroups: openGroups[appID] ?? 0,
            latestVersion: latestVersion,
            latestRegressed: latestRegressed,
            latestAdoption: adoptionShare(adoption, version: latestVersion),
            latestShipped: latestShipped,
            perDayChart: SVGChart.area(paddedDays(perDay, days: 30).map(\.count), id: appID.uuidString),
            kindDonut: SVGChart.donut(bars(byKind)),
            osDonut: SVGChart.donut(bars(osMajor)),
            osFullBreakdown: SVGChart.rows(bars(osFull)),
            versionDonut: SVGChart.donut(bars(byVersion)),
            topGroups: try await groupRows(groupSummaries, on: req.db, appID: appID),
            activeTab: "overview",
            navApps: navApps,
            selectedAppID: appID.uuidString,
            email: req.dashboardEmail,
            csrfToken: req.csrfToken()
        )
        return try await req.view.render("dashboard-app", context)
    }
}
