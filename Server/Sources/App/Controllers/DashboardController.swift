import DebrisModels
import Fluent
import FluentSQL
import SQLKit
import Vapor

struct DashboardController: RouteCollection {
    static let pageSize = 50
    /// Largest page for which `page * pageSize + 1` still fits in Int, so the
    /// offset arithmetic below can never overflow (and trap) on a crafted
    /// `?page=` value.
    static let maxPage = (Int.max - 1) / pageSize

    /// The `page` query parameter, clamped to 1...maxPage. Unparseable values
    /// (including integers wider than Int) fall back to page 1.
    private func pageNumber(_ req: Request) -> Int {
        min(max((try? req.query.get(Int.self, at: "page")) ?? 1, 1), Self.maxPage)
    }

    /// Keyset cursor for the crashes list: the (received_on, id) sort key of a
    /// boundary row, carried in `after`/`before` query parameters as
    /// "<epochSeconds>_<uuid>". received_on is day-coarse, so epoch seconds
    /// round-trip the stored timestamp exactly. Malformed values parse to nil
    /// and fall back to the first page.
    struct CrashCursor {
        let receivedOn: Date
        let id: UUID

        var encoded: String { "\(Int(receivedOn.timeIntervalSince1970))_\(id.uuidString)" }

        init(receivedOn: Date, id: UUID) {
            self.receivedOn = receivedOn
            self.id = id
        }

        init?(_ raw: String?) {
            guard let raw, raw.isEmpty == false else { return nil }
            let parts = raw.split(separator: "_", maxSplits: 1)
            guard parts.count == 2, let seconds = Int(parts[0]),
                  let id = UUID(uuidString: String(parts[1])) else { return nil }
            self.init(receivedOn: Date(timeIntervalSince1970: TimeInterval(seconds)), id: id)
        }
    }

    func boot(routes: RoutesBuilder) throws {
        let dashboard = routes.grouped(SecurityHeadersMiddleware()).grouped("dashboard")
        dashboard.get("login", use: loginPage)
        dashboard.get("auth", "callback", use: authCallback)
        dashboard.post("logout", use: logout)

        let authed = dashboard.grouped(DashboardAuthMiddleware())
        authed.get(use: overview)
        authed.get("crashes", use: crashes)
        authed.get("crashes", ":id", use: crashDetail)
        authed.get("groups", use: groups)
        authed.get("groups", ":signature", use: groupDetail)
        authed.post("groups", ":signature", "state", use: groupTriage)
        authed.get("apps", use: apps)
        authed.post("apps", use: createApp)
        authed.post("apps", ":id", "rotate-key", use: rotateKey)
        authed.post("apps", ":id", "sample-rate", use: setSampleRate)
        authed.get("apps", ":id", "versions", use: appVersions)
        authed.post("apps", ":id", "release-date", use: setReleaseDate)
        authed.get("apps", ":id", "metrics", use: appMetrics)
        authed.get("versions", use: versionsRedirect)
        authed.get("access", use: accessPage)
        authed.post("access", use: createAccessEntry)
        authed.post("access", ":id", "delete", use: deleteAccessEntry)
    }

    /// Admin-only surfaces: access-list management and app registration/key
    /// rotation (key material). Everything else is open to members.
    private func requireAdmin(_ req: Request) throws {
        guard req.isDashboardAdmin else {
            throw Abort(.forbidden, reason: "Admin role required")
        }
    }

    // MARK: - Auth (OIDC authorization-code flow with PKCE)

    struct AuthMessageContext: Codable {
        let heading: String
        let message: String
    }

    static func redirectURI() -> String {
        let base = Environment.get("PUBLIC_BASE_URL") ?? "http://localhost:8080"
        return base + "/dashboard/auth/callback"
    }

