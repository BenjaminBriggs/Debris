import Fluent
import XCTVapor

@testable import App

/// A booted app with the stubbed OIDC provider, for the security suites that
/// drive the real sign-in flow. Same pattern as DashboardTests'/AccessListTests'
/// helpers, factored out so new suites don't re-copy them.
final class DashboardHarness {
    static let issuer = "https://idp.test"
    static let clientID = "debris-dashboard"
    /// Mirrors configure.swift's testing default, for suites that boot a
    /// non-testing environment (which has no default).
    static let testDatabaseURL = "postgres://admin:admin123@localhost:5433/debris_test"

    let app: Application
    let stub: StubOIDCClient

    private init(app: Application, stub: StubOIDCClient) {
        self.app = app
        self.stub = stub
    }

    /// Boots `environment` with the standard test OIDC/access-list env. A
    /// production boot gets the production-required variables too; its
    /// arguments name no command, so no `serve`-only lifecycle work runs.
    static func make(
        _ environment: Environment = .testing,
        allowedEmails: String = "admin@debris.dev,@allowed.com"
    ) async throws -> DashboardHarness {
        setenv("OIDC_ISSUER", issuer, 1)
        setenv("OIDC_CLIENT_ID", clientID, 1)
        setenv("OIDC_CLIENT_SECRET", "test-secret", 1)
        setenv("DASHBOARD_ALLOWED_EMAILS", allowedEmails, 1)
        if environment == .production {
            setenv("PUBLIC_BASE_URL", "https://debris.test", 1)
            if Environment.get("DATABASE_URL") == nil {
                setenv("DATABASE_URL", testDatabaseURL, 1)
            }
        } else {
            setenv("PUBLIC_BASE_URL", "http://localhost:8080", 1)
        }
        let app = try await Application.make(environment)
        do {
            try await configure(app)
            let stub = StubOIDCClient(meta: OIDCMetadata(
                issuer: issuer,
                authorizationEndpoint: "\(issuer)/authorize",
                tokenEndpoint: "\(issuer)/token"
            ))
            app.oidcClient = stub
            try await app.autoRevert()
            try await app.autoMigrate()
            return DashboardHarness(app: app, stub: stub)
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
    }

    /// A production environment whose arguments name a non-`serve` command.
    static var production: Environment {
        Environment(name: "production", arguments: ["vapor", "harness"])
    }

    func shutdown() async throws {
        try await app.asyncShutdown()
    }

    // MARK: - OIDC flow

    func idToken(
        nonce: String, email: String, emailVerified: Bool? = true,
        aud: [String] = [DashboardHarness.clientID], azp: String? = nil
    ) -> String {
        var claims: [String: Any] = [
            "iss": Self.issuer,
            "aud": aud.count == 1 ? aud[0] as Any : aud as Any,
            "exp": Date().addingTimeInterval(300).timeIntervalSince1970,
            "nonce": nonce, "email": email,
        ]
        if let emailVerified { claims["email_verified"] = emailVerified }
        if let azp { claims["azp"] = azp }
        let header = try! JSONSerialization.data(withJSONObject: ["alg": "none", "typ": "JWT"])
        let payload = try! JSONSerialization.data(withJSONObject: claims)
        return "\(base64URL(header)).\(base64URL(payload)).sig"
    }

    private func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// GET /dashboard/login: the pre-login cookie plus the state and nonce
    /// the server put in the authorization redirect.
    func startLogin() async throws -> (cookie: String, state: String, nonce: String) {
        var cookie = ""
        var location = ""
        try await app.test(.GET, "/dashboard/login", afterResponse: { res async in
            XCTAssertEqual(res.status, .seeOther)
            cookie = res.headers.first(name: .setCookie)?.components(separatedBy: ";")[0] ?? ""
            location = res.headers.first(name: .location) ?? ""
        })
        let items = URLComponents(string: location)?.queryItems ?? []
        let state = try XCTUnwrap(items.first { $0.name == "state" }?.value)
        let nonce = try XCTUnwrap(items.first { $0.name == "nonce" }?.value)
        return (cookie, state, nonce)
    }

    struct CallbackResult {
        let status: HTTPStatus
        /// The cookie to use afterwards: a freshly minted one if the callback
        /// set it, else nil.
        let cookie: String?
        let body: String
    }

    /// Runs the callback for an already-started login with the given token.
    func callback(
        cookie: String, state: String, idToken: String
    ) async throws -> CallbackResult {
        stub.idToken = idToken
        var result = CallbackResult(status: .internalServerError, cookie: nil, body: "")
        try await app.test(
            .GET, "/dashboard/auth/callback?code=abc&state=\(state)",
            beforeRequest: { req in req.headers.replaceOrAdd(name: .cookie, value: cookie) },
            afterResponse: { res async in
                result = CallbackResult(
                    status: res.status,
                    cookie: res.headers.first(name: .setCookie)?.components(separatedBy: ";")[0],
                    body: res.body.string
                )
            }
        )
        return result
    }

    /// A full sign-in; returns the authenticated cookie or nil when refused.
    func login(email: String, emailVerified: Bool? = true) async throws -> String? {
        let (cookie, state, nonce) = try await startLogin()
        let result = try await callback(
            cookie: cookie, state: state,
            idToken: idToken(nonce: nonce, email: email, emailVerified: emailVerified)
        )
        guard result.status == .seeOther else { return nil }
        return result.cookie ?? cookie
    }

    /// The CSRF token rendered into an authenticated page's forms.
    func csrfToken(cookie: String) async throws -> String {
        var token = ""
        try await app.test(.GET, "/dashboard", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: cookie)
        }, afterResponse: { res async in
            let html = res.body.string
            if let start = html.range(of: "name=\"csrfToken\" value=\"") {
                let rest = html[start.upperBound...]
                token = rest.firstIndex(of: "\"").map { String(rest[..<$0]) } ?? ""
            }
        })
        XCTAssertFalse(token.isEmpty, "expected a CSRF token on the dashboard")
        return token
    }

    /// Number of rows in the sessions table.
    func sessionRowCount() async throws -> Int {
        try await SessionRecord.query(on: app.db).count()
    }
}
