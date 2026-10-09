import Fluent
import XCTVapor

@testable import App

final class AccessListTests: XCTestCase {
    var app: Application!
    var stub: StubOIDCClient!

    static let issuer = "https://idp.test"
    static let clientID = "debris-dashboard"

    override func setUp() async throws {
        setenv("OIDC_ISSUER", Self.issuer, 1)
        setenv("OIDC_CLIENT_ID", Self.clientID, 1)
        setenv("OIDC_CLIENT_SECRET", "test-secret", 1)
        // Seeded (as admins) by the CreateDashboardAccess migration.
        setenv("DASHBOARD_ALLOWED_EMAILS", "admin@debris.dev,@allowed.com", 1)
        setenv("PUBLIC_BASE_URL", "http://localhost:8080", 1)
        app = try await Application.make(.testing)
        try await configure(app)
        stub = StubOIDCClient(meta: OIDCMetadata(
            issuer: Self.issuer,
            authorizationEndpoint: "\(Self.issuer)/authorize",
            tokenEndpoint: "\(Self.issuer)/token"
        ))
        app.oidcClient = stub
        try await app.autoRevert()
        try await app.autoMigrate()
    }

    override func tearDown() async throws {
        try await app.asyncShutdown()
        app = nil
        stub = nil
    }

    // MARK: - OIDC login helpers (same pattern as DashboardTests)

    func makeIDToken(nonce: String, email: String) -> String {
        let claims: [String: Any] = [
            "iss": Self.issuer, "aud": Self.clientID,
            "exp": Date().addingTimeInterval(300).timeIntervalSince1970,
            "nonce": nonce, "email": email, "email_verified": true,
        ]
        let header = try! JSONSerialization.data(withJSONObject: ["alg": "none", "typ": "JWT"])
        let payload = try! JSONSerialization.data(withJSONObject: claims)
        return "\(base64URL(header)).\(base64URL(payload)).sig"
    }

