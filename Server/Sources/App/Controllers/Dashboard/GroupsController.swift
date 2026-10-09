import DebrisModels
import Fluent
import FluentSQL
import SQLKit
import Vapor

/// Crash groups: the list, the group detail page, and the triage POST
/// (resolve / ignore / reopen).
struct GroupsController: RouteCollection, DashboardHelpers {
    func boot(routes: RoutesBuilder) throws {
        routes.get("groups", use: groups)
        routes.get("groups", ":signature", use: groupDetail)
        routes.post("groups", ":signature", "state", use: groupTriage)
    }

    struct GroupListContext: Codable {
        let groups: [GroupRow]
        let page: Int
        let hasNext: Bool
        let hasPrevious: Bool
        let selectedState: String
        let searchQuery: String
        let filterQuery: String
        let activeTab: String
        let navApps: [NavApp]
        let selectedAppID: String
        let email: String
        let csrfToken: String
    }

    @Sendable
    func groups(_ req: Request) async throws -> Response {
        // A single-app screen: the explicit ?app=, or the only registered
        // app; with several apps and no scope, back to the Overview (the app
        // switcher).
        let navApps = try await navAppList(on: req.db)
        guard let appID = resolvedAppScope(req, navApps: navApps) else {
            return req.redirect(to: "/dashboard")
        }

        let page = pageNumber(req)
        let state = (try? req.query.get(String.self, at: "state")) ?? ""
        let filter = StatsQueries.GroupStateFilter(rawValue: state) ?? .defaultView
        // Free-text search (?q=): a group matches when any member report's
        // reason/exception/non-fatal text or stack binary names match.
        let search = ((try? req.query.get(String.self, at: "q")) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let summaries = try await StatsQueries.groups(
            on: req.db, limit: DashboardController.pageSize + 1, offset: (page - 1) * DashboardController.pageSize,
            filter: filter, appID: appID, search: search.isEmpty ? nil : search
        )
        var filterQuery = filter == .defaultView ? "" : "&state=\(urlEncoded(filter.rawValue))"
        filterQuery += "&app=\(appID.uuidString)"
        if search.isEmpty == false { filterQuery += "&q=\(urlEncoded(search))" }
        let context = GroupListContext(
            groups: try await groupRows(
                Array(summaries.prefix(DashboardController.pageSize)), on: req.db, appID: appID),
            page: page,
            hasNext: summaries.count > DashboardController.pageSize,
            hasPrevious: page > 1,
            selectedState: filter.rawValue,
            searchQuery: search,
            filterQuery: filterQuery,
            activeTab: "groups",
            navApps: navApps,
            selectedAppID: appID.uuidString,
            email: req.dashboardEmail,
            csrfToken: req.csrfToken()
        )
        // Explicitly typed and hand-built Response: the async vs
        // EventLoopFuture render()/encodeResponse() overloads resolve
        // differently across toolchains (see authMessage) — Linux 6.1
        // picks the future variants.
        let rendered: EventLoopFuture<View> = req.view.render("groups", context)
        let view = try await rendered.get()
        let response = Response(status: .ok, body: .init(buffer: view.data))
        response.headers.contentType = .html
        return response
    }

    struct GroupDetailContext: Codable {
        let title: String
        let signature: String
        let count: Int
        let state: String
        let notes: String
        let assignee: String
        let issueURL: String
        let resolvedInVersion: String
        let latestVersion: String
        let versionChart: String
        let osChart: String
        let deviceChart: String
        /// The most recent occurrence's stack — the group page is the
        /// destination of most drill-downs, so the stack lives here too.
        let sampleThreads: [CrashesController.ThreadContext]
        let sampleID: String
        let crashes: [CrashRow]
        /// Full query strings (leading "?") for the keyset pagination links;
        /// empty means the link is not shown.
        let newerQuery: String
        let olderQuery: String
        let activeTab: String
        let navApps: [NavApp]
        let selectedAppID: String
        let email: String
        let csrfToken: String
    }

    @Sendable
    func groupDetail(_ req: Request) async throws -> View {
        guard let signature = req.parameters.get("signature") else {
            throw Abort(.notFound)
        }
        let navApps = try await navAppList(on: req.db)

        // App-first display scope: the ?app= carried from the groups list,
        // else the signature's only app (the common case). A shared-signature
        // deep link with no scope falls back to a read-only global view so
        // old bookmarks keep working; triage is per app and needs a scope.
        var appID = resolvedAppScope(req, navApps: navApps)
        if appID == nil {
            let owners = try await Self.appIDs(for: signature, on: req.db)
            if owners.count == 1 {
                appID = owners[0]
            }
        }
        func scoped(_ query: QueryBuilder<CrashReportModel>) -> QueryBuilder<CrashReportModel> {
            var query = query.filter(\.$signature == signature)
            if let appID {
                query = query.filter(\.$app.$id == appID)
            }
            return query
        }

        let count = try await scoped(CrashReportModel.query(on: req.db)).count()
        guard count > 0 else {
            throw Abort(.notFound)
        }
        // Keyset pagination on (received_on, id), as on the crashes list:
        // `after` pages toward older occurrences, `before` back toward newer
        // ones (fetched nearest-first, flipped for display). An OFFSET walk
        // rescanned every earlier page of a hot group.
        let after = CrashCursor(try? req.query.get(String.self, at: "after"))
        let before = after == nil
            ? CrashCursor(try? req.query.get(String.self, at: "before")) : nil
        var membersQuery = scoped(CrashReportModel.query(on: req.db))
        if let after {
            membersQuery = membersQuery
                .filter(.sql(embed: "(received_on, id) < (\(bind: after.receivedOn), \(bind: after.id))"))
                .sort(\.$receivedOn, .descending).sort(\.$id, .descending)
        } else if let before {
            membersQuery = membersQuery
                .filter(.sql(embed: "(received_on, id) > (\(bind: before.receivedOn), \(bind: before.id))"))
                .sort(\.$receivedOn, .ascending).sort(\.$id, .ascending)
        } else {
            membersQuery = membersQuery.sort(\.$receivedOn, .descending).sort(\.$id, .descending)
        }
        let fetched = try await membersQuery.range(0..<(DashboardController.pageSize + 1)).all()
        let hasMore = fetched.count > DashboardController.pageSize
        var members = Array(fetched.prefix(DashboardController.pageSize))
        if before != nil { members.reverse() }
        let hasOlder = before != nil ? true : hasMore
        let hasNewer = before != nil ? hasMore : after != nil
        let scopeQuery = appID.map { "&app=\($0.uuidString)" } ?? ""
        func cursorQuery(_ direction: String, _ model: CrashReportModel?) -> String {
            guard let model, let id = model.id else { return "" }
            let cursor = CrashCursor(receivedOn: model.receivedOn, id: id)
            return "?\(direction)=\(cursor.encoded)\(scopeQuery)"
        }

        // A stable title across pages: the most recent occurrence in the
        // group, id breaking same-day ties.
        let sample = try await scoped(CrashReportModel.query(on: req.db))
            .sort(\.$receivedOn, .descending)
            .sort(\.$id, .descending)
            .first()

        let byVersion = try await StatsQueries.countsByColumn(
            on: req.db, column: "app_version", signature: signature, appID: appID
        )
        let byOS = try await StatsQueries.countsByColumn(
            on: req.db, column: "os_version", signature: signature, appID: appID
        )
        // "Only crashes on iPad" is stored but was never aggregated.
        let byDevice = try await StatsQueries.countsByColumn(
            on: req.db, column: "device_model", signature: signature, appID: appID
        )
        var groupState: StatsQueries.GroupStateRow?
        if let appID {
            groupState = try await StatsQueries.groupState(
                on: req.db, appID: appID, signature: signature)
        }

        // The sample's stack through the same cache as crash detail — the
        // hot group during an incident is the one being reloaded.
        var sampleThreads: [CrashesController.ThreadContext] = []
        if let sample, let sampleID = sample.id {
            sampleThreads = try await req.application.symbolicationCache
                .stacks(for: sampleID) {
                    try await CrashesController.symbolicatedStacks(for: sample, on: req.db)
                }
                .threads
        }

        let context = GroupDetailContext(
            title: sample.map(summary(for:)) ?? signature,
            signature: signature,
            count: count,
            // No state for the unscoped global view: it spans several apps'
            // separate triage rows.
            state: appID == nil ? "" : groupState?.state ?? "open",
            notes: groupState?.notes ?? "",
            assignee: groupState?.assignee ?? "",
            issueURL: groupState?.issueURL ?? "",
            resolvedInVersion: groupState?.resolvedInAppVersion ?? "",
            latestVersion: sample?.appVersion ?? "",
            versionChart: SVGChart.rows(flooredBars(byVersion)),
            osChart: SVGChart.rows(flooredBars(byOS)),
            deviceChart: SVGChart.rows(flooredBars(byDevice)),
            sampleThreads: sampleThreads,
            sampleID: sample?.id?.uuidString ?? "",
            crashes: members.map(crashRow),
            newerQuery: hasNewer ? cursorQuery("before", members.first) : "",
            olderQuery: hasOlder ? cursorQuery("after", members.last) : "",
            activeTab: "groups",
            navApps: navApps,
            selectedAppID: appID?.uuidString ?? "",
            email: req.dashboardEmail,
            csrfToken: req.csrfToken()
        )
        return try await req.view.render("group-detail", context)
    }

    /// Triage a group: resolve (optionally "in version X"), ignore, or reopen.
    /// A group is (app, signature): the action names its app (`app` form
    /// field or `?app=`) and touches only that app's row, so one app's
    /// ingest key — which can mint any non-fatal signature — can never
    /// reach another app's triage.
    @Sendable
    func groupTriage(_ req: Request) async throws -> Response {
        guard let signature = req.parameters.get("signature") else {
            throw Abort(.notFound)
        }

        struct Form: Content {
            let csrfToken: String?
            let action: String
            let app: String?
            let version: String?
            let notes: String?
            let assignee: String?
            let issueURL: String?
        }
        let form = try req.content.decode(Form.self)
        guard req.isValidCSRF(form.csrfToken) else {
            throw Abort(.forbidden, reason: "Invalid CSRF token")
        }
        let rawApp = form.app ?? (try? req.query.get(String.self, at: "app")) ?? ""
        guard let appID = UUID(uuidString: rawApp) else {
            throw Abort(.badRequest, reason: "Triage needs the group's app")
        }
        let count = try await CrashReportModel.query(on: req.db)
            .filter(\.$signature == signature)
            .filter(\.$app.$id == appID)
            .count()
        guard count > 0 else {
            throw Abort(.notFound)
        }

        func trimmedOrNil(_ value: String?) -> String? {
            let trimmed = (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }

        let statement: SQLQueryString
        switch form.action {
        case "resolve", "ignore":
            let state: GroupState = form.action == "resolve" ? .resolved : .ignored
            // "Resolved in" only makes sense for resolve; ignore clears it.
            let version = state == .resolved ? trimmedOrNil(form.version) : nil
            let notes = trimmedOrNil(form.notes)
            let assignee = trimmedOrNil(form.assignee).map { String($0.prefix(200)) }
            let issueURL = trimmedOrNil(form.issueURL)
            // The issue link renders as an anchor, so only validated https
            // URLs are accepted — never javascript: or bare text.
            if let issueURL {
                guard
                    issueURL.count <= 500,
                    let parsed = URL(string: issueURL),
                    parsed.scheme?.lowercased() == "https",
                    parsed.host?.isEmpty == false
                else {
                    throw Abort(.badRequest, reason: "issueURL must be a valid https URL")
                }
            }
            // nil → SQL NULL, matching IngestController's raw-insert idiom.
            let versionExpr: any SQLExpression = version.map { SQLBind($0) } ?? SQLLiteral.null
            let notesExpr: any SQLExpression = notes.map { SQLBind($0) } ?? SQLLiteral.null
            let assigneeExpr: any SQLExpression = assignee.map { SQLBind($0) } ?? SQLLiteral.null
            let issueExpr: any SQLExpression = issueURL.map { SQLBind($0) } ?? SQLLiteral.null
            statement = """
                INSERT INTO group_states
                    (id, app_id, signature, state, resolved_in_app_version, notes,
                     assignee, issue_url, updated_on)
                VALUES (\(bind: UUID()), \(bind: appID), \(bind: signature),
                        \(bind: state.rawValue), \(versionExpr), \(notesExpr),
                        \(assigneeExpr), \(issueExpr), CURRENT_DATE)
                ON CONFLICT (app_id, signature) DO UPDATE SET
                    state = EXCLUDED.state,
                    resolved_in_app_version = EXCLUDED.resolved_in_app_version,
                    notes = EXCLUDED.notes,
                    assignee = EXCLUDED.assignee,
                    issue_url = EXCLUDED.issue_url,
                    updated_on = EXCLUDED.updated_on
                """
        case "reopen":
            // Absence of a row = open.
            statement = """
                DELETE FROM group_states
                WHERE app_id = \(bind: appID) AND signature = \(bind: signature)
                """
        default:
            throw Abort(.badRequest)
        }

        // The state change and its audit row commit together or not at all.
        let actor = req.dashboardEmail
        try await req.db.transaction { database in
            guard let sql = database as? SQLDatabase else {
                throw Abort(.internalServerError)
            }
            try await sql.raw(statement).run()
            try await AdminEvents.record(
                actor: actor, action: "group.\(form.action)",
                target: String(signature.prefix(12)), on: database
            )
        }
        return req.redirect(to: "/dashboard/groups/\(signature)?app=\(appID.uuidString)")
    }

    /// The apps that have reports carrying this signature — the display
    /// scope fallback for group detail.
    static func appIDs(for signature: String, on db: Database) async throws -> [UUID] {
        guard let sql = db as? SQLDatabase else {
            throw Abort(.internalServerError)
        }
        struct AppIDRow: Codable {
            let appID: UUID

            enum CodingKeys: String, CodingKey {
                case appID = "app_id"
            }
        }
        return try await sql.raw(
            """
            SELECT DISTINCT app_id FROM crash_reports WHERE signature = \(bind: signature)
            """
        ).all(decoding: AppIDRow.self).map(\.appID)
    }
}
