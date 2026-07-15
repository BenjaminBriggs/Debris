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
    func groups(_ req: Request) async throws -> View {
        let page = pageNumber(req)
        let state = (try? req.query.get(String.self, at: "state")) ?? ""
        let filter = StatsQueries.GroupStateFilter(rawValue: state) ?? .defaultView
        // App scope (?app=<id>): on a multi-app server the blended list is
        // rarely what triage wants. Malformed ids fall back to all apps.
        let appID = UUID(uuidString: (try? req.query.get(String.self, at: "app")) ?? "")
        // Free-text search (?q=): a group matches when any member report's
        // reason/exception/non-fatal text or stack binary names match.
        let search = ((try? req.query.get(String.self, at: "q")) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let summaries = try await StatsQueries.groups(
            on: req.db, limit: DashboardController.pageSize + 1, offset: (page - 1) * DashboardController.pageSize,
            filter: filter, appID: appID, search: search.isEmpty ? nil : search
        )
        var filterQuery = filter == .defaultView ? "" : "&state=\(urlEncoded(filter.rawValue))"
        if let appID { filterQuery += "&app=\(appID.uuidString)" }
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
            navApps: try await navAppList(on: req.db),
            selectedAppID: appID?.uuidString ?? "",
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
        let page: Int
        let hasNext: Bool
        let hasPrevious: Bool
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
            .range(((page - 1) * DashboardController.pageSize)..<(page * DashboardController.pageSize + 1))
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
        // "Only crashes on iPad" is stored but was never aggregated.
        let byDevice = try await StatsQueries.countsByColumn(
            on: req.db, column: "device_model", signature: signature
        )
        let groupState = try await StatsQueries.groupState(on: req.db, signature: signature)

        // Lazy symbolication of the sample's stack, exactly as crash detail
        // does — the group page is where most drill-downs land.
        var sampleThreads: [CrashesController.ThreadContext] = []
        if let sample {
            let binaryUUIDs = Set(
                sample.callStackTree.threads
                    .flatMap { $0.flattenedFrames.compactMap(\.binaryUUID) }
            )
            let symbolicator = try await Symbolicator.load(
                appID: sample.$app.id, binaryUUIDs: binaryUUIDs, on: req.db
            )
            sampleThreads = CallStackFormatter.threads(
                from: sample.callStackTree,
                symbolicate: symbolicator.symbol(binaryUUID:offset:)
            ).map { thread in
                CrashesController.ThreadContext(
                    title: thread.title,
                    attributed: thread.attributed,
                    frames: thread.frames.map {
                        CrashesController.FrameContext(
                            indent: min($0.depth, 40) * 12,
                            text: $0.text,
                            binaryUUID: $0.binaryUUID,
                            symbol: $0.symbol
                        )
                    }
                )
            }
        }

        let context = GroupDetailContext(
            title: sample.map(summary(for:)) ?? signature,
            signature: signature,
            count: count,
            state: groupState?.state ?? "open",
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
            crashes: members.prefix(DashboardController.pageSize).map(crashRow),
            page: page,
            hasNext: members.count > DashboardController.pageSize,
            hasPrevious: page > 1,
            activeTab: "groups",
            navApps: try await navAppList(on: req.db),
            // A signature can span apps, so the selector stays on "All".
            selectedAppID: "",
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
            let assignee: String?
            let issueURL: String?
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
            for appID in appIDs {
                try await sql.raw(
                    """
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

        try await AdminEvents.record(
            actor: req.dashboardEmail, action: "group.\(form.action)",
            target: String(signature.prefix(12)), on: req.db
        )
        return req.redirect(to: "/dashboard/groups/\(signature)")
    }
}