    /// Starts the OIDC flow: stores state/nonce/PKCE-verifier in the session and
    /// redirects to the provider's authorization endpoint. Renders a plain error
    /// page (no session) when auth is not configured.
    @Sendable
    func loginPage(_ req: Request) async throws -> Response {
        guard let config = OIDCConfig.fromEnvironment() else {
            return try await authMessage(
                req, status: .serviceUnavailable, heading: "Sign-in unavailable",
                message: "Dashboard authentication is not configured."
            )
        }
        let metadata = try await req.application.oidcClient.metadata(req, issuer: config.issuer)

        let state = randomURLSafeToken()
        let nonce = randomURLSafeToken()
        let verifier = PKCE.verifier()
        req.session.data[DashboardAuthMiddleware.stateKey] = state
        req.session.data[DashboardAuthMiddleware.nonceKey] = nonce
        req.session.data[DashboardAuthMiddleware.verifierKey] = verifier
        req.session.data[DashboardAuthMiddleware.expiresKey] =
            DashboardAuthMiddleware.expiryValue(lifetime: DashboardAuthMiddleware.loginLifetime)

        guard var components = URLComponents(string: metadata.authorizationEndpoint) else {
            return try await authMessage(
                req, status: .serviceUnavailable, heading: "Sign-in unavailable",
                message: "The identity provider returned an invalid authorization endpoint."
            )
        }
        components.queryItems = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: config.clientID),
            URLQueryItem(name: "redirect_uri", value: Self.redirectURI()),
            URLQueryItem(name: "scope", value: "openid email"),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "nonce", value: nonce),
            URLQueryItem(name: "code_challenge", value: PKCE.challenge(for: verifier)),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
        ]
        guard let url = components.url else {
            return try await authMessage(
                req, status: .serviceUnavailable, heading: "Sign-in unavailable",
                message: "Could not build the authorization request."
            )
        }
        return req.redirect(to: url.absoluteString)
    }

    /// Handles the provider redirect: verifies state, exchanges the code, and
    /// validates the id_token before creating an authenticated session.
    @Sendable
    func authCallback(_ req: Request) async throws -> Response {
        guard let config = OIDCConfig.fromEnvironment() else {
            return try await authMessage(
                req, status: .serviceUnavailable, heading: "Sign-in unavailable",
                message: "Dashboard authentication is not configured."
            )
        }
        if let providerError = try? req.query.get(String.self, at: "error") {
            return try await authMessage(
                req, status: .unauthorized, heading: "Sign-in failed", message: providerError
            )
        }
        guard
            let code = try? req.query.get(String.self, at: "code"),
            let state = try? req.query.get(String.self, at: "state")
        else {
            return try await authMessage(
                req, status: .badRequest, heading: "Sign-in failed",
                message: "Missing authorization code or state."
            )
        }
        guard
            let expectedState = req.session.data[DashboardAuthMiddleware.stateKey],
            expectedState.isEmpty == false, state == expectedState,
            let nonce = req.session.data[DashboardAuthMiddleware.nonceKey],
            let verifier = req.session.data[DashboardAuthMiddleware.verifierKey],
            DashboardAuthMiddleware.isExpired(req.session.data) == false
        else {
            return try await authMessage(
                req, status: .forbidden, heading: "Sign-in failed",
                message: "Invalid or expired sign-in request. Please try again."
            )
        }

        let metadata = try await req.application.oidcClient.metadata(req, issuer: config.issuer)
        let tokenResponse: OIDCTokenResponse
        do {
            tokenResponse = try await req.application.oidcClient.exchange(
                req, tokenEndpoint: metadata.tokenEndpoint, code: code,
                redirectURI: Self.redirectURI(), verifier: verifier, config: config
            )
        } catch {
            return try await authMessage(
                req, status: .unauthorized, heading: "Sign-in failed",
                message: "Could not complete the token exchange."
            )
        }

        let email: String
        do {
            let claims = try decodeIDTokenClaims(tokenResponse.idToken)
            email = try validateIDToken(claims, config: config, expectedNonce: nonce)
        } catch {
            return try await authMessage(
                req, status: .unauthorized, heading: "Sign-in failed",
                message: "The identity token failed validation."
            )
        }

        // Authorization comes from the DB access list; an empty list is a
        // fresh install, where the first authenticated identity claims admin.
        var role = try await AccessList.role(for: email, on: req.db)
        if role == nil {
            role = try await AccessList.bootstrapFirstAdmin(email: email, on: req.db)
        }
        guard role != nil else {
            return try await authMessage(
                req, status: .forbidden, heading: "Access denied",
                message: "This account is not permitted to access this dashboard."
            )
        }

        // Session fixation: clearing the ID makes the sessions middleware mint a
        // fresh session (and cookie) for the authenticated session, discarding
        // the pre-login one that held the transient state/nonce/verifier.
        req.session.id = nil
        req.session.data = .init()
        req.session.data[DashboardAuthMiddleware.sessionKey] = "true"
        req.session.data[DashboardAuthMiddleware.emailKey] = email
        req.session.data[DashboardAuthMiddleware.expiresKey] =
            DashboardAuthMiddleware.expiryValue(lifetime: DashboardAuthMiddleware.sessionLifetime)
        return req.redirect(to: "/dashboard")
    }

    @Sendable
    func logout(_ req: Request) async throws -> Response {
        // POST-only and CSRF-token-checked, on top of the SameSite=Lax cookie.
        struct Form: Content {
            let csrfToken: String?
        }
        let form = try? req.content.decode(Form.self)
        guard req.isValidCSRF(form?.csrfToken) else {
            throw Abort(.forbidden, reason: "Invalid CSRF token")
        }
        req.session.destroy()
        return req.redirect(to: "/dashboard/login")
    }

    private func authMessage(
        _ req: Request, status: HTTPStatus, heading: String, message: String
    ) async throws -> Response {
        // Explicitly typed: overload resolution between the async and
        // EventLoopFuture render() variants differs across toolchains.
        let rendered: EventLoopFuture<View> = req.view.render(
            "login", AuthMessageContext(heading: heading, message: message)
        )
        let view = try await rendered.get()
        let response = Response(status: status, body: .init(buffer: view.data))
        response.headers.contentType = .html
        return response
    }

    // MARK: - Overview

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

    /// One entry in the nav's app selector.
    struct NavApp: Codable {
        let id: String
        let name: String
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

    struct GroupRow: Codable {
        let signature: String
        let shortSignature: String
        let kind: String
        let count: Int
        let versions: Int
        let firstSeen: String
        let lastSeen: String
        let title: String
        let state: String
        // 30-day daily sparkline (empty = no recent signal, em dash) and its
        // climbing/steady/falling direction label.
        let trendSpark: String
        let trend: String
        /// Distinct install tokens over the last 30 days. 0 (no tokens —
        /// pre-token clients) renders as an em dash, never a fabricated count.
        let users: Int
    }

    /// All registered apps for the nav selector, sorted by name.
    private func navAppList(on db: Database) async throws -> [NavApp] {
        try await AppModel.query(on: db).sort(\.$name).all().map {
            NavApp(id: $0.id?.uuidString ?? "", name: $0.name)
        }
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
            .range(((page - 1) * Self.pageSize)..<(page * Self.pageSize + 1))
            .all()
        let pageApps = apps.prefix(Self.pageSize)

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
        let userCounts = try await StatsQueries.userCounts(on: req.db)
        var fleetActive = 0, fleetCrashed = 0
        for counts in userCounts.values {
            fleetActive += counts.active
            fleetCrashed += counts.crashed
        }
        let crashFreeUsers = fleetActive > 0
            ? String(format: "%.2f%%", Double(fleetActive - fleetCrashed) / Double(fleetActive) * 100)
            : ""

        let context = OverviewContext(
            appRows: appRows,
            releaseRows: releaseRows,
            page: page,
            hasNext: apps.count > Self.pageSize,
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

    // MARK: - Crash list

    struct CrashRow: Codable {
        let id: String
        let kind: String
        let summary: String
        let appVersion: String
        let osVersion: String
        let deviceModel: String
        let receivedOn: String
    }

    struct CrashListContext: Codable {
        let crashes: [CrashRow]
        /// Full query strings (leading "?") for the pagination links; empty
        /// string means the link is not shown.
        let newerQuery: String
        let olderQuery: String
        let kinds: [String]
        let versions: [String]
        let kindBars: String
        let selectedKind: String
        let selectedVersion: String
        let selectedChannel: String
        let activeTab: String
        let navApps: [NavApp]
        let selectedAppID: String
        let email: String
        let csrfToken: String
    }

    /// The crashes list's TestFlight filter. `production` deliberately includes
    /// reports that carry no channel flag (NULL = unknown) — the same
    /// "unknown counts as production" choice the overview footnotes.
    enum ChannelFilter: String {
        case all = ""
        case production
        case testflight
    }

    @Sendable
    func crashes(_ req: Request) async throws -> View {
        // Keyset pagination on (received_on, id): `after` pages toward older
        // rows, `before` back toward newer ones. `after` wins if both appear.
        let after = CrashCursor(try? req.query.get(String.self, at: "after"))
        let before = after == nil
            ? CrashCursor(try? req.query.get(String.self, at: "before")) : nil
        let kind = (try? req.query.get(String.self, at: "kind")) ?? ""
        let version = (try? req.query.get(String.self, at: "version")) ?? ""
        let channelParam = (try? req.query.get(String.self, at: "channel")) ?? ""
        let channel = ChannelFilter(rawValue: channelParam) ?? .all

        var query = CrashReportModel.query(on: req.db)
        if kind.isEmpty == false {
            query = query.filter(\.$kind == kind)
        }
        if version.isEmpty == false {
            query = query.filter(\.$appVersion == version)
        }
        switch channel {
        case .all:
            break
        case .testflight:
            query = query.filter(\.$isTestFlightApp == true)
        case .production:
            query = query.group(.or) { group in
                group.filter(\.$isTestFlightApp == false)
                group.filter(\.$isTestFlightApp == nil)
            }
        }
        // Row-value comparison against the boundary row's sort key so Postgres
        // seeks the (received_on, id) index instead of scanning past an
        // OFFSET. The `before` branch fetches in reverse order (rows nearest
        // the cursor first) and is flipped back for display below.
        if let after {
            query = query
                .filter(.sql(embed: "(received_on, id) < (\(bind: after.receivedOn), \(bind: after.id))"))
                .sort(\.$receivedOn, .descending).sort(\.$id, .descending)
        } else if let before {
            query = query
                .filter(.sql(embed: "(received_on, id) > (\(bind: before.receivedOn), \(bind: before.id))"))
                .sort(\.$receivedOn, .ascending).sort(\.$id, .ascending)
        } else {
            query = query.sort(\.$receivedOn, .descending).sort(\.$id, .descending)
        }
        let fetched = try await query.range(0..<(Self.pageSize + 1)).all()
        let hasMore = fetched.count > Self.pageSize
        var models = Array(fetched.prefix(Self.pageSize))
        if before != nil { models.reverse() }

        // Whether pages exist beyond each edge of this one. A `before` page
        // always has an older side: the cursor row itself is on it.
        let hasOlder = before != nil ? true : hasMore
        let hasNewer = before != nil ? hasMore : after != nil

        // Values originate from client-submitted appVersion; percent-encode so
        // they can't inject extra query parameters into the pagination links.
        var filterQuery = ""
        if kind.isEmpty == false { filterQuery += "&kind=\(urlEncoded(kind))" }
        if version.isEmpty == false { filterQuery += "&version=\(urlEncoded(version))" }
        if channel != .all { filterQuery += "&channel=\(channel.rawValue)" }

        func cursorQuery(_ direction: String, _ model: CrashReportModel?) -> String {
            guard let model, let id = model.id else { return "" }
            let cursor = CrashCursor(receivedOn: model.receivedOn, id: id)
            return "?\(direction)=\(cursor.encoded)\(filterQuery)"
        }
        let newerQuery = hasNewer ? cursorQuery("before", models.first) : ""
        let olderQuery = hasOlder ? cursorQuery("after", models.last) : ""

        let versions = try await StatsQueries.countsByColumn(on: req.db, column: "app_version")
        let byKind = try await StatsQueries.countsByKind(on: req.db)

        let context = CrashListContext(
            crashes: models.map(crashRow),
            newerQuery: newerQuery,
            olderQuery: olderQuery,
            kinds: DiagnosticKind.allCases.map(\.rawValue),
            versions: versions.map(\.label),
            kindBars: SVGChart.rows(byKind.map { .init(label: $0.label, count: $0.count) }),
            selectedKind: kind,
            selectedVersion: version,
            selectedChannel: channel.rawValue,
            activeTab: "crashes",
            navApps: try await navAppList(on: req.db),
            selectedAppID: "",
            email: req.dashboardEmail,
            csrfToken: req.csrfToken()
        )
        return try await req.view.render("crashes", context)
    }

    // MARK: - Crash detail

    struct ThreadContext: Codable {
        let title: String
        let attributed: Bool
        let frames: [FrameContext]
    }

    struct FrameContext: Codable {
        let indent: Int
        let text: String
        let binaryUUID: String
        let symbol: String
    }

    struct BreadcrumbContext: Codable {
        let offset: String
        let message: String
    }

    struct ContextPair: Codable {
        let key: String
        let value: String
    }

    struct CrashDetailContext: Codable {
        let id: String
        let kind: String
        let summary: String
        let signature: String
        let appVersion: String
        let buildNumber: String
        let osVersion: String
        let deviceModel: String
        let receivedOn: String
        let windowStart: String
        let windowEnd: String
        let terminationReason: String
        let terminationCategory: String
        let platform: String
        let isTestFlightApp: Bool
        let lowPowerModeEnabled: Bool
        let virtualMemoryRegionInfo: String
        let threads: [ThreadContext]
        let breadcrumbs: [BreadcrumbContext]
        /// Developer-set non-fatal context pairs, key-sorted; empty for
        /// MetricKit kinds.
        let eventContext: [ContextPair]
        let rawJSON: String
        let activeTab: String
        let email: String
        let csrfToken: String
    }

    @Sendable
    func crashDetail(_ req: Request) async throws -> View {
        guard
            let id = req.parameters.get("id", as: UUID.self),
            let model = try await CrashReportModel.find(id, on: req.db)
        else {
            throw Abort(.notFound)
        }

        let raw = model.diagnosticRaw
        let encoder = CrashReportCoding.encoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let rawJSON = String(data: try encoder.encode(raw), encoding: .utf8) ?? "{}"

        // Lazy symbolication: load only the maps for binaries in this crash.
        let binaryUUIDs = Set(
            model.callStackTree.threads
                .flatMap { $0.flattenedFrames.compactMap(\.binaryUUID) }
        )
        let symbolicator = try await Symbolicator.load(
            appID: model.$app.id, binaryUUIDs: binaryUUIDs, on: req.db
        )

        let context = CrashDetailContext(
            id: model.id?.uuidString ?? "",
            kind: model.kind,
            summary: summary(for: model),
            signature: model.signature ?? "",
            appVersion: model.appVersion,
            buildNumber: model.buildNumber,
            osVersion: model.osVersion,
            deviceModel: model.deviceModel,
            receivedOn: dayString(model.receivedOn),
            windowStart: dayString(model.windowStart),
            windowEnd: dayString(model.windowEnd),
            terminationReason: raw.terminationReason ?? "",
            terminationCategory: model.terminationCategory ?? "",
            platform: model.platform ?? "",
            isTestFlightApp: model.isTestFlightApp ?? false,
            lowPowerModeEnabled: model.lowPowerModeEnabled ?? false,
            virtualMemoryRegionInfo: raw.virtualMemoryRegionInfo ?? "",
            threads: CallStackFormatter.threads(
                from: model.callStackTree,
                symbolicate: symbolicator.symbol(binaryUUID:offset:)
            ).map { thread in
                ThreadContext(
                    title: thread.title,
                    attributed: thread.attributed,
                    frames: thread.frames.map {
                        FrameContext(
                            indent: min($0.depth, 40) * 12,
                            text: $0.text,
                            binaryUUID: $0.binaryUUID,
                            symbol: $0.symbol
                        )
                    }
                )
            },
            breadcrumbs: (model.breadcrumbs ?? []).map {
                BreadcrumbContext(
                    offset: String(format: "%.1f", $0.sessionOffsetSeconds),
                    message: $0.message
                )
            },
            eventContext: (raw.nonFatalContext ?? [:])
                .sorted { $0.key < $1.key }
                .map { ContextPair(key: $0.key, value: $0.value) },
            rawJSON: rawJSON,
            activeTab: "crashes",
            email: req.dashboardEmail,
            csrfToken: req.csrfToken()
        )
        return try await req.view.render("crash-detail", context)
    }

    // MARK: - Groups

    struct GroupListContext: Codable {
        let groups: [GroupRow]
        let page: Int
        let hasNext: Bool
        let hasPrevious: Bool
        let selectedState: String
        let filterQuery: String
        let activeTab: String
        let navApps: [NavApp]
        let selectedAppID: String
        let email: String
        let csrfToken: String
    }

    @Sendable
    func groups(_ req: Request) async throws -> View {
        let page = pageNumber(req)
        let state = (try? req.query.get(String.self, at: "state")) ?? ""
        let filter = StatsQueries.GroupStateFilter(rawValue: state) ?? .defaultView
        let summaries = try await StatsQueries.groups(
            on: req.db, limit: Self.pageSize + 1, offset: (page - 1) * Self.pageSize,
            filter: filter
        )
        let context = GroupListContext(
            groups: try await groupRows(Array(summaries.prefix(Self.pageSize)), on: req.db),
            page: page,
            hasNext: summaries.count > Self.pageSize,
            hasPrevious: page > 1,
            selectedState: filter.rawValue,
            filterQuery: filter == .defaultView ? "" : "&state=\(urlEncoded(filter.rawValue))",
            activeTab: "groups",
            navApps: try await navAppList(on: req.db),
            selectedAppID: "",
            email: req.dashboardEmail,
            csrfToken: req.csrfToken()
        )
        return try await req.view.render("groups", context)
    }

    struct GroupDetailContext: Codable {
        let title: String
        let signature: String
        let count: Int
        let state: String
        let notes: String
        let resolvedInVersion: String
        let latestVersion: String
        let versionChart: String
        let osChart: String
        let crashes: [CrashRow]
        let page: Int
        let hasNext: Bool
        let hasPrevious: Bool
        let activeTab: String
        let email: String
        let csrfToken: String
    }

    @Sendable
    func groupDetail(_ req: Request) async throws -> View {
        guard let signature = req.parameters.get("signature") else {
            throw Abort(.notFound)
        }
        let page = pageNumber(req)
        let count = try await CrashReportModel.query(on: req.db)
            .filter(\.$signature == signature)
            .count()
        guard count > 0 else {
            throw Abort(.notFound)
        }
        let members = try await CrashReportModel.query(on: req.db)
            .filter(\.$signature == signature)
            .sort(\.$receivedOn, .descending)
            .sort(\.$id)
            .range(((page - 1) * Self.pageSize)..<(page * Self.pageSize + 1))
            .all()
        // A stable title across pages: the most recent occurrence in the group.
        let sample = try await CrashReportModel.query(on: req.db)
            .filter(\.$signature == signature)
            .sort(\.$receivedOn, .descending)
            .first()

        let byVersion = try await StatsQueries.countsByColumn(
            on: req.db, column: "app_version", signature: signature
        )
        let byOS = try await StatsQueries.countsByColumn(
            on: req.db, column: "os_version", signature: signature
        )
        let groupState = try await StatsQueries.groupState(on: req.db, signature: signature)

        let context = GroupDetailContext(
            title: sample.map(summary(for:)) ?? signature,
            signature: signature,
            count: count,
            state: groupState?.state ?? "open",
            notes: groupState?.notes ?? "",
            resolvedInVersion: groupState?.resolvedInAppVersion ?? "",
            latestVersion: sample?.appVersion ?? "",
            versionChart: SVGChart.rows(byVersion.map { .init(label: $0.label, count: $0.count) }),
            osChart: SVGChart.rows(byOS.map { .init(label: $0.label, count: $0.count) }),
            crashes: members.prefix(Self.pageSize).map(crashRow),
            page: page,
            hasNext: members.count > Self.pageSize,
            hasPrevious: page > 1,
            activeTab: "groups",
            email: req.dashboardEmail,
            csrfToken: req.csrfToken()
        )
        return try await req.view.render("group-detail", context)
    }

    /// Triage a group: resolve (optionally "in version X"), ignore, or reopen.
    /// The dashboard is not app-scoped while group_states is, so resolve and
    /// ignore write one row per app that has reports with this signature.
    @Sendable
    func groupTriage(_ req: Request) async throws -> Response {
        guard let signature = req.parameters.get("signature") else {
            throw Abort(.notFound)
        }
        let count = try await CrashReportModel.query(on: req.db)
            .filter(\.$signature == signature)
            .count()
        guard count > 0 else {
            throw Abort(.notFound)
        }

        struct Form: Content {
            let csrfToken: String?
            let action: String
            let version: String?
            let notes: String?
        }
        let form = try req.content.decode(Form.self)
        guard req.isValidCSRF(form.csrfToken) else {
            throw Abort(.forbidden, reason: "Invalid CSRF token")
        }

        guard let sql = req.db as? SQLDatabase else {
            throw Abort(.internalServerError)
        }
        struct AppIDRow: Codable {
            let appID: UUID

            enum CodingKeys: String, CodingKey {
                case appID = "app_id"
            }
        }
        let appIDs = try await sql.raw(
            """
            SELECT DISTINCT app_id FROM crash_reports WHERE signature = \(bind: signature)
            """
        ).all(decoding: AppIDRow.self).map(\.appID)

        func trimmedOrNil(_ value: String?) -> String? {
            let trimmed = (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }

        switch form.action {
        case "resolve", "ignore":
            let state: GroupState = form.action == "resolve" ? .resolved : .ignored
            // "Resolved in" only makes sense for resolve; ignore clears it.
            let version = state == .resolved ? trimmedOrNil(form.version) : nil
            let notes = trimmedOrNil(form.notes)
            // nil → SQL NULL, matching IngestController's raw-insert idiom.
            let versionExpr: any SQLExpression = version.map { SQLBind($0) } ?? SQLLiteral.null
            let notesExpr: any SQLExpression = notes.map { SQLBind($0) } ?? SQLLiteral.null
            for appID in appIDs {
                try await sql.raw(
                    """
                    INSERT INTO group_states
                        (id, app_id, signature, state, resolved_in_app_version, notes, updated_on)
                    VALUES (\(bind: UUID()), \(bind: appID), \(bind: signature),
                            \(bind: state.rawValue), \(versionExpr), \(notesExpr), CURRENT_DATE)
                    ON CONFLICT (app_id, signature) DO UPDATE SET
                        state = EXCLUDED.state,
                        resolved_in_app_version = EXCLUDED.resolved_in_app_version,
                        notes = EXCLUDED.notes,
                        updated_on = EXCLUDED.updated_on
                    """
                ).run()
            }
        case "reopen":
            // Absence of a row = open.
            try await sql.raw(
                "DELETE FROM group_states WHERE signature = \(bind: signature)"
            ).run()
        default:
            throw Abort(.badRequest)
        }

        return req.redirect(to: "/dashboard/groups/\(signature)")
    }

    // MARK: - Versions

    struct VersionRow: Codable {
        let appVersion: String
        let buildNumber: String
        let crashes: Int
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
            let app = try await AppModel.find(id, on: req.db)
        else {
            throw Abort(.notFound)
        }
        let page = pageNumber(req)
        let summaries = try await StatsQueries.versionStats(
            on: req.db, appID: id, limit: Self.pageSize + 1, offset: (page - 1) * Self.pageSize
        )
        let newGroupsByVersion = Dictionary(
            uniqueKeysWithValues: try await StatsQueries.newGroupCounts(on: req.db, appID: id)
                .map { ("\($0.appVersion)\u{0}\($0.buildNumber)", $0.newGroups) }
        )
        let adoption = try await StatsQueries.versionAdoption(on: req.db, appID: id)
        let releaseDates = try await ReleaseMarkers.dates(appID: id, on: req.db)
        let pageSummaries = summaries.prefix(Self.pageSize)
        let rows = pageSummaries.map { summary in
            VersionRow(
                appVersion: summary.appVersion,
                buildNumber: summary.buildNumber,
                crashes: summary.crashes,
                hangs: summary.hangs,
                groups: summary.groups,
                newGroups: newGroupsByVersion["\(summary.appVersion)\u{0}\(summary.buildNumber)"] ?? 0,
                firstSeen: dayString(summary.firstSeen),
                lastSeen: dayString(summary.lastSeen),
                crashesLink: "/dashboard/crashes?version=\(urlEncoded(summary.appVersion))",
                adoption: adoptionShare(adoption, version: summary.appVersion),
                released: releaseDates[summary.appVersion].map(dayString) ?? ""
            )
        }
        let context = VersionListContext(
            appName: app.name,
            appID: id.uuidString,
            versions: rows,
            versionChart: SVGChart.rows(pageSummaries.prefix(12).map {
                .init(label: "\($0.appVersion) (\($0.buildNumber))", count: $0.crashes + $0.hangs)
            }),
            page: page,
            hasNext: summaries.count > Self.pageSize,
            hasPrevious: page > 1,
            isAdmin: req.isDashboardAdmin,
            activeTab: "versions",
            navApps: try await navAppList(on: req.db),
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
        // Headline crash-free session rate from foreground termination counts
        // (normal vs abnormal); empty string when there is no denominator yet.
        let crashFreeRate: String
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
            let app = try await AppModel.find(id, on: req.db)
        else {
            throw Abort(.notFound)
        }
        let version = (try? req.query.get(String.self, at: "version")) ?? ""
        let filterVersion = version.isEmpty ? nil : version

        let sums = try await MetricsQueries.terminationSums(
            on: req.db, appID: id, version: filterVersion
        )
        let histograms = try await MetricsQueries.mergedHistograms(
            on: req.db, appID: id, version: filterVersion
        )
        let versions = try await MetricsQueries.versions(on: req.db, appID: id)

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
            crashFreeRate: sums.crashFreeRate.map { String(format: "%.2f%%", $0 * 100) } ?? "",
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
            navApps: try await navAppList(on: req.db),
            selectedAppID: id.uuidString,
            email: req.dashboardEmail,
            csrfToken: req.csrfToken()
        )
        return try await req.view.render("metrics", context)
    }

    /// Bucket-per-bar SVG histogram; labels are the bucket bounds in seconds.
    private func histogramChart(_ histogram: HistogramPayload?) -> String {
        SVGChart.columns((histogram?.buckets ?? []).map { bucket in
            .init(label: "\(seconds(bucket.lower))–\(seconds(bucket.upper)) s", count: bucket.count)
        })
    }

    private func seconds(_ value: Double) -> String {
        String(format: "%g", value)
    }

    /// Nav target for the app-agnostic "Versions" link: with exactly one
    /// registered app go straight to its versions page, otherwise send the
    /// user to the apps list to pick one.
    @Sendable
    func versionsRedirect(_ req: Request) async throws -> Response {
        let apps = try await AppModel.query(on: req.db).all()
        if apps.count == 1, let id = apps[0].id {
            return req.redirect(to: "/dashboard/apps/\(id.uuidString)/versions")
        }
        return req.redirect(to: "/dashboard/apps")
    }

    // MARK: - Apps

    struct AppRow: Codable {
        let id: String
        let name: String
        let bundleID: String
        let reportCount: Int
        let createdOn: String
        /// Install-cohort sampling as a whole percent (100 = everyone).
        let samplePercent: Int
        let symbolMaps: [SymbolMapRow]
        /// Submissions rejected for an unsupported wire schema — fielded
        /// builds whose reports are being discarded (one row per version).
        let schemaRejections: [SchemaRejectionRow]
    }

    struct SymbolMapRow: Codable {
        let version: String
        let binaries: Int
        let uploadedOn: String
    }

    struct SchemaRejectionRow: Codable {
        let schemaVersion: Int
        let count: Int
        let lastSeen: String
    }

    struct AppListContext: Codable {
        let apps: [AppRow]
        // Create-app form state: the validation error (empty when the page is
        // not a failed-submit re-render) and the submitted values, preserved.
        let formError: String
        let formName: String
        let formBundleID: String
        // Registration and key rotation are admin-only; members get the list.
        let isAdmin: Bool
        let activeTab: String
        let navApps: [NavApp]
        let selectedAppID: String
        let email: String
        let csrfToken: String
    }

    @Sendable
    func apps(_ req: Request) async throws -> View {
        try await req.view.render("apps", appListContext(req))
    }

    private func appListContext(
        _ req: Request, formError: String = "", formName: String = "", formBundleID: String = ""
    ) async throws -> AppListContext {
        let models = try await AppModel.query(on: req.db).sort(\.$name).all()
        let countsByApp = try await StatsQueries.countsByApp(on: req.db)
        let symbolMapsByApp = Dictionary(
            grouping: try await StatsQueries.symbolMapSummaries(on: req.db), by: \.appID
        )
        let rejectionsByApp = Dictionary(
            grouping: try await SchemaRejections.perApp(on: req.db), by: \.appID
        )
        let rows = models.map { model in
            AppRow(
                id: model.id?.uuidString ?? "",
                name: model.name,
                bundleID: model.bundleID,
                reportCount: model.id.flatMap { countsByApp[$0] } ?? 0,
                createdOn: dayString(model.createdOn),
                samplePercent: Int((model.sampleRate * 100).rounded()),
                symbolMaps: (model.id.flatMap { symbolMapsByApp[$0] } ?? []).map {
                    SymbolMapRow(
                        version: "\($0.appVersion) (\($0.buildNumber))",
                        binaries: $0.binaries,
                        uploadedOn: dayString($0.uploadedOn)
                    )
                },
                schemaRejections: (model.id.flatMap { rejectionsByApp[$0] } ?? []).map {
                    SchemaRejectionRow(
                        schemaVersion: $0.schemaVersion,
                        count: $0.count,
                        lastSeen: dayString($0.lastSeen)
                    )
                }
            )
        }
        return AppListContext(
            apps: rows,
            formError: formError,
            formName: formName,
            formBundleID: formBundleID,
            isAdmin: req.isDashboardAdmin,
            activeTab: "apps",
            navApps: models.map { NavApp(id: $0.id?.uuidString ?? "", name: $0.name) },
            selectedAppID: "",
            email: req.dashboardEmail,
            csrfToken: req.csrfToken()
        )
    }

    /// Registers an app from the dashboard form (roadmap #10). Validation
    /// failures re-render the apps page with a friendly error and the
    /// submitted values preserved; success redirects back to the list, where
    /// the new app's DebrisConfig.plist download link appears.
    @Sendable
    func createApp(_ req: Request) async throws -> Response {
        try requireAdmin(req)
        struct Form: Content {
            let csrfToken: String?
            let name: String?
            let bundleID: String?
        }
        let form = try req.content.decode(Form.self)
        guard req.isValidCSRF(form.csrfToken) else {
            throw Abort(.forbidden, reason: "Invalid CSRF token")
        }
        let registered: AppModel
        do {
            registered = try await AppRegistration.register(
                name: form.name ?? "", bundleID: form.bundleID ?? "", on: req.db
            )
        } catch let error as AppRegistrationError {
            let context = try await appListContext(
                req, formError: error.message,
                formName: form.name ?? "", formBundleID: form.bundleID ?? ""
            )
            // Explicitly typed: the async vs EventLoopFuture render() overloads
            // resolve differently across toolchains (see authMessage).
            let rendered: EventLoopFuture<View> = req.view.render("apps", context)
            let view = try await rendered.get()
            let response = Response(status: .badRequest, body: .init(buffer: view.data))
            response.headers.contentType = .html
            return response
        }
        return try await keyShownOnce(req, app: registered, heading: "App registered")
    }

    /// Rotates an app's ingest API key (single click, no confirmation — the
    /// form carries the warning). The old key stops working immediately;
    /// the response shows the new one, once.
    @Sendable
    func rotateKey(_ req: Request) async throws -> Response {
        try requireAdmin(req)
        struct Form: Content {
            let csrfToken: String?
        }
        let form = try? req.content.decode(Form.self)
        guard req.isValidCSRF(form?.csrfToken) else {
            throw Abort(.forbidden, reason: "Invalid CSRF token")
        }
        guard
            let id = req.parameters.get("id", as: UUID.self),
            let app = try await AppModel.find(id, on: req.db)
        else {
            throw Abort(.notFound)
        }
        try await AppRegistration.rotateKey(for: app, on: req.db)
        return try await keyShownOnce(req, app: app, heading: "Key rotated")
    }

    struct AppKeyContext: Codable {
        let heading: String
        let appName: String
        let bundleID: String
        let apiKey: String
        let plistBase64: String
        let activeTab: String
        let email: String
        let csrfToken: String
    }

    /// The show-once key page after registration or rotation. The plaintext
    /// key exists only in this response — storage holds its digest — so
    /// DebrisConfig.plist is delivered inline as a data: URI download rather
    /// than a regenerable endpoint.
    private func keyShownOnce(_ req: Request, app: AppModel, heading: String) async throws -> Response {
        let context = AppKeyContext(
            heading: heading,
            appName: app.name,
            bundleID: app.bundleID,
            apiKey: app.apiKey,
            plistBase64: Data(Self.configPlist(apiKey: app.apiKey, sampleRate: app.sampleRate).utf8).base64EncodedString(),
            activeTab: "apps",
            email: req.dashboardEmail,
            csrfToken: req.csrfToken()
        )
        // Explicitly typed: the async vs EventLoopFuture render() overloads
        // resolve differently across toolchains (see authMessage).
        let rendered: EventLoopFuture<View> = req.view.render("app-key", context)
        let view = try await rendered.get()
        let response = Response(status: .ok, body: .init(buffer: view.data))
        response.headers.contentType = .html
        return response
    }

    /// DebrisConfig.plist contents (Bunting bootstrap pattern): everything the
    /// client package needs. The sampling fraction is emitted only when the
    /// app sets one below 1 — client-enforced, so it only affects builds that
    /// bundle this plist.
    static func configPlist(apiKey: String, sampleRate: Double = 1) -> String {
        let endpoint = Environment.get("PUBLIC_BASE_URL") ?? "http://localhost:8080"
        let sampling = sampleRate < 1
            ? """

                <key>sample_rate</key>
                <real>\(sampleRate)</real>
            """
            : ""
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>endpoint_url</key>
            <string>\(endpoint)/api/v1/reports</string>
            <key>api_key</key>
            <string>\(apiKey)</string>
            <key>collects</key>
            <array>
                <string>crashes</string>
                <string>hangs</string>
                <string>memory_exceptions</string>
                <string>non_fatals</string>
                <string>metrics</string>
            </array>\(sampling)
            <!-- Optional: minimum seconds between upload drains (default
                 86400 — one drain per day; 0 uploads at every opportunity).
            <key>upload_interval</key>
            <integer>86400</integer>
            -->

        </dict>
        </plist>
        """
    }

    // MARK: - Access list (roadmap #14)

    struct AccessEntryRow: Codable {
        let id: String
        let entry: String
        let role: String
        let createdOn: String
    }

    struct AccessContext: Codable {
        let entries: [AccessEntryRow]
        let formError: String
        let formEntry: String
        let activeTab: String
        let navApps: [NavApp]
        let selectedAppID: String
        let email: String
        let csrfToken: String
    }

    private func accessContext(
        _ req: Request, formError: String = "", formEntry: String = ""
    ) async throws -> AccessContext {
        let entries = try await DashboardAccessModel.query(on: req.db)
            .sort(\.$entry).all()
        return AccessContext(
            entries: entries.map {
                AccessEntryRow(
                    id: $0.id?.uuidString ?? "",
                    entry: $0.entry,
                    role: $0.role,
                    createdOn: dayString($0.createdOn)
                )
            },
            formError: formError,
            formEntry: formEntry,
            activeTab: "access",
            navApps: try await navAppList(on: req.db),
            selectedAppID: "",
            email: req.dashboardEmail,
            csrfToken: req.csrfToken()
        )
    }

    private func accessPageResponse(
        _ req: Request, status: HTTPStatus, formError: String, formEntry: String
    ) async throws -> Response {
        // Explicitly typed: the async vs EventLoopFuture render() overloads
        // resolve differently across toolchains (see authMessage).
        let context = try await accessContext(req, formError: formError, formEntry: formEntry)
        let rendered: EventLoopFuture<View> = req.view.render("access", context)
        let view = try await rendered.get()
        let response = Response(status: status, body: .init(buffer: view.data))
        response.headers.contentType = .html
        return response
    }

    @Sendable
    func accessPage(_ req: Request) async throws -> View {
        try requireAdmin(req)
        return try await req.view.render("access", accessContext(req))
    }

    @Sendable
    func createAccessEntry(_ req: Request) async throws -> Response {
        try requireAdmin(req)
        struct Form: Content {
            let csrfToken: String?
            let entry: String?
            let role: String?
        }
        let form = try req.content.decode(Form.self)
        guard req.isValidCSRF(form.csrfToken) else {
            throw Abort(.forbidden, reason: "Invalid CSRF token")
        }
        let role = DashboardRole(rawValue: form.role ?? "") ?? .member
        do {
            try await AccessList.add(entry: form.entry ?? "", role: role, on: req.db)
        } catch let error as AccessListError {
            return try await accessPageResponse(
                req, status: .badRequest, formError: error.message, formEntry: form.entry ?? ""
            )
        }
        return req.redirect(to: "/dashboard/access")
    }

    @Sendable
    func deleteAccessEntry(_ req: Request) async throws -> Response {
        try requireAdmin(req)
        struct Form: Content {
            let csrfToken: String?
        }
        let form = try? req.content.decode(Form.self)
        guard req.isValidCSRF(form?.csrfToken) else {
            throw Abort(.forbidden, reason: "Invalid CSRF token")
        }
        guard let id = req.parameters.get("id", as: UUID.self) else {
            throw Abort(.notFound)
        }
        do {
            try await AccessList.remove(id: id, on: req.db)
        } catch let error as AccessListError {
            return try await accessPageResponse(
                req, status: .badRequest, formError: error.message, formEntry: ""
            )
        }
        return req.redirect(to: "/dashboard/access")
    }

    // MARK: - Helpers

    private func groupRows(
        _ summaries: [StatsQueries.GroupSummary], on db: Database, appID: UUID? = nil
    ) async throws -> [GroupRow] {
        let sampleIDs = summaries.map(\.sampleID)
        let samples = sampleIDs.isEmpty
            ? []
            : try await CrashReportModel.query(on: db).filter(\.$id ~~ sampleIDs).all()
        let samplesByID = Dictionary(
            uniqueKeysWithValues: samples.compactMap { model in model.id.map { ($0, model) } }
        )
        // One grouped query each for every row's 30-day series and distinct
        // users; scoped to the app when the summaries are (the single-app
        // overview).
        let dailyCounts = try await StatsQueries.perGroupDailyCounts(
            on: db, signatures: summaries.map(\.signature), appID: appID
        )
        let usersBySignature = try await StatsQueries.usersPerGroup(
            on: db, signatures: summaries.map(\.signature), appID: appID
        )
        let daysBySignature = Dictionary(grouping: dailyCounts, by: \.signature)
        return summaries.map { summary in
            let sample = samplesByID[summary.sampleID]
            let series = paddedDays(
                (daysBySignature[summary.signature] ?? [])
                    .map { StatsQueries.DayCount(day: $0.day, count: $0.count) },
                days: 30
            ).map(\.count)
            return GroupRow(
                signature: summary.signature,
                shortSignature: String(summary.signature.prefix(12)),
                kind: summary.kind,
                count: summary.count,
                versions: summary.versions,
                firstSeen: dayString(summary.firstSeen),
                lastSeen: dayString(summary.lastSeen),
                title: sample.map(self.summary(for:)) ?? summary.signature,
                state: summary.state,
                trendSpark: SVGChart.sparkline(series),
                trend: Trend.direction(of: series).rawValue,
                users: usersBySignature[summary.signature] ?? 0
            )
        }
    }

    /// Sets an app's install-cohort sampling percentage (admin-only). Client-
    /// enforced: it lands in newly issued plists, so it takes effect as builds
    /// bundling one ship. Stored as a fraction; the form speaks percent.
    @Sendable
    func setSampleRate(_ req: Request) async throws -> Response {
        try requireAdmin(req)
        struct Form: Content {
            let csrfToken: String?
            let samplePercent: Int?
        }
        let form = try req.content.decode(Form.self)
        guard req.isValidCSRF(form.csrfToken) else {
            throw Abort(.forbidden, reason: "Invalid CSRF token")
        }
        guard
            let id = req.parameters.get("id", as: UUID.self),
            let app = try await AppModel.find(id, on: req.db)
        else {
            throw Abort(.notFound)
        }
        guard let percent = form.samplePercent, (1...100).contains(percent) else {
            throw Abort(.badRequest, reason: "samplePercent must be 1...100")
        }
        app.sampleRate = Double(percent) / 100
        try await app.save(on: req.db)
        return req.redirect(to: "/dashboard/apps")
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
            let app = try await AppModel.find(id, on: req.db)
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
            appID: app.id!, appVersion: version, releasedOn: releasedOn, on: req.db
        )
        return req.redirect(to: "/dashboard/apps/\(app.id!.uuidString)/versions")
    }

    /// "62%" device share for a version, or empty when there's no token
    /// denominator yet — an em dash in the template, never a fabricated 0%.
    private func adoptionShare(
        _ adoption: (total: Int, byVersion: [String: Int]), version: String
    ) -> String {
        guard adoption.total > 0, let users = adoption.byVersion[version] else { return "" }
        return String(format: "%.0f%%", Double(users) / Double(adoption.total) * 100)
    }

    /// Percent-encodes a query-parameter value so it can't inject `&`/`=`.
    private func urlEncoded(_ value: String) -> String {
        let allowed = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=+?/#"))
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
    }

    private func summary(for model: CrashReportModel) -> String {
        switch model.kind {
        case DiagnosticKind.crash.rawValue:
            let raw = model.diagnosticRaw
            if let name = raw.objcExceptionName, name.isEmpty == false {
                return name
            }
            if let signal = model.signal {
                return "Signal \(signalName(signal)) in \(topFrame(model) ?? "unknown frame")"
            }
            return model.terminationReason ?? "Crash"
        case DiagnosticKind.hang.rawValue:
            let duration = model.hangDurationSeconds.map { String(format: "%.1fs", $0) } ?? "?"
            return "Hang (\(duration)) in \(topFrame(model) ?? "unknown frame")"
        case DiagnosticKind.cpuException.rawValue:
            return "CPU exception in \(topFrame(model) ?? "unknown frame")"
        case DiagnosticKind.diskWriteException.rawValue:
            return "Excessive disk writes in \(topFrame(model) ?? "unknown frame")"
        case DiagnosticKind.appLaunch.rawValue:
            let duration = model.diagnosticRaw.launchDurationSeconds
                .map { String(format: "%.1fs", $0) } ?? "?"
            return "Slow launch (\(duration))"
        case DiagnosticKind.memoryException.rawValue:
            return "Memory exception (OOM) in \(topFrame(model) ?? "unknown frame")"
        case DiagnosticKind.nonFatal.rawValue:
            return model.diagnosticRaw.nonFatalMessage ?? "Non-fatal"
        default:
            return model.kind
        }
    }

    private func topFrame(_ model: CrashReportModel) -> String? {
        let tree = model.callStackTree
        guard
            let frame = tree.attributedThread?.flattenedFrames.first,
            let uuid = frame.binaryUUID,
            let name = tree.binaryInfo[uuid]?.name
        else { return nil }
        return name
    }

    private func signalName(_ signal: Int) -> String {
        switch signal {
        case 4: "SIGILL"
        case 5: "SIGTRAP"
        case 6: "SIGABRT"
        case 8: "SIGFPE"
        case 9: "SIGKILL"
        case 10: "SIGBUS"
        case 11: "SIGSEGV"
        case 13: "SIGPIPE"
        default: "\(signal)"
        }
    }

    private func crashRow(_ model: CrashReportModel) -> CrashRow {
        CrashRow(
            id: model.id?.uuidString ?? "",
            kind: model.kind,
            summary: summary(for: model),
            appVersion: model.appVersion,
            osVersion: model.osVersion,
            deviceModel: model.deviceModel,
            receivedOn: dayString(model.receivedOn)
        )
    }

    private func dayString(_ date: Date) -> String {
        date.formatted(Date.ISO8601FormatStyle(dateSeparator: .dash).year().month().day())
    }

    /// Zero-pads day buckets so the 30-day chart shows gaps as gaps.
    private func paddedDays(_ counts: [StatsQueries.DayCount], days: Int) -> [SVGChart.Bar] {
        let calendar = Calendar(identifier: .gregorian)
        let today = calendar.startOfDay(for: Date())
        let countsByDay = Dictionary(
            counts.map { (calendar.startOfDay(for: $0.day), $0.count) },
            uniquingKeysWith: +
        )
        return (0..<days).reversed().compactMap { offset in
            guard let day = calendar.date(byAdding: .day, value: -offset, to: today) else { return nil }
            return SVGChart.Bar(
                label: day.formatted(Date.ISO8601FormatStyle(dateSeparator: .dash).month().day()),
                count: countsByDay[day] ?? 0
            )
        }
    }
}
