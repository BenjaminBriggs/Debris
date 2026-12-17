import DebrisModels
import Fluent
import FluentSQL
import SQLKit
import Vapor

/// Per-app screens reached from an app: the versions table (with release
/// dates) and the metrics page, plus the nav's app-agnostic /versions
/// redirect.
struct VersionsController: RouteCollection, DashboardHelpers {
    func boot(routes: RoutesBuilder) throws {
        routes.get("apps", ":id", "versions", use: appVersions)
        routes.post("apps", ":id", "release-date", use: setReleaseDate)
        routes.get("apps", ":id", "metrics", use: appMetrics)
        routes.get("versions", use: versionsRedirect)
    }

    struct VersionRow: Codable {
        let appVersion: String
        let buildNumber: String
        let crashes: Int
        let ooms: Int
        let hangs: Int
        let groups: Int
        let newGroups: Int
        let firstSeen: String
        let lastSeen: String
        let crashesLink: String
        /// Device share of production install tokens, last 30 days
        /// (e.g. "62%"); empty until token-carrying clients report.
        let adoption: String
        /// Release date from the marker (first symbols upload or manual set);
        /// empty when unmarked — first seen stays the visible proxy.
        let released: String
        /// Uploaded symbol-map binaries for this (version, build); 0 renders
        /// as a "no maps" warning — the WHICH-build answer to em-dash frames.
        let symbolBinaries: Int
        /// Channel badges from the SDK flag on each report.
        let hasProduction: Bool
        let hasTestFlight: Bool
        /// True on the app's latest release — the solid "latest" pill.
        let isLatest: Bool
        /// TestFlight-only version — the dashed "beta" pill.
        let isBeta: Bool
        // Crash-free rate lives on the metrics page (termination aggregates).
    }

    struct VersionListContext: Codable {
        let appName: String
        let appID: String
        let versions: [VersionRow]
        let versionChart: String
        let page: Int
        let hasNext: Bool
        let hasPrevious: Bool
        // The set-release-date form is admin-only.
        let isAdmin: Bool
        let activeTab: String
        let navApps: [NavApp]
        let selectedAppID: String
        let email: String
        let csrfToken: String
    }

    @Sendable
    func appVersions(_ req: Request) async throws -> View {
        guard
            let id = req.parameters.get("id", as: UUID.self),
            let app = try await AppModel.find(id, on: req.dashboardDB)
        else {
            throw Abort(.notFound)
        }
        let page = pageNumber(req)
        let summaries = try await StatsQueries.versionStats(
            on: req.dashboardDB, appID: id, limit: DashboardController.pageSize + 1, offset: (page - 1) * DashboardController.pageSize
        )
        let newGroupsByVersion = Dictionary(
            uniqueKeysWithValues: try await StatsQueries.newGroupCounts(on: req.dashboardDB, appID: id)
                .map { ("\($0.appVersion)\u{0}\($0.buildNumber)", $0.newGroups) }
        )
        let adoption = try await StatsQueries.versionAdoption(on: req.dashboardDB, appID: id)
        let releaseDates = try await ReleaseMarkers.dates(appID: id, on: req.dashboardDB)
        // Symbol coverage per (version, build) — already aggregated for the
        // Apps page, now joined here where triage actually looks.
        let symbolsByBuild = Dictionary(
            uniqueKeysWithValues: try await StatsQueries.symbolMapSummaries(on: req.dashboardDB, appID: id)
                .map { ("\($0.appVersion)\u{0}\($0.buildNumber)", $0.binaries) }
        )
        let latestVersion = try await StatsQueries.latestVersions(on: req.dashboardDB)[id] ?? ""
        let pageSummaries = summaries.prefix(DashboardController.pageSize)
        let rows = pageSummaries.map { summary in
            VersionRow(
                appVersion: summary.appVersion,
                buildNumber: summary.buildNumber,
                crashes: summary.crashes,
                ooms: summary.ooms,
                hangs: summary.hangs,
                groups: summary.groups,
                newGroups: newGroupsByVersion["\(summary.appVersion)\u{0}\(summary.buildNumber)"] ?? 0,
                firstSeen: dayString(summary.firstSeen),
                lastSeen: dayString(summary.lastSeen),
                // App-scoped: two apps at "1.2.0" must not interleave.
                crashesLink: "/dashboard/crashes?version=\(urlEncoded(summary.appVersion))&app=\(id.uuidString)",
                adoption: adoptionShare(adoption, version: summary.appVersion),
                released: releaseDates[summary.appVersion].map(dayString) ?? "",
                symbolBinaries: symbolsByBuild["\(summary.appVersion)\u{0}\(summary.buildNumber)"] ?? 0,
                hasProduction: summary.hasProduction,
                hasTestFlight: summary.hasTestFlight,
                isLatest: summary.appVersion == latestVersion,
                isBeta: summary.hasTestFlight && summary.hasProduction == false
            )
        }
        let context = VersionListContext(
            appName: app.name,
            appID: id.uuidString,
            versions: rows,
            versionChart: SVGChart.rows(pageSummaries.prefix(12).map {
                // Beta-only versions take the ash series tint, like their
                // provisional pill; the rest keep the ink bar.
                .init(
                    label: "\($0.appVersion) (\($0.buildNumber))",
                    count: $0.crashes + $0.ooms + $0.hangs,
                    barClass: $0.hasTestFlight && $0.hasProduction == false ? "s5" : nil
                )
            }),
            page: page,
            hasNext: summaries.count > DashboardController.pageSize,
            hasPrevious: page > 1,
            isAdmin: req.isDashboardAdmin,
            activeTab: "versions",
            navApps: try await navAppList(on: req.dashboardDB),
            selectedAppID: id.uuidString,
            email: req.dashboardEmail,
            csrfToken: req.csrfToken()
        )
        return try await req.view.render("versions", context)
    }

