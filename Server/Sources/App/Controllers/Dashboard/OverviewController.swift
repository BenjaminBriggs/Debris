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

    /// One app card on the switcher grid: the very top-level stats plus a
    /// latest-release traffic light. Empty strings render as em dashes.
    struct AppCard: Codable {
        let id: String
        let name: String
        /// Crash-free users, min(crashed, active)-clamped; "" without a
        /// token denominator yet.
        let crashFreeUsers: String
        let openGroups: Int
        /// "" when the app has no versioned reports yet.
        let latestVersion: String
        /// Traffic light class: "good" | "warn" | "danger" | "none" (grey).
        let health: String
        /// Short caption next to the light ("99.72% · no regressions").
        let healthCaption: String
    }

    struct OverviewContext: Codable {
        let cards: [AppCard]
        let page: Int
        let hasNext: Bool
        let hasPrevious: Bool
        // Fleet summary strip: crash-free users leads (production, clamped).
        let appCount: Int
        let crashFreeUsers: String
        let totalReports: Int
        let totalOpenGroups: Int
        let totalRegressed: Int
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

        // One grouped query per stat family across all apps — never a query
        // per app card.
        let channelSums = try await MetricsQueries.channelSums(on: req.db)
        let openGroups = try await StatsQueries.openGroupCounts(on: req.db)
        let latestVersions = try await StatsQueries.latestVersions(on: req.db)
        let regressedCounts = try await StatsQueries.regressedCounts(on: req.db)
        // Fleet-wide, not derived from the paginated card slice — the strip
        // presents these as fleet totals.
        let totalRegressed = try await StatsQueries.regressedGroupTotal(on: req.db)
        let perDay = try await StatsQueries.crashesPerDay(on: req.db)
        let userCounts = try await StatsQueries.userCounts(on: req.db)

        // Production sums per (app, version) feed the latest-release traffic
        // light; beta never blends into a health signal.
        func versionKey(_ appID: UUID, _ version: String) -> String {
            "\(appID.uuidString)\u{0}\(version)"
        }
        var productionByVersion: [String: (normal: Int, abnormal: Int)] = [:]
        for row in channelSums where row.isTestFlight == false {
            guard let version = row.appVersion else { continue }
            let key = versionKey(row.appID, version)
            var entry = productionByVersion[key] ?? (0, 0)
            entry.normal += row.normal
            entry.abnormal += row.abnormal
            productionByVersion[key] = entry
        }
        let regressedByVersion = Dictionary(
            uniqueKeysWithValues: regressedCounts.map {
                (versionKey($0.appID, $0.appVersion), $0.count)
            }
        )

        let cards = pageApps.map { model -> AppCard in
            let id = model.id
            // Crash-free users with the min(crashed, active) clamp — a
            // crash-only device never fabricates a negative figure.
            let crashFreeUsers = id.flatMap { userCounts[$0] }.flatMap { counts -> String? in
                guard counts.active > 0 else { return nil }
                let fraction = 1 - Double(min(counts.crashed, counts.active)) / Double(counts.active)
                return String(format: "%.2f%%", fraction * 100)
            } ?? ""

            // Traffic light: red on any regressed group or a rate below 98%;
            // green needs ≥99.5% with no regressions; a release seen without
            // a production rate yet is amber; no data at all is grey.
            let latest = id.flatMap { latestVersions[$0] }
            let health: String
            let caption: String
            if let id, let latest {
                let key = versionKey(id, latest)
                let regressed = regressedByVersion[key] ?? 0
                let rate = productionByVersion[key].flatMap {
                    MetricsQueries.crashFreeRate(normal: $0.normal, abnormal: $0.abnormal)
                }
                if regressed > 0 {
                    health = "danger"
                    caption = "regressed (\(regressed))"
                } else if let rate {
                    let percent = String(format: "%.2f%%", rate * 100)
                    if rate >= 0.995 {
                        health = "good"
                        caption = "\(percent) · no regressions"
                    } else if rate >= 0.98 {
                        health = "warn"
                        caption = percent
                    } else {
                        health = "danger"
                        caption = percent
                    }
                } else {
                    health = "warn"
                    caption = "no production rate yet"
                }
            } else {
                health = "none"
                caption = "no data yet"
            }
            return AppCard(
                id: id?.uuidString ?? "",
                name: model.name,
                crashFreeUsers: crashFreeUsers,
                openGroups: id.flatMap { openGroups[$0] } ?? 0,
                latestVersion: latest ?? "",
                health: health,
                healthCaption: caption
            )
        }

        // Fleet crash-free users: distinct production install tokens with no
        // crash/OOM ÷ active tokens, min(crashed, active)-clamped per app
        // like the single-app path. Em dash until token-carrying clients
        // report — never a fabricated number.
        var fleetActive = 0, fleetCrashed = 0
        for counts in userCounts.values {
            fleetActive += counts.active
            fleetCrashed += min(counts.crashed, counts.active)
        }
        let crashFreeUsers = fleetActive > 0
            ? String(format: "%.2f%%", Double(fleetActive - fleetCrashed) / Double(fleetActive) * 100)
            : ""

        let context = OverviewContext(
            cards: cards,
            page: page,
            hasNext: apps.count > DashboardController.pageSize,
            hasPrevious: page > 1,
            appCount: navApps.count,
            crashFreeUsers: crashFreeUsers,
            totalReports: perDay.reduce(0) { $0 + $1.count },
            totalOpenGroups: openGroups.values.reduce(0, +),
            totalRegressed: totalRegressed,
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
