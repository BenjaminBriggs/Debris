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
        var maxNotesLength = GroupsController.maxNotesLength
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
        // Keyset pagination on (received_on, id), as on the crashes list
        // (an OFFSET walk rescanned every earlier page of a hot group), over
        // summary columns so an undecodable row can't 500 the page.
        let after = CrashCursor(try? req.query.get(String.self, at: "after"))
        let before = after == nil
            ? CrashCursor(try? req.query.get(String.self, at: "before")) : nil
        var conditions: [SQLQueryString] = ["cr.signature = \(bind: signature)"]
        if let appID {
            conditions.append("cr.app_id = \(bind: appID)")
        }
        let memberPage = try await CrashSummaryPage.fetch(
            where: conditions, after: after, before: before,
            size: DashboardController.pageSize, on: req.db
        )
        let links = memberPage.links(filterQuery: appID.map { "&app=\($0.uuidString)" } ?? "")

        // A stable title across pages: the most recent occurrence in the
        // group, id breaking same-day ties. Its full model loads only for the
        // sample stack, and a row that no longer decodes just shows none.
        let sample = try await CrashSummaryPage.fetch(
            where: conditions, after: nil, before: nil, size: 1, on: req.db
        ).rows.first
        var sampleModel: CrashReportModel?
        if let sample {
            sampleModel = try? await CrashReportModel.find(sample.id, on: req.db)
        }

        let byVersion = try await StatsQueries.groupBreakdown(
            on: req.db, column: "app_version", signature: signature, appID: appID
        )
        let byOS = try await StatsQueries.groupBreakdown(
            on: req.db, column: "os_version", signature: signature, appID: appID
        )
        // "Only crashes on iPad" is stored but was never aggregated.
        let byDevice = try await StatsQueries.groupBreakdown(
            on: req.db, column: "device_model", signature: signature, appID: appID
        )
        var groupState: StatsQueries.GroupStateRow?
        if let appID {
            groupState = try await StatsQueries.groupState(
                on: req.db, appID: appID, signature: signature)
        }

        // The sample's stack through the same map cache as crash detail —
        // the hot group during an incident is the one being reloaded.
        var sampleThreads: [CrashesController.ThreadContext] = []
        if let sampleModel {
            sampleThreads = try await CrashesController.symbolicatedStacks(
                for: sampleModel, cache: req.application.symbolicationCache, on: req.db
            ).threads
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
            sampleID: sample?.id.uuidString ?? "",
            crashes: memberPage.rows.map(crashRow),
            newerQuery: links.newer,
            olderQuery: links.older,
            activeTab: "groups",
            navApps: navApps,
            selectedAppID: appID?.uuidString ?? "",
            email: req.dashboardEmail,
            csrfToken: req.csrfToken()
        )
        return try await req.view.render("group-detail", context)
    }

    /// Longest triage note, in characters (and 4× that in UTF-8 bytes).
    static let maxNotesLength = 4_000

    /// Triage a group: resolve (optionally "in version X"), ignore, reopen,
    /// or save its details (notes, assignee, issue link) without a state
    /// change.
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

        // What the action does to the state columns. `nil` leaves them alone
        // (save); `.some(nil)` stores NULL state, which reads as open.
        let stateChange: (state: String?, version: String?)?
        switch form.action {
        case "resolve":
            stateChange = (GroupState.resolved.rawValue, trimmedOrNil(form.version))
        case "ignore":
            stateChange = (GroupState.ignored.rawValue, nil)
        case "reopen":
            stateChange = (nil, nil)
        case "save":
            stateChange = nil
        default:
            throw Abort(.badRequest)
        }

        // Details change only when their field was submitted: an absent field
        // keeps what is stored, an empty one clears it. Every column used to
        // be overwritten, so Ignore (a form with no detail fields) and Reopen
        // (which deleted the row) erased notes, assignee and issue link.
        let notes = trimmedOrNil(form.notes)
        if let notes, WireLimits.fits(notes, Self.maxNotesLength) == false {
            throw Abort(.badRequest, reason: "Notes are limited to \(Self.maxNotesLength) characters")
        }
        let assignee = trimmedOrNil(form.assignee).map { String($0.prefix(200)) }
        let issueURL = trimmedOrNil(form.issueURL)
        // The issue link renders as an anchor, so only validated https URLs
        // are accepted — never javascript: or bare text.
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

        func bindOrNull(_ value: String?) -> any SQLExpression {
            value.map { SQLBind($0) } ?? SQLLiteral.null
        }
        // Column names below are compile-time constants, never user input.
        var updates = ["updated_on = EXCLUDED.updated_on"]
        if stateChange != nil {
            updates += [
                "state = EXCLUDED.state",
                "resolved_in_app_version = EXCLUDED.resolved_in_app_version",
            ]
        }
        if form.notes != nil { updates.append("notes = EXCLUDED.notes") }
        if form.assignee != nil { updates.append("assignee = EXCLUDED.assignee") }
        if form.issueURL != nil { updates.append("issue_url = EXCLUDED.issue_url") }

        let upsert: SQLQueryString = """
            INSERT INTO group_states
                (id, app_id, signature, state, resolved_in_app_version, notes,
                 assignee, issue_url, updated_on)
            VALUES (\(bind: UUID()), \(bind: appID), \(bind: signature),
                    \(bindOrNull(stateChange?.state)), \(bindOrNull(stateChange?.version)),
                    \(bindOrNull(notes)), \(bindOrNull(assignee)), \(bindOrNull(issueURL)),
                    CURRENT_DATE)
            ON CONFLICT (app_id, signature) DO UPDATE SET \(unsafeRaw: updates.joined(separator: ", "))
            """
        // An open group with no details needs no row: no row = open.
        let prune: SQLQueryString = """
            DELETE FROM group_states
            WHERE app_id = \(bind: appID) AND signature = \(bind: signature)
              AND state IS NULL AND notes IS NULL AND assignee IS NULL AND issue_url IS NULL
            """

        // The state change and its audit row commit together or not at all.
        let actor = req.dashboardEmail
        try await req.db.transaction { database in
            guard let sql = database as? SQLDatabase else {
                throw Abort(.internalServerError)
            }
            try await sql.raw(upsert).run()
            try await sql.raw(prune).run()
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
