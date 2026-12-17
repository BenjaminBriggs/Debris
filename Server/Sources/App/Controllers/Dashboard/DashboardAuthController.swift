import DebrisModels
import Fluent
import FluentSQL
import SQLKit
import Vapor

/// Sign-in, OIDC callback, and logout — the only dashboard routes outside
/// DashboardAuthMiddleware. Registered under the /dashboard group by
/// DashboardController.
struct DashboardAuthController: RouteCollection, DashboardHelpers {
    func boot(routes: RoutesBuilder) throws {
        routes.get("login", use: loginPage)
        routes.get("auth", "callback", use: authCallback)
        routes.post("logout", use: logout)
        routes.get("signed-out", use: signedOut)
    }

    struct AuthMessageContext: Codable {
        let heading: String
        let message: String
        /// The button under the message; the template says "Try again" when nil.
        var actionLabel: String?
    }

    static func signedOutURI() -> String {
        DashboardBaseURL.current() + "/dashboard/signed-out"
    }

    static func redirectURI() -> String {
        DashboardBaseURL.current() + "/dashboard/auth/callback"
    }

    /// Starts the OIDC flow: stores state/nonce/PKCE-verifier in the session and
    /// redirects to the provider's authorization endpoint. Renders a plain error
    /// page (no session) when auth is not configured.
    @Sendable
    func loginPage(_ req: Request) async throws -> Response {
        // Already signed in: go to the dashboard and leave the session alone.
        // Writing this flow's one-hour expiry into a live session used to
        // push its expiry out again, so a stolen cookie refreshed here hourly
        // never reached the seven-day cap.
        if req.session.data[DashboardAuthMiddleware.sessionKey] == "true",
           DashboardAuthMiddleware.isExpired(req.session.data) == false {
            return req.redirect(to: "/dashboard")
        }
        guard let config = OIDCConfig.fromEnvironment() else {
            return try await authMessage(
                req, status: .serviceUnavailable, heading: "Sign-in unavailable",
                message: "Dashboard authentication is not configured."
            )
        }
        guard let metadata = try await discover(req, config: config) else {
            return try await authMessage(
                req, status: .serviceUnavailable, heading: "Sign-in unavailable",
                message: "The identity provider's configuration failed validation."
            )
        }

        // Every sign-in starts from a fresh session, so nothing from an
        // earlier one (an expired sign-in, an abandoned flow) carries into
        // this one. The old row is deleted, not just abandoned.
        try await Self.discardSession(req)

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
        // Fixed text, never the IdP's `error` value: reflecting it would let
        // anyone put words on this origin's sign-in page via a crafted link.
        if (try? req.query.get(String.self, at: "error")) != nil {
            return try await authMessage(
                req, status: .unauthorized, heading: "Sign-in failed",
                message: "The identity provider reported an error. Please try again."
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

        guard let metadata = try await discover(req, config: config) else {
            return try await authMessage(
                req, status: .serviceUnavailable, heading: "Sign-in unavailable",
                message: "The identity provider's configuration failed validation."
            )
        }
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
            email = try validateIDToken(
                claims, config: config, expectedNonce: nonce,
                requireVerifiedEmail: try await AccessList.hasDomainEntries(on: req.db)
            )
        } catch {
            return try await authMessage(
                req, status: .unauthorized, heading: "Sign-in failed",
                message: "The identity token failed validation."
            )
        }

        // Authorization comes from the DB access list; an empty list is a
        // fresh install, where the first authenticated identity claims admin
        // (in production only with DASHBOARD_BOOTSTRAP=true).
        var role = try await AccessList.role(for: email, on: req.db)
        if role == nil, try await AccessList.isEmpty(on: req.db) {
            guard AccessList.bootstrapPermitted(in: req.application.environment) else {
                req.logger.error(
                    "Dashboard access list is empty; refusing the first-login admin bootstrap because DASHBOARD_BOOTSTRAP is not set"
                )
                return try await authMessage(
                    req, status: .forbidden, heading: "Access list not initialized",
                    // DASHBOARD_ALLOWED_EMAILS can't help here: only the migration
                    // that creates the access list reads it, and that has run.
                    message: "No one has dashboard access yet. The operator must set DASHBOARD_BOOTSTRAP=true for the first sign-in, then unset it."
                )
            }
            role = try await AccessList.bootstrapFirstAdmin(email: email, on: req.db)
            if role == .admin {
                req.logger.warning(
                    "Dashboard bootstrap: \(email) claimed admin on an empty access list. Unset DASHBOARD_BOOTSTRAP now."
                )
                try await AdminEvents.record(
                    actor: email, action: "access.bootstrap", target: email, on: req.db
                )
            }
        }
        guard role != nil else {
            return try await authMessage(
                req, status: .forbidden, heading: "Access denied",
                message: "This account is not permitted to access this dashboard."
            )
        }

        // Session fixation: clearing the ID makes the sessions middleware mint a
        // fresh session (and cookie) for the authenticated session. The
        // pre-login row is deleted outright — merely abandoning it would leave
        // it live in `_fluent_sessions` until its own expiry.
        try await Self.discardSession(req)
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

        // Ending only Debris's session left the IdP's live, and the old
        // redirect to /dashboard/login signed the user straight back in. RP-
        // initiated logout ends the IdP session too where the provider
        // supports it; either way the user lands on a page that stays put.
        // The provider must list the signed-out URL as a post-logout redirect.
        if let config = OIDCConfig.fromEnvironment(),
           let metadata = try? await discover(req, config: config),
           let endpoint = metadata.endSessionEndpoint,
           var components = URLComponents(string: endpoint) {
            components.queryItems = (components.queryItems ?? []) + [
                URLQueryItem(name: "client_id", value: config.clientID),
                URLQueryItem(name: "post_logout_redirect_uri", value: Self.signedOutURI()),
            ]
            if let url = components.url {
                return req.redirect(to: url.absoluteString)
            }
        }
        return req.redirect(to: "/dashboard/signed-out")
    }

    @Sendable
    func signedOut(_ req: Request) async throws -> Response {
        try await authMessage(
            req, status: .ok, heading: "Signed out",
            message: "You're signed out of Debris.", actionLabel: "Sign in"
        )
    }

    /// Deletes the request's session row and clears its data; the sessions
    /// middleware then mints a new ID (and cookie) for whatever is stored
    /// next. Merely abandoning the row would leave it live in
    /// `_fluent_sessions` until its own expiry.
    private static func discardSession(_ req: Request) async throws {
        if let id = req.session.id {
            try await req.application.sessions.driver.deleteSession(id, for: req).get()
        }
        req.session.id = nil
        req.session.data = .init()
    }

    /// Discovery plus `validateMetadata`; nil (logged) when the document is
    /// refused, so callers render "unavailable" instead of using its URLs.
    private func discover(_ req: Request, config: OIDCConfig) async throws -> OIDCMetadata? {
        let metadata = try await req.application.oidcClient.metadata(req, issuer: config.issuer)
        do {
            try validateMetadata(
                metadata, config: config,
                requireHTTPS: req.application.environment.isHardened
            )
            return metadata
        } catch {
            req.logger.error("OIDC discovery document rejected: \(error)")
            return nil
        }
    }

    private func authMessage(
        _ req: Request, status: HTTPStatus, heading: String, message: String,
        actionLabel: String? = nil
    ) async throws -> Response {
        // Explicitly typed: overload resolution between the async and
        // EventLoopFuture render() variants differs across toolchains.
        let rendered: EventLoopFuture<View> = req.view.render(
            "login", AuthMessageContext(heading: heading, message: message, actionLabel: actionLabel)
        )
        let view = try await rendered.get()
        let response = Response(status: status, body: .init(buffer: view.data))
        response.headers.contentType = .html
        return response
    }
}