    // MARK: - Metrics (roadmap #2)

    struct TerminationRow: Codable {
        let label: String
        let count: Int
    }

    struct MetricsContext: Codable {
        let appName: String
        let appID: String
        // Headline crash-free session rate from production foreground
        // termination counts (every exit a session; bad-access, abnormal,
        // illegal-instruction and watchdog exits are crashes); empty string
        // when there is no denominator yet.
        let crashFreeRate: String
        /// "good" | "warn" | "danger" tint for the rate ("" when missing).
        let crashFreeRateClass: String
        let oomCount: Int
        let hangChart: String
        let resumeChart: String
        let firstDrawChart: String
        let optimizedFirstDrawChart: String
        let extendedLaunchChart: String
        let foregroundChart: String
        let backgroundChart: String
        let foregroundRows: [TerminationRow]
        let backgroundRows: [TerminationRow]
        let versions: [String]
        let selectedVersion: String
        let activeTab: String
        let navApps: [NavApp]
        let selectedAppID: String
        let email: String
        let csrfToken: String
    }

    @Sendable
    func appMetrics(_ req: Request) async throws -> View {
        guard
            let id = req.parameters.get("id", as: UUID.self),
            let app = try await AppModel.find(id, on: req.dashboardDB)
        else {
            throw Abort(.notFound)
        }
        let version = (try? req.query.get(String.self, at: "version")) ?? ""
        let filterVersion = version.isEmpty ? nil : version

        let sums = try await MetricsQueries.terminationSums(
            on: req.dashboardDB, appID: id, version: filterVersion
        )
        let histograms = try await MetricsQueries.mergedHistograms(
            on: req.dashboardDB, appID: id, version: filterVersion
        )
        let versions = try await MetricsQueries.versions(on: req.dashboardDB, appID: id)

        let foregroundRows = [
            TerminationRow(label: "normal", count: sums.foreground.normalTerminationCount),
            TerminationRow(label: "memory limit (OOM)", count: sums.foreground.memoryLimitTerminationCount),
            TerminationRow(label: "bad access", count: sums.foreground.badAccessTerminationCount),
            TerminationRow(label: "abnormal", count: sums.foreground.abnormalTerminationCount),
            TerminationRow(label: "illegal instruction", count: sums.foreground.illegalInstructionTerminationCount),
            TerminationRow(label: "watchdog", count: sums.foreground.watchdogTerminationCount),
        ]
        let backgroundRows = [
            TerminationRow(label: "normal", count: sums.background.normalTerminationCount),
            TerminationRow(label: "memory limit (OOM)", count: sums.background.memoryLimitTerminationCount),
            TerminationRow(label: "high CPU", count: sums.background.highCPUTerminationCount),
            TerminationRow(label: "system pressure", count: sums.background.systemPressureTerminationCount),
            TerminationRow(label: "bad access", count: sums.background.badAccessTerminationCount),
            TerminationRow(label: "abnormal", count: sums.background.abnormalTerminationCount),
            TerminationRow(label: "illegal instruction", count: sums.background.illegalInstructionTerminationCount),
            TerminationRow(label: "watchdog", count: sums.background.watchdogTerminationCount),
            TerminationRow(label: "file lock", count: sums.background.fileLockTerminationCount),
            TerminationRow(label: "task timeout", count: sums.background.taskTimeoutTerminationCount),
        ]
        let anyTerminations = foregroundRows.contains { $0.count > 0 }
            || backgroundRows.contains { $0.count > 0 }

        let context = MetricsContext(
            appName: app.name,
            appID: id.uuidString,
            crashFreeRate: MetricsQueries.crashFreePercent(
                sessions: sums.sessions, crashes: sums.crashes) ?? "",
            crashFreeRateClass: rateClass(sums.crashFreeRate),
            oomCount: sums.foreground.memoryLimitTerminationCount
                + sums.background.memoryLimitTerminationCount,
            hangChart: histogramChart(histograms.hangTime),
            resumeChart: histogramChart(histograms.applicationResumeTime),
            firstDrawChart: histogramChart(histograms.timeToFirstDraw),
            optimizedFirstDrawChart: histogramChart(histograms.optimizedTimeToFirstDraw),
            extendedLaunchChart: histogramChart(histograms.extendedLaunch),
            foregroundChart: anyTerminations
                ? SVGChart.rows(foregroundRows.map { .init(label: $0.label, count: $0.count) })
                : #"<p class="empty">No data yet</p>"#,
            backgroundChart: anyTerminations
                ? SVGChart.rows(backgroundRows.map { .init(label: $0.label, count: $0.count) })
                : #"<p class="empty">No data yet</p>"#,
            foregroundRows: foregroundRows,
            backgroundRows: backgroundRows,
            versions: versions,
            selectedVersion: version,
            activeTab: "versions",
            navApps: try await navAppList(on: req.dashboardDB),
            selectedAppID: id.uuidString,
            email: req.dashboardEmail,
            csrfToken: req.csrfToken()
        )
        return try await req.view.render("metrics", context)
    }

