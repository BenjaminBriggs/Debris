import Fluent
import XCTVapor

@testable import App

/// Sign-in and sign-out edges: the login page must never touch a live
/// session's expiry, every flow starts from a fresh session, and logout must
/// land somewhere that doesn't sign the user straight back in.
final class SessionLifecycleTests: DashboardTestCase {
    func storedExpiries() async throws -> [String?] {
        try await SessionRecord.query(on: app.db).all()
            .map { $0.data[DashboardAuthMiddleware.expiresKey] }
    }

    /// The bug: GET /dashboard/login wrote a one-hour expiry into an already
    /// signed-in session, so hitting it hourly kept a stolen cookie alive
    /// past the seven-day cap.
    func testLoginPageLeavesASignedInSessionAlone() async throws {
        let cookie = try await login()
        let before = try await storedExpiries()
        XCTAssertEqual(before.count, 1)

        try await app.test(.GET, "/dashboard/login", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: cookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .seeOther)
            XCTAssertEqual(res.headers.first(name: .location), "/dashboard")
            // Vapor re-sends the session cookie on every response; it must
            // still name the same session.
            if let set = res.headers.first(name: .setCookie) {
                XCTAssertEqual(set.components(separatedBy: ";")[0], cookie)
            }
        })

        let after = try await storedExpiries()
        XCTAssertEqual(after, before)
    }

    /// A signed-in session past its cap gets no extension from the login
    /// page: its row is deleted and the flow runs in a new, signed-out one.
    func testExpiredSessionGetsAFreshOneAtLogin() async throws {
        let cookie = try await login()
        for record in try await SessionRecord.query(on: app.db).all() {
            record.data[DashboardAuthMiddleware.expiresKey] = "0"
            try await record.save(on: app.db)
        }

        var fresh = ""
        try await app.test(.GET, "/dashboard/login", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: cookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .seeOther)
            XCTAssertTrue(res.headers.first(name: .location)?.hasPrefix(Self.issuer) == true)
            fresh = res.headers.first(name: .setCookie)?.components(separatedBy: ";")[0] ?? ""
        })
        XCTAssertFalse(fresh.isEmpty)
        XCTAssertNotEqual(fresh, cookie)

        let records = try await SessionRecord.query(on: app.db).all()
        XCTAssertEqual(records.count, 1, "the expired row is deleted")
        XCTAssertNil(records[0].data[DashboardAuthMiddleware.sessionKey])
        XCTAssertNil(records[0].data[DashboardAuthMiddleware.emailKey])
    }

    /// Restarting the flow replaces the session, so an older flow's state
    /// can't be completed with the newer cookie.
    func testEachLoginFlowGetsItsOwnSession() async throws {
        var first = ""
        var firstState = ""
        try await app.test(.GET, "/dashboard/login", afterResponse: { res async in
            first = res.headers.first(name: .setCookie)?.components(separatedBy: ";")[0] ?? ""
            let location = res.headers.first(name: .location) ?? ""
            firstState = URLComponents(string: location)?.queryItems?
                .first { $0.name == "state" }?.value ?? ""
        })
        var second = ""
        try await app.test(.GET, "/dashboard/login", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: first)
        }, afterResponse: { res async in
            second = res.headers.first(name: .setCookie)?.components(separatedBy: ";")[0] ?? ""
        })
        XCTAssertNotEqual(first, second)
        let rows = try await SessionRecord.query(on: app.db).count()
        XCTAssertEqual(rows, 1)

        try await app.test(.GET, "/dashboard/auth/callback?code=abc&state=\(firstState)",
            beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: second)
            }, afterResponse: { res async in
                XCTAssertEqual(res.status, .forbidden)
            })
    }

    // MARK: - Logout

    func logout(cookie: String) async throws -> String? {
        let token = try await csrfToken(cookie: cookie)
        var location: String?
        try await app.test(.POST, "/dashboard/logout", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: cookie)
            try req.content.encode(["csrfToken": token], as: .urlEncodedForm)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .seeOther)
            location = res.headers.first(name: .location)
        })
        return location
    }

    func testLogoutEndsTheIdPSessionWhenTheProviderSupportsIt() async throws {
        let cookie = try await login()
        app.oidcClient = StubOIDCClient(meta: OIDCMetadata(
            issuer: Self.issuer,
            authorizationEndpoint: "\(Self.issuer)/authorize",
            tokenEndpoint: "\(Self.issuer)/token",
            endSessionEndpoint: "\(Self.issuer)/logout?ui=compact"
        ))

        let redirect = try await logout(cookie: cookie)
        let location = try XCTUnwrap(redirect)
        let components = try XCTUnwrap(URLComponents(string: location))
        XCTAssertEqual(components.host, "idp.test")
        XCTAssertEqual(components.path, "/logout")
        let items = Dictionary(
            uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(items["ui"], "compact", "the endpoint's own query survives")
        XCTAssertEqual(items["client_id"], Self.clientID)
        XCTAssertEqual(
            items["post_logout_redirect_uri"], "http://localhost:8080/dashboard/signed-out")
    }

    /// Without an end-session endpoint, logout used to go to the login page,
    /// which bounced off the still-live IdP session and signed back in.
    func testLogoutLandsOnASignedOutPageThatStaysPut() async throws {
        let cookie = try await login()
        let location = try await logout(cookie: cookie)
        XCTAssertEqual(location, "/dashboard/signed-out")

        let rows = try await SessionRecord.query(on: app.db).count()
        XCTAssertEqual(rows, 0)
        try await app.test(.GET, "/dashboard/signed-out", afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            XCTAssertTrue(res.body.string.contains("Signed out"))
            XCTAssertTrue(res.body.string.contains(">Sign in</a>"))
            XCTAssertNil(res.headers.first(name: .setCookie))
        })
        let after = try await SessionRecord.query(on: app.db).count()
        XCTAssertEqual(after, 0, "the signed-out page creates no session")
    }

    func testProductionRequiresHTTPSOnTheEndSessionEndpoint() {
        let config = OIDCConfig(
            issuer: Self.issuer, clientID: Self.clientID, clientSecret: "s")
        let metadata = OIDCMetadata(
            issuer: Self.issuer,
            authorizationEndpoint: "\(Self.issuer)/authorize",
            tokenEndpoint: "\(Self.issuer)/token",
            endSessionEndpoint: "http://idp.test/logout"
        )
        XCTAssertThrowsError(try validateMetadata(metadata, config: config, requireHTTPS: true))
        XCTAssertNoThrow(try validateMetadata(metadata, config: config, requireHTTPS: false))
    }
}
