import DebrisModels
import Fluent
import FluentSQL
import SQLKit
import Vapor

/// The Apps page: registration, key rotation (show-once key + plist), and
/// install-cohort sampling — the admin surfaces for app management.
struct AppsAdminController: RouteCollection, DashboardHelpers {
    func boot(routes: RoutesBuilder) throws {
        routes.get("apps", use: apps)
        routes.post("apps", use: createApp)
        routes.post("apps", ":id", "rotate-key", use: rotateKey)
        routes.post("apps", ":id", "rotate-symbols-key", use: rotateSymbolsKey)
        // Symbol maps are far bigger than form posts: 50 MB, matching the
        // API endpoint.
        routes.on(
            .POST, "apps", ":id", "symbols",
            body: .collect(maxSize: "50mb"), use: uploadSymbols)
        routes.post("apps", ":id", "sample-rate", use: setSampleRate)
    }

    struct AppRow: Codable {
        let id: String
        let name: String
        let bundleID: String
        let reportCount: Int
        let createdOn: String
        /// Install-cohort sampling as a whole percent (100 = everyone).
        let samplePercent: Int
        /// Metrics-only sampling, "" when metrics follow `samplePercent`.
        let metricsPercent: String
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
        let models = try await AppModel.query(on: req.dashboardDB).sort(\.$name).all()
        let countsByApp = try await StatsQueries.countsByApp(on: req.dashboardDB)
        let symbolMapsByApp = Dictionary(
            grouping: try await StatsQueries.symbolMapSummaries(on: req.dashboardDB), by: \.appID
        )
        let rejectionsByApp = Dictionary(
            grouping: try await SchemaRejections.perApp(on: req.dashboardDB), by: \.appID
        )
        let rows = models.map { model in
            AppRow(
                id: model.id?.uuidString ?? "",
                name: model.name,
                bundleID: model.bundleID,
                reportCount: model.id.flatMap { countsByApp[$0] } ?? 0,
                createdOn: dayString(model.createdOn),
                samplePercent: Int((model.sampleRate * 100).rounded()),
                metricsPercent: model.metricsSampleRate.map { "\(Int(($0 * 100).rounded()))" } ?? "",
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
                name: form.name ?? "", bundleID: form.bundleID ?? "", on: req.dashboardDB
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
        try await AdminEvents.record(
            actor: req.dashboardEmail, action: "app.create",
            target: registered.bundleID, on: req.dashboardDB
        )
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
            let app = try await AppModel.find(id, on: req.dashboardDB)
        else {
            throw Abort(.notFound)
        }
        try await AppRegistration.rotateKey(for: app, on: req.dashboardDB)
        try await AdminEvents.record(
            actor: req.dashboardEmail, action: "app.rotate-key",
            target: app.bundleID, on: req.dashboardDB
        )
        return try await keyShownOnce(req, app: app, heading: "Key rotated")
    }

    /// Rotates (or first mints) an app's symbols-upload key — the CI-side
    /// secret that authorizes `POST /api/v1/symbols`. Separate from the
    /// bundled ingest key by design.
    @Sendable
    func rotateSymbolsKey(_ req: Request) async throws -> Response {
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
            let app = try await AppModel.find(id, on: req.dashboardDB)
        else {
            throw Abort(.notFound)
        }
        try await AppRegistration.rotateSymbolsKey(for: app, on: req.dashboardDB)
        try await AdminEvents.record(
            actor: req.dashboardEmail, action: "app.rotate-symbols-key",
            target: app.bundleID, on: req.dashboardDB
        )
        return try await keyShownOnce(req, app: app, heading: "Symbols key rotated")
    }

    /// Dashboard-session upload of a `debris-symbols --output` JSON payload —
    /// the browser path for when CI isn't wired up yet. Same validation and
    /// upsert as POST /api/v1/symbols; authenticated by the session (and
    /// admin role) instead of the symbols key.
    @Sendable
    func uploadSymbols(_ req: Request) async throws -> Response {
        try requireAdmin(req)
        struct Form: Content {
            let csrfToken: String?
            let payload: File?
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
        guard var buffer = form.payload?.data,
            let data = buffer.readData(length: buffer.readableBytes),
            data.isEmpty == false
        else {
            return try await appListResponse(
                req, status: .badRequest,
                formError: "Choose a symbols JSON file (debris-symbols --output symbols.json).")
        }
        let result: SymbolsController.SymbolsResponse
        do {
            result = try await SymbolsController.ingest(data: data, appID: id, on: req.dashboardDB)
        } catch let error as AbortError {
            return try await appListResponse(
                req, status: .badRequest,
                formError: "Symbols upload failed: \(error.reason)")
        }
        await req.application.symbolicationCache.bumpGeneration()
        try await AdminEvents.record(
            actor: req.dashboardEmail, action: "app.symbols-upload",
            target: "\(app.bundleID): \(result.accepted) new, \(result.updated) replaced",
            on: req.dashboardDB
        )
        return req.redirect(to: "/dashboard/apps")
    }

    /// Re-renders the apps page with a form error at the given status.
    private func appListResponse(
        _ req: Request, status: HTTPStatus, formError: String
    ) async throws -> Response {
        let context = try await appListContext(req, formError: formError)
        // Explicitly typed: the async vs EventLoopFuture render() overloads
        // resolve differently across toolchains (see authMessage).
        let rendered: EventLoopFuture<View> = req.view.render("apps", context)
        let view = try await rendered.get()
        let response = Response(status: status, body: .init(buffer: view.data))
        response.headers.contentType = .html
        return response
    }

    struct AppKeyContext: Codable {
        let heading: String
        let appName: String
        let bundleID: String
        /// Empty when only the symbols key was rotated (no plist either).
        let apiKey: String
        /// Empty when only the ingest key was rotated.
        let symbolsKey: String
        let plistBase64: String
        let activeTab: String
        let navApps: [NavApp]
        let selectedAppID: String
        let email: String
        let csrfToken: String
    }

    /// The show-once key page after registration or rotation. The plaintext
    /// keys exist only in this response — storage holds digests — so
    /// DebrisConfig.plist is delivered inline as a data: URI download rather
    /// than a regenerable endpoint.
    private func keyShownOnce(_ req: Request, app: AppModel, heading: String) async throws -> Response {
        let context = AppKeyContext(
            heading: heading,
            appName: app.name,
            bundleID: app.bundleID,
            apiKey: app.apiKey,
            symbolsKey: app.symbolsKey,
            plistBase64: app.apiKey.isEmpty
                ? ""
                : Data(AppRegistration.configPlist(for: app).utf8).base64EncodedString(),
            activeTab: "apps",
            navApps: try await navAppList(on: req.dashboardDB),
            selectedAppID: "",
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

    /// Sets an app's install-cohort sampling percentages (admin-only): one for
    /// everything, and optionally another for daily metrics alone. Client-
    /// enforced: it lands in newly issued plists, so it takes effect as builds
    /// bundling one ship. Stored as a fraction; the form speaks percent.
    @Sendable
    func setSampleRate(_ req: Request) async throws -> Response {
        try requireAdmin(req)
        struct Form: Content {
            let csrfToken: String?
            let samplePercent: Int?
            /// Text, because an empty number field decodes as no Int at all.
            let metricsPercent: String?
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
        guard let percent = form.samplePercent, (1...100).contains(percent) else {
            throw Abort(.badRequest, reason: "samplePercent must be 1...100")
        }
        // Absent = left alone; empty = back to following samplePercent.
        if let raw = form.metricsPercent?.trimmingCharacters(in: .whitespaces) {
            if raw.isEmpty {
                app.metricsSampleRate = nil
            } else if let metrics = Int(raw), (1...100).contains(metrics) {
                app.metricsSampleRate = metrics == percent ? nil : Double(metrics) / 100
            } else {
                throw Abort(.badRequest, reason: "metricsPercent must be empty or 1...100")
            }
        }
        app.sampleRate = Double(percent) / 100
        try await app.save(on: req.dashboardDB)
        try await AdminEvents.record(
            actor: req.dashboardEmail, action: "app.sample-rate",
            target: "\(app.bundleID) → \(percent)%"
                + (app.metricsSampleRate.map { ", metrics \(Int(($0 * 100).rounded()))%" } ?? ""),
            on: req.dashboardDB
        )
        return req.redirect(to: "/dashboard/apps")
    }
}