    func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Runs the stubbed OIDC flow; returns the session cookie, or nil when
    /// the callback denied access.
    func login(email: String) async throws -> String? {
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
        stub.idToken = makeIDToken(nonce: nonce, email: email)
        var authCookie: String?
        try await app.test(
            .GET, "/dashboard/auth/callback?code=abc&state=\(state)",
            beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: cookie)
            },
            afterResponse: { res async in
                guard res.status == .seeOther else { return }
                authCookie = res.headers.first(name: .setCookie)?
                    .components(separatedBy: ";")[0] ?? cookie
            }
        )
        return authCookie
    }

    func hiddenInputValue(_ name: String, in html: String) -> String {
        guard let start = html.range(of: "name=\"\(name)\" value=\"") else { return "" }
        let rest = html[start.upperBound...]
        guard let end = rest.firstIndex(of: "\"") else { return "" }
        return String(rest[..<end])
    }

    func csrfToken(cookie: String) async throws -> String {
        var token = ""
        try await app.test(.GET, "/dashboard", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: cookie)
        }, afterResponse: { res async in
            token = self.hiddenInputValue("csrfToken", in: res.body.string)
        })
        XCTAssertFalse(token.isEmpty)
        return token
    }

    func addEntry(
        _ entry: String, role: String, cookie: String, expect status: HTTPStatus = .seeOther
    ) async throws {
        let token = try await csrfToken(cookie: cookie)
        try await app.test(.POST, "/dashboard/access", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: cookie)
            try req.content.encode(
                ["csrfToken": token, "entry": entry, "role": role], as: .urlEncodedForm
            )
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, status, "add \(entry)")
        })
    }

    // MARK: - Role resolution

    func testMigrationSeedsEnvAllowlistAsAdmins() async throws {
        let role = try await AccessList.role(for: "admin@debris.dev", on: app.db)
        XCTAssertEqual(role, .admin)
        let domainRole = try await AccessList.role(for: "Anyone@Allowed.com", on: app.db)
        XCTAssertEqual(domainRole, .admin)
        let denied = try await AccessList.role(for: "intruder@example.com", on: app.db)
        XCTAssertNil(denied)
    }

    func testEmailEntryWinsOverDomainEntry() async throws {
        try await AccessList.add(entry: "viewer@allowed.com", role: .member, on: app.db)
        let role = try await AccessList.role(for: "viewer@allowed.com", on: app.db)
        XCTAssertEqual(role, .member)
        // Domain must match exactly, not as a suffix of a longer domain.
        let evil = try await AccessList.role(for: "a@evil-allowed.com", on: app.db)
        XCTAssertNil(evil)
    }

    func testEntryValidation() async throws {
        XCTAssertTrue(AccessList.isValid(entry: "a@b.com"))
        XCTAssertTrue(AccessList.isValid(entry: "@b.com"))
        XCTAssertFalse(AccessList.isValid(entry: "@"))
        XCTAssertFalse(AccessList.isValid(entry: "no-at-sign"))
        XCTAssertFalse(AccessList.isValid(entry: "@a@b"))
        XCTAssertFalse(AccessList.isValid(entry: "trailing@"))

        do {
            try await AccessList.add(entry: "admin@debris.dev", role: .member, on: app.db)
            XCTFail("duplicate accepted")
        } catch let error as AccessListError {
            XCTAssertEqual(error, .duplicateEntry("admin@debris.dev"))
        }
    }

    func testBootstrapClaimsAdminOnlyWhenListEmpty() async throws {
        let occupied = try await AccessList.bootstrapFirstAdmin(
            email: "first@example.com", on: app.db
        )
        XCTAssertNil(occupied)

        try await DashboardAccessModel.query(on: app.db).delete()
        let claimed = try await AccessList.bootstrapFirstAdmin(
            email: "First@Example.com", on: app.db
        )
        XCTAssertEqual(claimed, .admin)
        let role = try await AccessList.role(for: "first@example.com", on: app.db)
        XCTAssertEqual(role, .admin)
        // Second caller finds the list occupied.
        let second = try await AccessList.bootstrapFirstAdmin(
            email: "second@example.com", on: app.db
        )
        XCTAssertNil(second)
    }

    func testFirstLoginBootstrapsAdminViaCallback() async throws {
        // Outside production the bootstrap needs no flag (local dex, fresh
        // dev databases); AdminSafetyTests covers production's opt-in.
        try await DashboardAccessModel.query(on: app.db).delete()
        let cookie = try await login(email: "founder@example.com")
        XCTAssertNotNil(cookie)
        let role = try await AccessList.role(for: "founder@example.com", on: app.db)
        XCTAssertEqual(role, .admin)
        let events = try await AdminEvents.recent(on: app.db)
        XCTAssertTrue(events.contains { $0.action == "access.bootstrap" })
        // The claim is persisted, so the next unknown identity is denied.
        let denied = try await login(email: "second@example.com")
        XCTAssertNil(denied)
    }

    // MARK: - Admin UI

    func testAdminManagesEntriesViaDashboard() async throws {
        let cookie = try await XCTUnwrapAsync(await login(email: "admin@debris.dev"))

        try await addEntry("viewer@example.com", role: "member", cookie: cookie)
        try await app.test(.GET, "/dashboard/access", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: cookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            XCTAssertTrue(res.body.string.contains("viewer@example.com"))
        })

        // Invalid entry re-renders with the error and preserved input.
        let token = try await csrfToken(cookie: cookie)
        try await app.test(.POST, "/dashboard/access", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: cookie)
            try req.content.encode(
                ["csrfToken": token, "entry": "nonsense", "role": "member"], as: .urlEncodedForm
            )
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .badRequest)
            XCTAssertTrue(res.body.string.contains("not a valid entry"))
        })

        // Delete the member entry.
        let entry = try await XCTUnwrapAsync(
            await DashboardAccessModel.query(on: app.db)
                .filter(\.$entry == "viewer@example.com").first()
        )
        try await app.test(
            .POST, "/dashboard/access/\(entry.id!.uuidString)/delete",
            beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: cookie)
                try req.content.encode(["csrfToken": token], as: .urlEncodedForm)
            },
            afterResponse: { res async in
                XCTAssertEqual(res.status, .seeOther)
            }
        )
        let gone = try await AccessList.role(for: "viewer@example.com", on: app.db)
        XCTAssertNil(gone)
    }

    func testLastAdminEntryCannotBeRemoved() async throws {
        let cookie = try await XCTUnwrapAsync(await login(email: "admin@debris.dev"))
        let token = try await csrfToken(cookie: cookie)

        // Reduce to a single admin entry, then try to remove it.
        try await DashboardAccessModel.query(on: app.db)
            .filter(\.$entry == "@allowed.com").delete()
        let last = try await XCTUnwrapAsync(
            await DashboardAccessModel.query(on: app.db)
                .filter(\.$entry == "admin@debris.dev").first()
        )
        try await app.test(
            .POST, "/dashboard/access/\(last.id!.uuidString)/delete",
            beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: cookie)
                try req.content.encode(["csrfToken": token], as: .urlEncodedForm)
            },
            afterResponse: { res async in
                XCTAssertEqual(res.status, .badRequest)
                XCTAssertTrue(res.body.string.contains("last admin"))
            }
        )
        let stillThere = try await AccessList.role(for: "admin@debris.dev", on: app.db)
        XCTAssertEqual(stillThere, .admin)
    }

    // MARK: - Member role

    func testMemberCannotManageAccessOrApps() async throws {
        try await AccessList.add(entry: "member@example.com", role: .member, on: app.db)
        let cookie = try await XCTUnwrapAsync(await login(email: "member@example.com"))

        // Member browses, but admin surfaces 403.
        try await app.test(.GET, "/dashboard", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: cookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
        })
        try await app.test(.GET, "/dashboard/access", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: cookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .forbidden)
        })
        try await app.test(.GET, "/dashboard/ops", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: cookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .forbidden)
        })
        let token = try await csrfToken(cookie: cookie)
        try await app.test(.POST, "/dashboard/apps", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: cookie)
            try req.content.encode(
                ["csrfToken": token, "name": "X", "bundleID": "com.example.x"],
                as: .urlEncodedForm
            )
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .forbidden)
        })

        // Symbol upload via the dashboard is admin-only too.
        try await app.test(
            .POST, "/dashboard/apps/\(UUID().uuidString)/symbols",
            beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: cookie)
            },
            afterResponse: { res async in
                XCTAssertEqual(res.status, .forbidden)
            }
        )

        // The apps page hides the register form and rotate buttons.
        try await app.test(.GET, "/dashboard/apps", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: cookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            XCTAssertFalse(res.body.string.contains("Register an app"))
            XCTAssertFalse(res.body.string.contains("rotate-key"))
        })
    }

    func testRemovedEntryRevokesSessionImmediately() async throws {
        try await AccessList.add(entry: "member@example.com", role: .member, on: app.db)
        let cookie = try await XCTUnwrapAsync(await login(email: "member@example.com"))

        try await DashboardAccessModel.query(on: app.db)
            .filter(\.$entry == "member@example.com").delete()

        // The very next request bounces to login; no session-expiry wait.
        try await app.test(.GET, "/dashboard", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: cookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .seeOther)
            XCTAssertEqual(res.headers.first(name: .location), "/dashboard/login")
        })
    }

    /// XCTUnwrap over an async optional expression.
    func XCTUnwrapAsync<T>(
        _ expression: @autoclosure () async throws -> T?,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws -> T {
        let value = try await expression()
        return try XCTUnwrap(value, file: file, line: line)
    }
}
