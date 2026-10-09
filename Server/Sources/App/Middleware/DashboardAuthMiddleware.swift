import Vapor

/// OIDC-gates the dashboard. A successful authorization-code sign-in marks the
/// (signed, in-memory) session with the authenticated flag and the user's email.
struct DashboardAuthMiddleware: AsyncMiddleware {
    static let sessionKey = "debris_authenticated"
    static let emailKey = "debris_email"
    // Transient per-flow values, held in the pre-login session.
    static let stateKey = "debris_oidc_state"
    static let nonceKey = "debris_oidc_nonce"
    static let verifierKey = "debris_oidc_verifier"

    // Server-side expiry, stored in the session itself (Unix seconds). Every
    // session gets a hard lifetime: a pre-login session only needs to survive
    // one round trip to the IdP, an authenticated one is capped at seven days
    // so a stolen cookie cannot grant access indefinitely. The retention
    // scheduler purges expired rows from `_fluent_sessions`.
    static let expiresKey = "debris_expires"
    static let loginLifetime: TimeInterval = 60 * 60
    static let sessionLifetime: TimeInterval = 7 * 24 * 60 * 60

    static func expiryValue(lifetime: TimeInterval) -> String {
        String(Date().addingTimeInterval(lifetime).timeIntervalSince1970)
    }

    static func isExpired(_ data: SessionData) -> Bool {
        // No or unreadable expiry means a stale pre-TTL session: expired.
        guard let raw = data[expiresKey], let expiry = Double(raw) else { return true }
        return Date(timeIntervalSince1970: expiry) <= Date()
    }

    func respond(to request: Request, chainingTo next: AsyncResponder) async throws -> Response {
        guard
            request.session.data[Self.sessionKey] == "true",
            Self.isExpired(request.session.data) == false
        else {
            request.session.destroy()
            return request.redirect(to: "/dashboard/login")
        }
        // The role re-resolves from the access list on every request, so
        // removing an entry revokes access immediately — not at session
        // expiry, up to seven days later.
        guard
            let email = request.session.data[Self.emailKey],
            let role = try await AccessList.role(for: email, on: request.db)
        else {
            request.session.destroy()
            return request.redirect(to: "/dashboard/login")
        }
        request.storage[DashboardRoleKey.self] = role
        return try await next.respond(to: request)
    }
}

struct DashboardRoleKey: StorageKey {
    typealias Value = DashboardRole
}

extension Request {
    /// The signed-in user's email, or empty when unauthenticated.
    var dashboardEmail: String {
        session.data[DashboardAuthMiddleware.emailKey] ?? ""
    }

    /// The signed-in user's access-list role, set by DashboardAuthMiddleware.
    var isDashboardAdmin: Bool {
        storage[DashboardRoleKey.self] == .admin
    }
}

/// Vapor clears a destroyed session with `HTTPCookies.Value.expired`, which
/// isn't Secure — and browsers ignore any `__Host-` cookie (even an
/// expiring one) that isn't. Production marks the session cookie Secure and
/// host-only on the way out so logout actually clears it.
struct SecureSessionCookieMiddleware: AsyncMiddleware {
    let cookieName: String

    func respond(to request: Request, chainingTo next: AsyncResponder) async throws -> Response {
        let response = try await next.respond(to: request)
        if var cookie = response.cookies[cookieName], cookie.isSecure == false {
            cookie.isSecure = true
            cookie.isHTTPOnly = true
            cookie.path = "/"
            cookie.domain = nil
            response.cookies[cookieName] = cookie
        }
        return response
    }
}

/// Registered app-wide, outermost (configure.swift), so error responses get
/// the headers too.
///
/// - CSP: belt and braces for the "no external requests" guarantee — even
///   if a template slipped in a remote asset, the browser would refuse it.
///   `form-action` and `base-uri` don't fall back to `default-src`, so they
///   are spelled out; `frame-ancestors 'none'` is the modern X-Frame-Options.
/// - `Referrer-Policy: no-referrer`: crash-detail URLs never leak to the
///   issue tracker a triager clicks through to.
/// - `Cache-Control: no-store` on every dashboard response, so crash data and
///   the show-once key page never sit in a shared or back-button cache.
/// - HSTS in production (TLS is a deployment requirement there).
struct SecurityHeadersMiddleware: AsyncMiddleware {
    static let contentSecurityPolicy =
        "default-src 'self'; img-src 'self' data:; style-src 'self'; "
        + "frame-ancestors 'none'; form-action 'self'; base-uri 'none'"
    static let strictTransportSecurity = "max-age=31536000"

    let production: Bool

    func respond(to request: Request, chainingTo next: AsyncResponder) async throws -> Response {
        let response = try await next.respond(to: request)
        response.headers.replaceOrAdd(name: .contentSecurityPolicy, value: Self.contentSecurityPolicy)
        response.headers.replaceOrAdd(name: .xContentTypeOptions, value: "nosniff")
        response.headers.replaceOrAdd(name: .xFrameOptions, value: "DENY")
        response.headers.replaceOrAdd(name: "Referrer-Policy", value: "no-referrer")
        if request.url.path == "/dashboard" || request.url.path.hasPrefix("/dashboard/") {
            response.headers.replaceOrAdd(name: .cacheControl, value: "no-store")
        }
        if production {
            response.headers.replaceOrAdd(
                name: .strictTransportSecurity, value: Self.strictTransportSecurity
            )
        }
        return response
    }
}