    /// Bucket-per-bar SVG histogram; labels are the bucket bounds in seconds.
    private func histogramChart(_ histogram: HistogramPayload?) -> String {
        SVGChart.histogram((histogram?.buckets ?? []).map { bucket in
            .init(label: "\(seconds(bucket.lower))–\(seconds(bucket.upper)) s", count: bucket.count)
        })
    }

    private func seconds(_ value: Double) -> String {
        String(format: "%g", value)
    }

    /// App-agnostic /dashboard/versions deep link: with exactly one
    /// registered app go straight to its versions page, otherwise back to
    /// the Overview — the app switcher.
    @Sendable
    func versionsRedirect(_ req: Request) async throws -> Response {
        let navApps = try await navAppList(on: req.dashboardDB)
        if navApps.count == 1 {
            return req.redirect(to: "/dashboard/apps/\(navApps[0].id)/versions")
        }
        return req.redirect(to: "/dashboard")
    }

    /// Sets or overrides a version's release date (admin-only; the symbols
    /// upload stamps it automatically, this covers everything else).
    @Sendable
    func setReleaseDate(_ req: Request) async throws -> Response {
        try requireAdmin(req)
        struct Form: Content {
            let csrfToken: String?
            let appVersion: String?
            let releasedOn: String?
        }
        let form = try req.content.decode(Form.self)
        guard req.isValidCSRF(form.csrfToken) else {
            throw Abort(.forbidden, reason: "Invalid CSRF token")
        }
        guard
            let id = req.parameters.get("id", as: UUID.self),
            let app = try await AppModel.find(id, on: req.dashboardDB)
        else {
            throw Abort(.notFound)
        }
        let version = (form.appVersion ?? "").trimmingCharacters(in: .whitespaces)
        guard version.isEmpty == false, version.count <= 64 else {
            throw Abort(.badRequest, reason: "appVersion must be 1...64 chars")
        }
        guard
            let raw = form.releasedOn,
            let releasedOn = try? Date(
                raw, strategy: Date.ISO8601FormatStyle(dateSeparator: .dash).year().month().day()
            )
        else {
            throw Abort(.badRequest, reason: "releasedOn must be yyyy-mm-dd")
        }
        try await ReleaseMarkers.setManual(
            appID: app.id!, appVersion: version, releasedOn: releasedOn, on: req.dashboardDB
        )
        try await AdminEvents.record(
            actor: req.dashboardEmail, action: "app.release-date",
            target: "\(app.bundleID) \(version) → \(raw)", on: req.dashboardDB
        )
        return req.redirect(to: "/dashboard/apps/\(app.id!.uuidString)/versions")
    }
}
