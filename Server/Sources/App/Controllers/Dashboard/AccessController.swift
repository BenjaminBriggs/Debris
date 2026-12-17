import DebrisModels
import Fluent
import FluentSQL
import SQLKit
import Vapor

/// The dashboard access list (who may sign in, and as what role) — admin-only.
struct AccessController: RouteCollection, DashboardHelpers {
    func boot(routes: RoutesBuilder) throws {
        routes.get("access", use: accessPage)
        routes.post("access", use: createAccessEntry)
        routes.post("access", ":id", "delete", use: deleteAccessEntry)
    }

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
        let entries = try await DashboardAccessModel.query(on: req.dashboardDB)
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
            navApps: try await navAppList(on: req.dashboardDB),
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
            try await AccessList.add(entry: form.entry ?? "", role: role, on: req.dashboardDB)
        } catch let error as AccessListError {
            return try await accessPageResponse(
                req, status: .badRequest, formError: error.message, formEntry: form.entry ?? ""
            )
        }
        try await AdminEvents.record(
            actor: req.dashboardEmail, action: "access.add",
            target: "\(form.entry ?? "") (\(role.rawValue))", on: req.dashboardDB
        )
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
        // Resolve the entry text before deleting so the audit row names it.
        let entry = try await DashboardAccessModel.find(id, on: req.dashboardDB)?.entry
        do {
            try await AccessList.remove(id: id, on: req.dashboardDB)
        } catch let error as AccessListError {
            return try await accessPageResponse(
                req, status: .badRequest, formError: error.message, formEntry: ""
            )
        }
        try await AdminEvents.record(
            actor: req.dashboardEmail, action: "access.remove",
            target: entry ?? id.uuidString, on: req.dashboardDB
        )
        return req.redirect(to: "/dashboard/access")
    }
}
