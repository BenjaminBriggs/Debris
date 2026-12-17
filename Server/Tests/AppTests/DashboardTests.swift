import DebrisModels
import Fluent
import SQLKit
import XCTVapor

@testable import App

/// Fake OIDC provider so the flow can be exercised without a real IdP.
final class StubOIDCClient: OIDCClient, @unchecked Sendable {
    let meta: OIDCMetadata
    var idToken = ""
    var exchangeError: Error?

    init(meta: OIDCMetadata) { self.meta = meta }

    func metadata(_ req: Request, issuer: String) async throws -> OIDCMetadata { meta }

    func exchange(
        _ req: Request, tokenEndpoint: String, code: String,
        redirectURI: String, verifier: String, config: OIDCConfig
    ) async throws -> OIDCTokenResponse {
        if let exchangeError { throw exchangeError }
        return OIDCTokenResponse(idToken: idToken)
    }
}

final class DashboardTests: XCTestCase {
    var app: Application!
    var stub: StubOIDCClient!

    static let issuer = "https://idp.test"
    static let clientID = "debris-dashboard"

    override func setUp() async throws {
        setenv("OIDC_ISSUER", Self.issuer, 1)
        setenv("OIDC_CLIENT_ID", Self.clientID, 1)
        setenv("OIDC_CLIENT_SECRET", "test-secret", 1)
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

    func testDashboardRedirectsToLoginWhenUnauthenticated() async throws {
        try await app.test(.GET, "/dashboard") { res async in
            XCTAssertEqual(res.status, .seeOther)
            XCTAssertEqual(res.headers.first(name: .location), "/dashboard/login")
        }
    }

    // MARK: - OIDC flow helpers

    /// Builds a compact JWS (unverified) with the given claims.
    func makeIDToken(
        iss: String = DashboardTests.issuer, aud: String = DashboardTests.clientID,
        exp: Date = Date().addingTimeInterval(300),
        nonce: String, email: String = "admin@debris.dev", emailVerified: Bool? = true
    ) -> String {
        var claims: [String: Any] = [
            "iss": iss, "aud": aud, "exp": exp.timeIntervalSince1970,
            "nonce": nonce, "email": email,
        ]
        if let emailVerified { claims["email_verified"] = emailVerified }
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

    /// Drives GET /dashboard/login, returning its session cookie plus the state
    /// and nonce the server put in the authorization redirect.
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

    /// Completes a full successful sign-in, returning the authenticated cookie.
    func login(email: String = "admin@debris.dev") async throws -> String {
        let (cookie, state, nonce) = try await startLogin()
        stub.idToken = makeIDToken(nonce: nonce, email: email)
        var authCookie = cookie
        try await app.test(
            .GET, "/dashboard/auth/callback?code=abc&state=\(state)",
            beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: cookie)
            },
            afterResponse: { res async in
                XCTAssertEqual(res.status, .seeOther)
                XCTAssertEqual(res.headers.first(name: .location), "/dashboard")
                if let set = res.headers.first(name: .setCookie) {
                    authCookie = set.components(separatedBy: ";")[0]
                }
            }
        )
        return authCookie
    }

    // MARK: - Tests

    func testLoginRedirectsToProvider() async throws {
        try await app.test(.GET, "/dashboard/login", afterResponse: { res async in
            XCTAssertEqual(res.status, .seeOther)
            let location = res.headers.first(name: .location) ?? ""
            XCTAssertTrue(location.hasPrefix("\(Self.issuer)/authorize?"))
            let items = URLComponents(string: location)?.queryItems ?? []
            func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
            XCTAssertEqual(value("response_type"), "code")
            XCTAssertEqual(value("client_id"), Self.clientID)
            XCTAssertEqual(value("scope"), "openid email")
            XCTAssertEqual(value("code_challenge_method"), "S256")
            XCTAssertEqual(value("redirect_uri"), "http://localhost:8080/dashboard/auth/callback")
            XCTAssertNotNil(value("state"))
            XCTAssertNotNil(value("nonce"))
            XCTAssertNotNil(value("code_challenge"))
        })
    }

    func testMissingConfigReturns503() async throws {
        unsetenv("OIDC_CLIENT_SECRET")
        defer { setenv("OIDC_CLIENT_SECRET", "test-secret", 1) }
        try await app.test(.GET, "/dashboard/login", afterResponse: { res async in
            XCTAssertEqual(res.status, .serviceUnavailable)
        })
    }

    func testCallbackMissingStateRejected() async throws {
        try await app.test(.GET, "/dashboard/auth/callback?code=abc", afterResponse: { res async in
            XCTAssertEqual(res.status, .badRequest)
        })
    }

    func testCallbackBadStateRejected() async throws {
        let (cookie, _, nonce) = try await startLogin()
        stub.idToken = makeIDToken(nonce: nonce)
        try await app.test(
            .GET, "/dashboard/auth/callback?code=abc&state=forged",
            beforeRequest: { req in req.headers.replaceOrAdd(name: .cookie, value: cookie) },
            afterResponse: { res async in
                XCTAssertEqual(res.status, .forbidden)
            }
        )
    }

    func testDisallowedEmailRejectedNoSession() async throws {
        let (cookie, state, nonce) = try await startLogin()
        stub.idToken = makeIDToken(nonce: nonce, email: "intruder@example.com")
        var callbackCookie: String?
        try await app.test(
            .GET, "/dashboard/auth/callback?code=abc&state=\(state)",
            beforeRequest: { req in req.headers.replaceOrAdd(name: .cookie, value: cookie) },
            afterResponse: { res async in
                XCTAssertEqual(res.status, .forbidden)
                callbackCookie = res.headers.first(name: .setCookie)?.components(separatedBy: ";")[0]
            }
        )
        // No authenticated session was created: the dashboard still redirects.
        let checkCookie = callbackCookie ?? cookie
        try await app.test(.GET, "/dashboard", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: checkCookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .seeOther)
            XCTAssertEqual(res.headers.first(name: .location), "/dashboard/login")
        })
    }

    func testAllowedEmailLogsIn() async throws {
        let sessionCookie = try await login(email: "someone@allowed.com")
        try await app.test(.GET, "/dashboard", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            let body = res.body.string
            XCTAssertTrue(body.contains("Overview"))
            XCTAssertTrue(body.contains("someone@allowed.com"))
            XCTAssertEqual(
                res.headers.first(name: .contentSecurityPolicy),
                SecurityHeadersMiddleware.contentSecurityPolicy
            )
            XCTAssertTrue(
                SecurityHeadersMiddleware.contentSecurityPolicy.hasPrefix("default-src 'self';")
            )
        })
    }

    func testSessionPersistsInPostgres() async throws {
        let sessionCookie = try await login()
        // The authenticated session is a row in Postgres, not process memory.
        let count = try await SessionRecord.query(on: app.db).count()
        XCTAssertGreaterThanOrEqual(count, 1)
        XCTAssertFalse(sessionCookie.isEmpty)
    }

    func testSessionSurvivesAppRestart() async throws {
        // Simulates a deploy: sign in on one process, present the same cookie
        // to a freshly configured process sharing the database.
        let sessionCookie = try await login()

        let restarted = try await Application.make(.testing)
        try await configure(restarted)
        do {
            try await restarted.test(.GET, "/dashboard", beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
            }, afterResponse: { res async in
                XCTAssertEqual(res.status, .ok)
                XCTAssertTrue(res.body.string.contains("admin@debris.dev"))
            })
        } catch {
            try await restarted.asyncShutdown()
            throw error
        }
        try await restarted.asyncShutdown()
    }

    func testLogoutRequiresCSRFToken() async throws {
        let sessionCookie = try await login()
        // No CSRF token in the body → refused, session intact.
        try await app.test(.POST, "/dashboard/logout", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .forbidden)
        })
        try await app.test(.GET, "/dashboard", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
        })
    }

    func testLogoutWithCSRFTokenSucceeds() async throws {
        let sessionCookie = try await login()
        var token = ""
        try await app.test(.GET, "/dashboard", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
        }, afterResponse: { res async in
            token = self.hiddenInputValue("csrfToken", in: res.body.string)
        })
        XCTAssertFalse(token.isEmpty)
        try await app.test(.POST, "/dashboard/logout", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
            try req.content.encode(["csrfToken": token], as: .urlEncodedForm)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .seeOther)
            XCTAssertEqual(res.headers.first(name: .location), "/dashboard/signed-out")
        })
        // Session destroyed: the dashboard now redirects to login.
        try await app.test(.GET, "/dashboard", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .seeOther)
            XCTAssertEqual(res.headers.first(name: .location), "/dashboard/login")
        })
    }

    func testHugePageParameterDoesNotTrap() async throws {
        // page=Int.max used to overflow the offset arithmetic
        // ((page - 1) * pageSize / page * pageSize + 1) and crash the process.
        let registered = AppModel(name: "Demo", bundleID: "com.example.demo")
        try await registered.create(on: app.db)
        let stored = try await seedFixtureCrash(apiKey: registered.apiKey)
        let signature = try XCTUnwrap(stored.signature)
        let sessionCookie = try await login()

        let maxInt = String(Int.max)
        for path in [
            "/dashboard/crashes?page=\(maxInt)",
            "/dashboard/groups?page=\(maxInt)",
            "/dashboard/groups/\(signature)?page=\(maxInt)",
            "/dashboard/apps/\(registered.id!.uuidString)/versions?page=\(maxInt)",
        ] {
            try await app.test(.GET, path, beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
            }, afterResponse: { res async in
                XCTAssertEqual(res.status, .ok, "GET \(path)")
            })
        }
    }

    func testNonFatalRendersMessageAndBadgeOnCrashesList() async throws {
        let registered = AppModel(name: "Demo", bundleID: "com.example.demo")
        try await registered.create(on: app.db)
        let submission = CrashReportSubmission(reports: [CrashReport(
            appBundleID: "com.example.demo", appVersion: "1.2.0", buildNumber: "42",
            osVersion: "27.0", deviceModel: "iPhone15,3",
            windowStart: Date(timeIntervalSince1970: 1_752_000_000),
            windowEnd: Date(timeIntervalSince1970: 1_752_086_400),
            diagnostics: [Diagnostic(
                kind: .nonFatal, nonFatalMessage: "payment decode failed",
                nonFatalKey: "payment-decode",
                nonFatalContext: ["endpoint": "/v2/checkout", "status": "422"],
                callStackTree: TestFixtures.emptyTree
            )]
        )])
        let body = try CrashReportCoding.encoder().encode(submission)
        try await app.test(.POST, "/api/v1/reports", beforeRequest: { req in
            req.headers.replaceOrAdd(name: "X-API-Key", value: registered.apiKey)
            req.headers.contentType = .json
            req.body = ByteBuffer(data: body)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .accepted)
        })

        let sessionCookie = try await login()
        try await app.test(.GET, "/dashboard/crashes", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            let html = res.body.string
            XCTAssertTrue(html.contains("payment decode failed"))
            XCTAssertTrue(html.contains("kind-nonFatal"))
        })
        // The kind filter offers non-fatals alongside the MetricKit kinds.
        try await app.test(.GET, "/dashboard/crashes?kind=nonFatal", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            XCTAssertTrue(res.body.string.contains("payment decode failed"))
        })
        // The detail page shows the developer-set context pairs.
        let stored = try await XCTUnwrapAsync(await CrashReportModel.query(on: app.db).first())
        try await app.test(
            .GET, "/dashboard/crashes/\(stored.id!.uuidString)",
            beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
            },
            afterResponse: { res async in
                XCTAssertEqual(res.status, .ok)
                let html = res.body.string
                XCTAssertTrue(html.contains("endpoint"))
                XCTAssertTrue(html.contains("/v2/checkout"))
                XCTAssertTrue(html.contains("422"))
            }
        )
    }

    func testAdminSetsSampleRateAndPlistCarriesIt() async throws {
        let registered = AppModel(name: "Demo", bundleID: "com.example.demo")
        try await registered.create(on: app.db)
        let sessionCookie = try await login()
        let token = try await appsPageCSRFToken(cookie: sessionCookie)

        try await app.test(
            .POST, "/dashboard/apps/\(registered.id!.uuidString)/sample-rate",
            beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
                try req.content.encode(
                    ["csrfToken": token, "samplePercent": "10"], as: .urlEncodedForm
                )
            },
            afterResponse: { res async in
                XCTAssertEqual(res.status, .seeOther)
            }
        )
        let reloaded = try await XCTUnwrapAsync(await AppModel.find(registered.id, on: app.db))
        XCTAssertEqual(reloaded.sampleRate, 0.1)

        // Out-of-range percent rejected.
        try await app.test(
            .POST, "/dashboard/apps/\(registered.id!.uuidString)/sample-rate",
            beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
                try req.content.encode(
                    ["csrfToken": token, "samplePercent": "0"], as: .urlEncodedForm
                )
            },
            afterResponse: { res async in
                XCTAssertEqual(res.status, .badRequest)
            }
        )
    }

    func testCrashesKeysetPagination() async throws {
        let registered = AppModel(name: "Demo", bundleID: "com.example.demo")
        try await registered.create(on: app.db)
        let submission = try TestFixtures.submission()
        let report = submission.reports[0]
        let diagnostic = report.diagnostics[0]
        let today = TestFixtures.utcDay()
        let yesterday = TestFixtures.utcDay(daysAgo: 1)

        // 50 newer-day rows fill the first page exactly; 10 older-day rows
        // land on the second. deviceModel marks which day a row belongs to.
        for i in 0..<60 {
            let model = CrashReportModel(
                report: report, diagnostic: diagnostic, index: 0, appID: registered.id!
            )
            model.clientReportID = UUID()
            model.receivedOn = i < 50 ? today : yesterday
            model.deviceModel = i < 50 ? "NewDevice" : "OldDevice"
            try await model.create(on: app.db)
        }
        let sessionCookie = try await login()

        // Detail links are the row markers; pagination links carry the cursor.
        func rows(_ body: String) -> Int {
            body.components(separatedBy: "/dashboard/crashes/").count - 1
        }
        func link(_ direction: String, in body: String) -> String? {
            guard let range = body.range(
                of: "href=\"/dashboard/crashes\\?\(direction)=[^\"]+\"",
                options: .regularExpression
            ) else { return nil }
            return String(body[range].dropFirst("href=\"".count).dropLast(1))
        }

        var olderLink: String?
        try await app.test(.GET, "/dashboard/crashes", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            let body = res.body.string
            XCTAssertEqual(rows(body), 50)
            XCTAssertFalse(body.contains("<td>OldDevice</td>"))
            XCTAssertNil(link("before", in: body))
            olderLink = link("after", in: body)
        })

        var newerLink: String?
        try await app.test(.GET, try XCTUnwrap(olderLink), beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            let body = res.body.string
            XCTAssertEqual(rows(body), 10)
            XCTAssertTrue(body.contains("<td>OldDevice</td>"))
            XCTAssertFalse(body.contains("<td>NewDevice</td>"))
            XCTAssertNil(link("after", in: body), "last page offers no Older link")
            newerLink = link("before", in: body)
        })

        // Paging back up lands on the exact first-page contents again.
        try await app.test(.GET, try XCTUnwrap(newerLink), beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            let body = res.body.string
            XCTAssertEqual(rows(body), 50)
            XCTAssertFalse(body.contains("<td>OldDevice</td>"))
            XCTAssertNil(link("before", in: body), "back at the newest page")
            XCTAssertNotNil(link("after", in: body))
        })

        // Malformed cursors fall back to the first page.
        for bad in ["garbage", "123_not-a-uuid", "_", "99999999999999999999_\(UUID().uuidString)"] {
            try await app.test(.GET, "/dashboard/crashes?after=\(bad)", beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
            }, afterResponse: { res async in
                XCTAssertEqual(res.status, .ok, "after=\(bad)")
                XCTAssertEqual(rows(res.body.string), 50, "after=\(bad)")
            })
        }
    }

    func testExpiredAuthenticatedSessionRejected() async throws {
        let sessionCookie = try await login()
        // Backdate the server-side expiry: the cookie is still presented but
        // the session's hard lifetime has passed.
        for record in try await SessionRecord.query(on: app.db).all() {
            record.data[DashboardAuthMiddleware.expiresKey] = "0"
            try await record.save(on: app.db)
        }
        try await app.test(.GET, "/dashboard", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .seeOther)
            XCTAssertEqual(res.headers.first(name: .location), "/dashboard/login")
        })
    }

    func testSessionPurgeDeletesExpiredAndKeepsLiveSessions() async throws {
        // Anonymous login-page hits each mint a session row.
        for _ in 0..<3 { _ = try await startLogin() }
        let authCookie = try await login()
        // A legacy row without any expiry counts as expired.
        try await SessionRecord(key: .init(string: "legacy"), data: .init()).create(on: app.db)

        // Nothing has expired yet except the legacy row.
        let early = try await Retention.purgeExpiredSessions(on: app.db)
        XCTAssertEqual(early, 1)

        // Backdate every pre-login session; the authenticated one stays live.
        for record in try await SessionRecord.query(on: app.db).all()
        where record.data[DashboardAuthMiddleware.sessionKey] != "true" {
            record.data[DashboardAuthMiddleware.expiresKey] = "0"
            try await record.save(on: app.db)
        }
        let purged = try await Retention.purgeExpiredSessions(on: app.db)
        XCTAssertGreaterThanOrEqual(purged, 3)

        let remaining = try await SessionRecord.query(on: app.db).all()
        XCTAssertEqual(remaining.count, 1)
        XCTAssertEqual(remaining[0].data[DashboardAuthMiddleware.sessionKey], "true")

        // The live authenticated session still works after the purge.
        try await app.test(.GET, "/dashboard", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: authCookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
        })
    }

    func hiddenInputValue(_ name: String, in html: String) -> String {
        guard let start = html.range(of: "name=\"\(name)\" value=\"") else { return "" }
        let rest = html[start.upperBound...]
        guard let end = rest.firstIndex(of: "\"") else { return "" }
        return String(rest[..<end])
    }

    // MARK: - App registration (roadmap #10) and key hashing (roadmap #13)

    /// The `dbr_` key shown once on the key page (only the visible key value
    /// contains the literal prefix; the plist download is base64-encoded).
    func shownKey(in html: String) -> String {
        guard let range = html.range(
            of: "dbr_[A-Za-z0-9_-]+", options: .regularExpression
        ) else { return "" }
        return String(html[range])
    }

    /// GETs the apps page and returns the CSRF token embedded in its forms.
    func appsPageCSRFToken(cookie: String) async throws -> String {
        var token = ""
        try await app.test(.GET, "/dashboard/apps", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: cookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            token = self.hiddenInputValue("csrfToken", in: res.body.string)
        })
        XCTAssertFalse(token.isEmpty)
        return token
    }

    func testCreateAppViaDashboard() async throws {
        let sessionCookie = try await login()
        let token = try await appsPageCSRFToken(cookie: sessionCookie)

        // Inputs are trimmed; the response is the show-once key page with the
        // fresh dbr_ key and an inline data: plist download carrying it.
        var key = ""
        try await app.test(.POST, "/dashboard/apps", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
            try req.content.encode(
                ["csrfToken": token, "name": " Demo ", "bundleID": " com.example.demo "],
                as: .urlEncodedForm
            )
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            let html = res.body.string
            key = self.shownKey(in: html)
            XCTAssertTrue(key.hasPrefix("dbr_"))
            XCTAssertTrue(html.contains("data:application/x-plist;base64,"))
            let plist = AppRegistration.configPlist(apiKey: key)
            XCTAssertTrue(html.contains(Data(plist.utf8).base64EncodedString()))
        })

        // Only the digest is at rest; the plaintext never touches the row.
        let created = try await XCTUnwrapAsync(
            await AppModel.query(on: app.db).filter(\.$bundleID == "com.example.demo").first()
        )
        XCTAssertEqual(created.name, "Demo")
        XCTAssertEqual(created.apiKeyDigest, AppModel.digest(key))
        XCTAssertTrue(created.apiKey.isEmpty)

        // The shown key authenticates ingest via its digest.
        try await seedFixtureCrash(apiKey: key)

        // The apps page lists the new row; no retrievable plist link remains.
        try await app.test(.GET, "/dashboard/apps", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            let html = res.body.string
            XCTAssertTrue(html.contains("com.example.demo"))
            XCTAssertFalse(html.contains("config.plist"))
            XCTAssertFalse(html.contains(key))
        })
    }

    func testCreateAppDuplicateBundleIDRejected() async throws {
        let existing = AppModel(name: "Demo", bundleID: "com.example.demo")
        try await existing.create(on: app.db)
        let sessionCookie = try await login()
        let token = try await appsPageCSRFToken(cookie: sessionCookie)

        try await app.test(.POST, "/dashboard/apps", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
            try req.content.encode(
                ["csrfToken": token, "name": "Other", "bundleID": "com.example.demo"],
                as: .urlEncodedForm
            )
        }, afterResponse: { res async in
            // Friendly re-render: the error plus the submitted values preserved.
            XCTAssertEqual(res.status, .badRequest)
            let html = res.body.string
            XCTAssertTrue(html.contains("already registered"))
            XCTAssertTrue(html.contains("value=\"Other\""))
            XCTAssertTrue(html.contains("value=\"com.example.demo\""))
        })

        let count = try await AppModel.query(on: app.db).count()
        XCTAssertEqual(count, 1)
    }

    func testCreateAppEmptyFieldsRejected() async throws {
        let sessionCookie = try await login()
        let token = try await appsPageCSRFToken(cookie: sessionCookie)

        for form in [
            ["csrfToken": token, "name": "   ", "bundleID": "com.example.demo"],
            ["csrfToken": token, "name": "Demo", "bundleID": ""],
        ] {
            try await app.test(.POST, "/dashboard/apps", beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
                try req.content.encode(form, as: .urlEncodedForm)
            }, afterResponse: { res async in
                XCTAssertEqual(res.status, .badRequest)
                XCTAssertTrue(res.body.string.contains("must not be empty"))
            })
        }
        let count = try await AppModel.query(on: app.db).count()
        XCTAssertEqual(count, 0)
    }

    func testCreateAppMissingCSRFRejected() async throws {
        let sessionCookie = try await login()

        try await app.test(.POST, "/dashboard/apps", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
            try req.content.encode(
                ["name": "Demo", "bundleID": "com.example.demo"], as: .urlEncodedForm
            )
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .forbidden)
        })
        let count = try await AppModel.query(on: app.db).count()
        XCTAssertEqual(count, 0)
    }

    func testRotateKeyMissingCSRFRejected() async throws {
        let registered = AppModel(name: "Demo", bundleID: "com.example.demo")
        try await registered.create(on: app.db)
        let oldKey = registered.apiKey
        let sessionCookie = try await login()

        try await app.test(
            .POST, "/dashboard/apps/\(registered.id!.uuidString)/rotate-key",
            beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
            },
            afterResponse: { res async in
                XCTAssertEqual(res.status, .forbidden)
            }
        )
        let reloaded = try await XCTUnwrapAsync(await AppModel.find(registered.id, on: app.db))
        XCTAssertEqual(reloaded.apiKeyDigest, AppModel.digest(oldKey))
    }

    func testRotateKeyInvalidatesOldKeyAndShowsNewOnce() async throws {
        let registered = AppModel(name: "Demo", bundleID: "com.example.demo")
        try await registered.create(on: app.db)
        let oldKey = registered.apiKey

        // The old key ingests fine before rotation.
        try await seedFixtureCrash(apiKey: oldKey)

        let sessionCookie = try await login()
        let token = try await appsPageCSRFToken(cookie: sessionCookie)
        var newKey = ""
        try await app.test(
            .POST, "/dashboard/apps/\(registered.id!.uuidString)/rotate-key",
            beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
                try req.content.encode(["csrfToken": token], as: .urlEncodedForm)
            },
            afterResponse: { res async in
                // The show-once page carries the new key and its plist.
                XCTAssertEqual(res.status, .ok)
                let html = res.body.string
                newKey = self.shownKey(in: html)
                XCTAssertTrue(newKey.hasPrefix("dbr_"))
                XCTAssertFalse(html.contains(oldKey))
                XCTAssertTrue(html.contains("data:application/x-plist;base64,"))
            }
        )
        XCTAssertNotEqual(newKey, oldKey)

        // Only the new key's digest is at rest.
        let reloaded = try await XCTUnwrapAsync(await AppModel.find(registered.id, on: app.db))
        XCTAssertEqual(reloaded.apiKeyDigest, AppModel.digest(newKey))

        // The old key no longer authenticates against ingest.
        let body = try CrashReportCoding.encoder().encode(TestFixtures.submission())
        try await app.test(.POST, "/api/v1/reports", beforeRequest: { req in
            req.headers.replaceOrAdd(name: "X-API-Key", value: oldKey)
            req.headers.contentType = .json
            req.body = ByteBuffer(data: body)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .unauthorized)
        })

        // And the new key ingests.
        try await seedFixtureCrash(apiKey: newKey)
    }

    /// XCTUnwrap over an async optional expression.
    func XCTUnwrapAsync<T>(
        _ expression: @autoclosure () async throws -> T?,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws -> T {
        let value = try await expression()
        return try XCTUnwrap(value, file: file, line: line)
    }

    // MARK: - Symbolication

    /// Ingests the fixture crash (binary UUIDs 8EA6…, 1B4D…, C3A1…, D6E7…,
    /// AA11… at offsets 123/456/789/1024/2048) and returns the stored model.
    /// A transform hook lets a test reshape the submission before posting.
    @discardableResult
    func seedFixtureCrash(
        apiKey: String,
        transform: (inout CrashReportSubmission) -> Void = { _ in }
    ) async throws -> CrashReportModel {
        var submission = try TestFixtures.submission()
        submission.reports[0].reportID = UUID()
        transform(&submission)
        let reportID = submission.reports[0].reportID
        let body = try CrashReportCoding.encoder().encode(submission)
        try await app.test(.POST, "/api/v1/reports", beforeRequest: { req in
            req.headers.replaceOrAdd(name: "X-API-Key", value: apiKey)
            req.headers.contentType = .json
            req.body = ByteBuffer(data: body)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .accepted)
        })
        return try await CrashReportModel.query(on: app.db)
            .filter(\.$clientReportID == reportID)
            .first()!
    }

    func uploadSymbolMaps(_ json: String, apiKey: String) async throws {
        try await app.test(.POST, "/api/v1/symbols", beforeRequest: { req in
            req.headers.replaceOrAdd(name: "X-API-Key", value: apiKey)
            req.headers.contentType = .json
            req.body = ByteBuffer(string: json)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
        })
    }

    func testCrashDetailSymbolicatesFramesWithUploadedMaps() async throws {
        let registered = AppModel(name: "Demo", bundleID: "com.example.demo")
        try await registered.create(on: app.db)
        let stored = try await seedFixtureCrash(apiKey: registered.apiKey)

        // 8EA6… covers offset 123 (nearest preceding start is 100 → "crashy");
        // 1B4D…'s first symbol starts past offset 456 → plain fallback;
        // C3A1…/D6E7…/AA11… have no map at all → plain fallback.
        try await uploadSymbolMaps(
            """
            {"schemaVersion": 1, "appVersion": "1.2.0", "buildNumber": "42", "symbolMaps": [
                {"binaryUUID": "8EA6FE07-CD91-3D42-BB7A-4E3832AA9E5A", "binaryName": "DemoApp",
                 "symbols": [[0, "_start"], [100, "crashy()"], [200, "later()"]]},
                {"binaryUUID": "1B4D9B1F-3F0A-3E9B-8E4C-6C0A1F5C2D77", "binaryName": "DemoApp",
                 "symbols": [[1000, "tooLate()"]]}
            ]}
            """,
            apiKey: registered.symbolsKey
        )

        let sessionCookie = try await login()
        try await app.test(
            .GET, "/dashboard/crashes/\(stored.id!.uuidString)",
            beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
            },
            afterResponse: { res async in
                XCTAssertEqual(res.status, .ok)
                let html = res.body.string
                // Nearest-preceding hit: symbol rendered next to the raw frame.
                XCTAssertTrue(html.contains("<code>DemoApp + 0x7b</code>"))
                XCTAssertTrue(html.contains("<span class=\"symbol\">crashy()</span>"))
                // Offset before the map's first symbol: no symbol span.
                XCTAssertFalse(html.contains("tooLate()"))
                XCTAssertTrue(html.contains("<code>DemoApp + 0x1c8</code>"))
                // Unknown UUIDs keep today's exact fallback rendering.
                XCTAssertTrue(html.contains("<code>UIKitCore + 0x315</code>"))
                // Exactly one frame resolved.
                XCTAssertEqual(
                    html.components(separatedBy: "<span class=\"symbol\">").count - 1, 1
                )
            }
        )
    }

    func testCrashDetailRendersV2EnvironmentFields() async throws {
        let registered = AppModel(name: "Demo", bundleID: "com.example.demo")
        try await registered.create(on: app.db)
        // Fixture: terminationCategory badAccess, platform iOS, TestFlight
        // true, low power false, exceptionCode above Int64.max.
        let stored = try await seedFixtureCrash(apiKey: registered.apiKey)

        let sessionCookie = try await login()
        try await app.test(
            .GET, "/dashboard/crashes/\(stored.id!.uuidString)",
            beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
            },
            afterResponse: { res async in
                XCTAssertEqual(res.status, .ok)
                let html = res.body.string
                XCTAssertTrue(html.contains("badAccess"))
                XCTAssertTrue(html.contains("iOS 27.0"))
                XCTAssertTrue(html.contains("TestFlight"))
                // lowPowerModeEnabled is false → no row.
                XCTAssertFalse(html.contains("Low Power Mode"))
                // The full-width exception code renders unmangled in the raw
                // diagnostic JSON (stored via bitPattern, jsonb keeps the true value).
                XCTAssertTrue(html.contains("13835058055282163713"))
            }
        )
    }

    func testCrashDiagnosticDownloadsAsJSONForLocalSymbolication() async throws {
        let registered = AppModel(name: "Demo", bundleID: "com.example.demo")
        try await registered.create(on: app.db)
        let stored = try await seedFixtureCrash(apiKey: registered.apiKey)
        let id = stored.id!.uuidString
        let path = "/dashboard/crashes/\(id)/diagnostic.json"
        let expected = try await CrashReportModel.find(stored.id, on: app.db)?.diagnosticRaw

        // Behind the dashboard's sign-in, like the page it comes from.
        try await app.test(.GET, path) { res async in
            XCTAssertEqual(res.status, .seeOther)
            XCTAssertEqual(res.headers.first(name: .location), "/dashboard/login")
        }

        let sessionCookie = try await login()
        let withSession: (inout XCTHTTPRequest) throws -> Void = { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
        }
        try await app.test(.GET, path, beforeRequest: withSession, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            XCTAssertEqual(res.headers.first(name: .contentType), "application/json; charset=utf-8")
            XCTAssertEqual(
                res.headers.first(name: .contentDisposition), "attachment; filename=\"crash-\(id).json\"")
            // The stored wire diagnostic, which `debris-symbols symbolicate`
            // decodes: what the page's raw JSON shows, and not the report
            // around it, so no install token.
            let downloaded = try? CrashReportCoding.decoder().decode(Diagnostic.self, from: Data(res.body.string.utf8))
            XCTAssertNotNil(expected)
            XCTAssertEqual(downloaded, expected)
            XCTAssertNotNil(stored.installToken)
            XCTAssertFalse(res.body.string.contains(stored.installToken?.uuidString ?? "-"))
            XCTAssertFalse(res.body.string.contains("installToken"))
        })

        // The crash page links it, with the command to run.
        try await app.test(.GET, "/dashboard/crashes/\(id)", beforeRequest: withSession, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            XCTAssertTrue(res.body.string.contains("href=\"\(path)\""))
            XCTAssertTrue(res.body.string.contains("debris-symbols symbolicate crash-\(id).json"))
        })

        try await app.test(
            .GET, "/dashboard/crashes/\(UUID().uuidString)/diagnostic.json", beforeRequest: withSession,
            afterResponse: { res async in
                XCTAssertEqual(res.status, .notFound)
            })
    }

    func testCrashDetailRendersLowPowerModeRowWhenEnabled() async throws {
        let registered = AppModel(name: "Demo", bundleID: "com.example.demo")
        try await registered.create(on: app.db)
        let stored = try await seedFixtureCrash(apiKey: registered.apiKey) { submission in
            submission.reports[0].lowPowerModeEnabled = true
            submission.reports[0].isTestFlightApp = false
        }

        let sessionCookie = try await login()
        try await app.test(
            .GET, "/dashboard/crashes/\(stored.id!.uuidString)",
            beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
            },
            afterResponse: { res async in
                XCTAssertEqual(res.status, .ok)
                let html = res.body.string
                XCTAssertTrue(html.contains("Low Power Mode"))
                XCTAssertFalse(html.contains("TestFlight"))
            }
        )
    }

    func testMemoryExceptionKindFilterAndSummary() async throws {
        let registered = AppModel(name: "Demo", bundleID: "com.example.demo")
        try await registered.create(on: app.db)
        try await seedFixtureCrash(apiKey: registered.apiKey)
        let oom = try await seedFixtureCrash(apiKey: registered.apiKey) { submission in
            let tree = submission.reports[0].diagnostics[0].callStackTree
            submission.reports[0].diagnostics = [Diagnostic(kind: .memoryException, callStackTree: tree)]
        }
        XCTAssertEqual(oom.kind, DiagnosticKind.memoryException.rawValue)

        let sessionCookie = try await login()
        try await app.test(
            .GET, "/dashboard/crashes?kind=memoryException",
            beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
            },
            afterResponse: { res async in
                XCTAssertEqual(res.status, .ok)
                let html = res.body.string
                // memoryException appears in the kind <select> (allCases-driven)
                // and the filtered list shows only the OOM with its summary.
                XCTAssertTrue(html.contains("<option value=\"memoryException\""))
                XCTAssertTrue(html.contains("Memory exception (OOM) in DemoApp"))
                XCTAssertFalse(html.contains("Signal SIGSEGV"))
            }
        )
        try await app.test(
            .GET, "/dashboard/crashes?kind=crash",
            beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
            },
            afterResponse: { res async in
                XCTAssertEqual(res.status, .ok)
                let html = res.body.string
                XCTAssertTrue(html.contains("Signal SIGSEGV"))
                XCTAssertFalse(html.contains("Memory exception (OOM)"))
            }
        )
    }

    func testAppsPageListsSymbolMaps() async throws {
        let registered = AppModel(name: "Demo", bundleID: "com.example.demo")
        try await registered.create(on: app.db)
        let sessionCookie = try await login()

        // Empty state first: mentions the CLI.
        try await app.test(.GET, "/dashboard/apps", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            XCTAssertTrue(res.body.string.contains("debris-symbols"))
            XCTAssertTrue(res.body.string.contains("No symbol maps yet"))
        })

        try await uploadSymbolMaps(
            """
            {"schemaVersion": 1, "appVersion": "1.2.0", "buildNumber": "42", "symbolMaps": [
                {"binaryUUID": "8EA6FE07-CD91-3D42-BB7A-4E3832AA9E5A", "binaryName": "DemoApp",
                 "symbols": [[0, "_start"]]},
                {"binaryUUID": "1B4D9B1F-3F0A-3E9B-8E4C-6C0A1F5C2D77", "binaryName": "DemoKit",
                 "symbols": [[0, "_kit"]]}
            ]}
            """,
            apiKey: registered.symbolsKey
        )

        let today = Date().formatted(
            Date.ISO8601FormatStyle(dateSeparator: .dash).year().month().day()
        )
        try await app.test(.GET, "/dashboard/apps", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            let html = res.body.string
            // Version (build), binary count, and day-coarse upload date.
            XCTAssertTrue(html.contains("1.2.0 (42)"))
            XCTAssertTrue(html.contains("<td class=\"num\">2</td>"))
            XCTAssertTrue(html.contains(today))
            XCTAssertFalse(html.contains("No symbol maps uploaded"))
        })
    }

    func testSingleAppScreensDemandAnAppScope() async throws {
        let alpha = AppModel(name: "Alpha", bundleID: "com.example.demo")
        try await alpha.create(on: app.db)
        try await seedFixtureCrash(apiKey: alpha.apiKey)
        let sessionCookie = try await login()

        // One registered app: the unscoped URL serves that app directly.
        try await app.test(.GET, "/dashboard/crashes", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            XCTAssertTrue(res.body.string.contains("SIGSEGV"))
        })

        // A second app appears: unscoped Crashes/Groups/Versions bounce to
        // the Overview, which is the app switcher — never a blended list.
        let beta = AppModel(name: "Beta", bundleID: "com.example.beta")
        try await beta.create(on: app.db)
        for path in ["/dashboard/crashes", "/dashboard/groups", "/dashboard/versions"] {
            try await app.test(.GET, path, beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
            }, afterResponse: { res async in
                XCTAssertEqual(res.status, .seeOther)
                XCTAssertEqual(res.headers.first(name: .location), "/dashboard")
            })
        }

        // Secondary screens live in the More submenu, not the tab row; the
        // fleet nav carries no app-context items.
        try await app.test(.GET, "/dashboard", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            let html = res.body.string
            XCTAssertTrue(html.contains("nav-menu"))
            XCTAssertTrue(html.contains("/dashboard/digest"))
            XCTAssertTrue(html.contains("/dashboard/ops"))
            XCTAssertFalse(html.contains("nav-pill"))
            XCTAssertFalse(html.contains(">Releases</a>"))
        })
    }

    func testCrashesAndGroupsTabsScopeToTheSelectedApp() async throws {
        let alpha = AppModel(name: "Alpha", bundleID: "com.example.demo")
        try await alpha.create(on: app.db)
        let beta = AppModel(name: "Beta", bundleID: "com.example.beta")
        try await beta.create(on: app.db)

        // Both apps report the same version string — the classic interleave.
        try await seedFixtureCrash(apiKey: alpha.apiKey) { submission in
            submission.reports[0].appVersion = "1.2.0"
            submission.reports[0].diagnostics[0].terminationReason = "ALPHA-ONLY-REASON"
        }
        try await seedFixtureCrash(apiKey: beta.apiKey) { submission in
            submission.reports[0].appBundleID = "com.example.beta"
            submission.reports[0].appVersion = "1.2.0"
            submission.reports[0].diagnostics[0].signal = 6
            submission.reports[0].diagnostics[0].terminationReason = "BETA-ONLY-REASON"
        }
        let sessionCookie = try await login()

        // Unscoped blends both; scoped shows one and carries the scope in
        // the filter form and pagination base.
        try await app.test(
            .GET, "/dashboard/crashes?version=1.2.0&app=\(alpha.id!.uuidString)",
            beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
            },
            afterResponse: { res async in
                XCTAssertEqual(res.status, .ok)
                let html = res.body.string
                XCTAssertTrue(html.contains("SIGSEGV"))
                XCTAssertFalse(html.contains("SIGABRT"))
            }
        )

        try await app.test(
            .GET, "/dashboard/groups?app=\(beta.id!.uuidString)",
            beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
            },
            afterResponse: { res async in
                XCTAssertEqual(res.status, .ok)
                let html = res.body.string
                XCTAssertTrue(html.contains("SIGABRT"))
                XCTAssertFalse(html.contains("SIGSEGV"))
                // The nav is in app context: the app's name plus the
                // Crashes/Releases items, all carrying the scope.
                XCTAssertTrue(html.contains("nav-pill"))
                XCTAssertTrue(html.contains(">Beta</a>"))
                XCTAssertTrue(html.contains("/dashboard/groups?app=\(beta.id!.uuidString)"))
                XCTAssertTrue(html.contains("/dashboard/apps/\(beta.id!.uuidString)/versions"))
            }
        )
    }

    func testDeviceFilterAndGroupDeviceBreakdown() async throws {
        let registered = AppModel(name: "Demo", bundleID: "com.example.demo")
        try await registered.create(on: app.db)
        let iphone = try await seedFixtureCrash(apiKey: registered.apiKey)
        try await seedFixtureCrash(apiKey: registered.apiKey) { submission in
            submission.reports[0].deviceModel = "iPad13,4"
            submission.reports[0].diagnostics[0].signal = 6
        }
        let sessionCookie = try await login()

        // "Only crashes on iPad": filter the list down to one device model.
        try await app.test(.GET, "/dashboard/crashes?device=iPad13,4", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            let html = res.body.string
            XCTAssertTrue(html.contains("iPad13,4"))
            XCTAssertFalse(html.contains("SIGSEGV"))
        })

        // Group detail charts by device now, floored like the others.
        try await app.test(
            .GET, "/dashboard/groups/\(iphone.signature!)",
            beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
            },
            afterResponse: { res async in
                XCTAssertEqual(res.status, .ok)
                let html = res.body.string
                XCTAssertTrue(html.contains("By device"))
                XCTAssertTrue(html.contains("iPhone15,3"))
            }
        )
    }

    func testDetailPagesKeepTheAppContextNav() async throws {
        let registered = AppModel(name: "Demo", bundleID: "com.example.demo")
        try await registered.create(on: app.db)
        let stored = try await seedFixtureCrash(apiKey: registered.apiKey)
        let sessionCookie = try await login()

        // Crash detail knows its app: the nav renders the app-context items.
        try await app.test(
            .GET, "/dashboard/crashes/\(stored.id!.uuidString)",
            beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
            },
            afterResponse: { res async in
                XCTAssertEqual(res.status, .ok)
                let html = res.body.string
                XCTAssertTrue(html.contains("nav-pill"))
                XCTAssertTrue(html.contains(">Demo</a>"))
                XCTAssertTrue(html.contains(">Releases</a>"))
            }
        )
        // Group detail resolves the signature's only app when unscoped.
        try await app.test(
            .GET, "/dashboard/groups/\(stored.signature!)",
            beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
            },
            afterResponse: { res async in
                XCTAssertEqual(res.status, .ok)
                let html = res.body.string
                XCTAssertTrue(html.contains("nav-pill"))
                XCTAssertTrue(html.contains(">Demo</a>"))
            }
        )
    }

    func testTextSearchFiltersCrashesAndGroups() async throws {
        let registered = AppModel(name: "Demo", bundleID: "com.example.demo")
        try await registered.create(on: app.db)
        try await seedFixtureCrash(apiKey: registered.apiKey) { submission in
            submission.reports[0].diagnostics[0].terminationReason = "WATCHDOG timeout in checkout"
        }
        try await seedFixtureCrash(apiKey: registered.apiKey) { submission in
            submission.reports[0].diagnostics[0].signal = 6
            submission.reports[0].diagnostics[0].terminationReason = "Namespace SIGNAL"
        }
        let sessionCookie = try await login()

        // Case-insensitive match on termination reason.
        try await app.test(.GET, "/dashboard/crashes?q=watchdog", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            // The matching row is the SIGSEGV crash (its reason is the
            // WATCHDOG text; summaries render the signal form).
            let html = res.body.string
            XCTAssertTrue(html.contains("SIGSEGV"))
            XCTAssertFalse(html.contains("SIGABRT"))
        })

        // Wildcards in the query are literals, not LIKE syntax.
        try await app.test(.GET, "/dashboard/crashes?q=%25%25", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            XCTAssertTrue(res.body.string.contains("No diagnostics match"))
        })

        // Groups match when any member matches — here via a binary name
        // from the call stack, which both groups share.
        try await app.test(.GET, "/dashboard/groups?q=demoapp", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            let html = res.body.string
            XCTAssertTrue(html.contains("SIGSEGV"))
            XCTAssertTrue(html.contains("SIGABRT"))
        })
        try await app.test(.GET, "/dashboard/groups?q=watchdog+timeout", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            let html = res.body.string
            XCTAssertTrue(html.contains("SIGSEGV"))
            XCTAssertFalse(html.contains("SIGABRT"))
        })
    }

    func testAdminActionsAppearOnTheOpsPage() async throws {
        let registered = AppModel(name: "Demo", bundleID: "com.example.demo")
        try await registered.create(on: app.db)
        let sessionCookie = try await login()
        let token = try await appsPageCSRFToken(cookie: sessionCookie)

        try await app.test(
            .POST, "/dashboard/apps/\(registered.id!.uuidString)/rotate-key",
            beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
                try req.content.encode(["csrfToken": token], as: .urlEncodedForm)
            },
            afterResponse: { res async in
                XCTAssertEqual(res.status, .ok)
            }
        )

        try await app.test(.GET, "/dashboard/ops", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            let html = res.body.string
            XCTAssertTrue(html.contains("app.rotate-key"))
            XCTAssertTrue(html.contains("com.example.demo"))
            XCTAssertTrue(html.contains("admin@debris.dev"))
        })
    }

    func testReadyEndpointPingsTheDatabase() async throws {
        // /health is liveness (static); /ready proves the DB pool serves.
        try await app.test(.GET, "/api/v1/ready", afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            XCTAssertTrue(res.body.string.contains("ready"))
        })
    }

    func testOpsPageShowsRetentionOutcome() async throws {
        let sessionCookie = try await login()

        // Nothing recorded yet: the empty state names the schedule.
        try await app.test(.GET, "/dashboard/ops", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            XCTAssertTrue(res.body.string.contains("No scheduled purge"))
        })

        await Retention.runScheduledPass(days: 180, months: 6, on: app.db, logger: app.logger)

        try await app.test(.GET, "/dashboard/ops", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            let html = res.body.string
            XCTAssertTrue(html.contains("Succeeded. Purged"))
            XCTAssertFalse(html.contains("FAILED"))
        })
    }

    func testAppsPageSurfacesSchemaRejections() async throws {
        let registered = AppModel(name: "Demo", bundleID: "com.example.demo")
        try await registered.create(on: app.db)
        let sessionCookie = try await login()

        // No rejections: no warning.
        try await app.test(.GET, "/dashboard/apps", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            XCTAssertFalse(res.body.string.contains("unsupported wire schema"))
        })

        await SchemaRejections.record(on: app.db, appID: registered.id, schemaVersion: 1)
        await SchemaRejections.record(on: app.db, appID: registered.id, schemaVersion: 1)

        try await app.test(.GET, "/dashboard/apps", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            let html = res.body.string
            XCTAssertTrue(html.contains("unsupported wire schema v1"))
            XCTAssertTrue(html.contains("2 submission(s) rejected"))
        })
    }

    // MARK: - Metrics page (roadmap #2)

    /// Ingests a metrics report through the API so the page renders from the
    /// same path production data takes.
    func seedMetrics(apiKey: String, report: MetricsReport? = nil) async throws {
        let submission = TestFixtures.metricsSubmission(reports: [report ?? TestFixtures.metricsReport()])
        let body = try CrashReportCoding.encoder().encode(submission)
        try await app.test(.POST, "/api/v1/metrics", beforeRequest: { req in
            req.headers.replaceOrAdd(name: "X-API-Key", value: apiKey)
            req.headers.contentType = .json
            req.body = ByteBuffer(data: body)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .accepted)
        })
    }

    func testMetricsPageRequiresAuthentication() async throws {
        let registered = AppModel(name: "Demo", bundleID: "com.example.demo")
        try await registered.create(on: app.db)
        try await app.test(.GET, "/dashboard/apps/\(registered.id!.uuidString)/metrics") { res async in
            XCTAssertEqual(res.status, .seeOther)
            XCTAssertEqual(res.headers.first(name: .location), "/dashboard/login")
        }
    }

    func testMetricsPageRendersHistogramsTerminationsAndCrashFreeRate() async throws {
        let registered = AppModel(name: "Demo", bundleID: "com.example.demo")
        try await registered.create(on: app.db)
        try await seedMetrics(apiKey: registered.apiKey)

        let sessionCookie = try await login()
        try await app.test(
            .GET, "/dashboard/apps/\(registered.id!.uuidString)/metrics",
            beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
            },
            afterResponse: { res async in
                XCTAssertEqual(res.status, .ok)
                let html = res.body.string
                // Server-rendered SVG histograms, zero JS.
                XCTAssertTrue(html.contains("<svg"))
                XCTAssertFalse(html.contains("<script"))
                XCTAssertTrue(html.contains("Hang time"))
                XCTAssertTrue(html.contains("0.25–0.5 s"))
                // Fixture: fg normal 96, OOM 2, abnormal 4 → 98 / 102 sessions
                // = 96.078…%, truncated for display.
                XCTAssertTrue(html.contains("96.07%"))
                XCTAssertTrue(html.contains("Crash-free sessions"))
                // OOM callout: fg 2 + bg 3 — terminations, named apart from
                // the app overview's OOM *reports* (diagnostics).
                XCTAssertTrue(html.contains("Out-of-memory terminations"))
                XCTAssertTrue(html.contains("<h2>Foreground</h2>"))
                XCTAssertTrue(html.contains("<h2>Background</h2>"))
                XCTAssertTrue(html.contains("memory limit (OOM)"))
            }
        )
    }

    func testMetricsPageVersionFilter() async throws {
        let registered = AppModel(name: "Demo", bundleID: "com.example.demo")
        try await registered.create(on: app.db)
        try await seedMetrics(
            apiKey: registered.apiKey,
            report: TestFixtures.metricsReport(
                appVersion: "1.0.0",
                metrics: TestFixtures.metricsPayload(fgNormal: 50, fgMemoryLimit: 0, fgAbnormal: 50)
            )
        )
        try await seedMetrics(
            apiKey: registered.apiKey,
            report: TestFixtures.metricsReport(
                appVersion: "2.0.0",
                metrics: TestFixtures.metricsPayload(fgNormal: 99, fgMemoryLimit: 0, fgAbnormal: 1)
            )
        )

        let sessionCookie = try await login()
        try await app.test(
            .GET, "/dashboard/apps/\(registered.id!.uuidString)/metrics?version=2.0.0",
            beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
            },
            afterResponse: { res async in
                XCTAssertEqual(res.status, .ok)
                let html = res.body.string
                XCTAssertTrue(html.contains("99.00%"))
                // Both versions appear in the filter select.
                XCTAssertTrue(html.contains("value=\"1.0.0\""))
                XCTAssertTrue(html.contains("value=\"2.0.0\""))
            }
        )
    }

    func testMetricsPageEmptyStateRendersWithoutData() async throws {
        let registered = AppModel(name: "Demo", bundleID: "com.example.demo")
        try await registered.create(on: app.db)
        let sessionCookie = try await login()
        try await app.test(
            .GET, "/dashboard/apps/\(registered.id!.uuidString)/metrics",
            beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
            },
            afterResponse: { res async in
                XCTAssertEqual(res.status, .ok)
                let html = res.body.string
                XCTAssertTrue(html.contains("No data yet"))
                // No denominator → the rate renders as a dash, not 0%.
                XCTAssertFalse(html.contains("0.00%"))
            }
        )
    }

    func testAppsPageLinksToMetrics() async throws {
        let registered = AppModel(name: "Demo", bundleID: "com.example.demo")
        try await registered.create(on: app.db)
        let sessionCookie = try await login()
        try await app.test(.GET, "/dashboard/apps", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            XCTAssertTrue(res.body.string.contains(
                "/dashboard/apps/\(registered.id!.uuidString)/metrics"
            ))
        })
    }

    func testConfigPlistIncludesMetricsCollect() {
        let plist = AppRegistration.configPlist(apiKey: "dbr_example")
        XCTAssertTrue(plist.contains("<key>endpoint_url</key>"))
        XCTAssertTrue(plist.contains("/api/v1/reports"))
        XCTAssertTrue(plist.contains("<string>dbr_example</string>"))
        XCTAssertTrue(plist.contains("<string>metrics</string>"))
    }

    // MARK: - Overview (per-app health, channel split, latest release)

    /// The first `<tr>…</tr>` whose contents contain `marker`, so assertions
    /// scope to one row instead of the whole page.
    func tableRow(containing marker: String, in html: String) -> String {
        guard
            let row = html.components(separatedBy: "<tr>")
                .first(where: { $0.contains(marker) })
        else { return "" }
        return row.components(separatedBy: "</tr>")[0]
    }

    /// The overview app-health card for the named app; "" when absent.
    func overviewCard(named name: String, in html: String) -> String {
        for chunk in html.components(separatedBy: "class=\"app-row\"").dropFirst() {
            let card = chunk.components(separatedBy: "</a>")[0]
            if card.contains("<span class=\"name\">\(name)</span>") {
                return card
            }
        }
        return ""
    }

    func testOverviewCardsAreChannelHonestAndEmDashWithoutData() async throws {
        let alpha = AppModel(name: "Alpha", bundleID: "com.example.alpha")
        try await alpha.create(on: app.db)
        let bravo = AppModel(name: "Bravo", bundleID: "com.example.bravo")
        try await bravo.create(on: app.db)

        // Alpha production sessions on 1.2.0: 96 normal, 2 OOM, 4 abnormal →
        // 98 / 102 = 96.08% (red: < 98%).
        try await seedMetrics(apiKey: alpha.apiKey, report: TestFixtures.metricsReport(
            appBundleID: "com.example.alpha",
            metrics: TestFixtures.metricsPayload(fgNormal: 96, fgMemoryLimit: 2, fgAbnormal: 4)
        ))
        // Alpha TestFlight sessions: 50/50. Blended, the light would read
        // 148 / 202 = 73.27% — beta must never move the health signal.
        try await seedMetrics(apiKey: alpha.apiKey, report: TestFixtures.metricsReport(
            appBundleID: "com.example.alpha", isTestFlight: true,
            metrics: TestFixtures.metricsPayload(fgNormal: 50, fgMemoryLimit: 0, fgAbnormal: 50)
        ))
        // One crash and one OOM for Alpha: two open groups on the card.
        try await seedFixtureCrash(apiKey: alpha.apiKey) { submission in
            submission.reports[0].appBundleID = "com.example.alpha"
        }
        try await seedFixtureCrash(apiKey: alpha.apiKey) { submission in
            submission.reports[0].appBundleID = "com.example.alpha"
            let tree = submission.reports[0].diagnostics[0].callStackTree
            submission.reports[0].diagnostics = [
                Diagnostic(kind: .memoryException, callStackTree: tree)
            ]
        }

        let sessionCookie = try await login()
        try await app.test(.GET, "/dashboard", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            let html = res.body.string

            let alphaCard = self.overviewCard(named: "Alpha", in: html)
            XCTAssertFalse(alphaCard.isEmpty)
            XCTAssertTrue(alphaCard.contains("href=\"/dashboard?app=\(alpha.id!.uuidString)\""))
            // Latest release pill, and the production rate in red ink.
            XCTAssertTrue(alphaCard.contains("1.2.0 latest"))
            XCTAssertTrue(alphaCard.contains("cf danger"))
            XCTAssertTrue(alphaCard.contains("96.07%"))  // 98/102, truncated
            // TestFlight shows as its own labeled figure — never blended
            // into the headline production rate.
            XCTAssertTrue(alphaCard.contains("TestFlight <b>50.00%</b>"))
            XCTAssertFalse(html.contains("73.27%"))
            // Two open groups in the Groups tile.
            XCTAssertTrue(alphaCard.contains(">2</div>"))

            // Bravo has no data at all: the one-line "no reports yet", no rate.
            let bravoCard = self.overviewCard(named: "Bravo", in: html)
            XCTAssertFalse(bravoCard.isEmpty)
            XCTAssertTrue(bravoCard.contains("No reports yet"))
            XCTAssertFalse(bravoCard.contains("%"))
        })
    }

    func testOverviewCardGoesGreenAtThreshold() async throws {
        let registered = AppModel(name: "Demo", bundleID: "com.example.demo")
        try await registered.create(on: app.db)
        // Exactly 99.5% production crash-free on the latest release, no
        // regressed groups: the boundary is green.
        try await seedMetrics(apiKey: registered.apiKey, report: TestFixtures.metricsReport(
            metrics: TestFixtures.metricsPayload(fgNormal: 995, fgMemoryLimit: 0, fgAbnormal: 5)
        ))
        let sessionCookie = try await login()

        try await app.test(.GET, "/dashboard", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            let card = self.overviewCard(named: "Demo", in: res.body.string)
            XCTAssertTrue(card.contains("cf good"))
            XCTAssertTrue(card.contains("99.50%"))
        })
    }

    func testGroupDetailScopesToTheAppInContext() async throws {
        // Two apps share a signature (identical fixture stacks): the detail
        // page shows the app in context, not a cross-app blend.
        let alpha = AppModel(name: "Alpha", bundleID: "com.example.demo")
        try await alpha.create(on: app.db)
        let beta = AppModel(name: "Beta", bundleID: "com.example.beta")
        try await beta.create(on: app.db)
        let stored = try await seedFixtureCrash(apiKey: alpha.apiKey)
        try await seedFixtureCrash(apiKey: alpha.apiKey)
        try await seedFixtureCrash(apiKey: beta.apiKey) { submission in
            submission.reports[0].appBundleID = "com.example.beta"
        }
        let signature = stored.signature!
        let sessionCookie = try await login()

        try await app.test(
            .GET, "/dashboard/groups/\(signature)?app=\(alpha.id!.uuidString)",
            beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
            },
            afterResponse: { res async in
                XCTAssertEqual(res.status, .ok)
                let html = res.body.string
                XCTAssertTrue(html.contains("2 occurrences"))
                XCTAssertTrue(html.contains(">Alpha</a>"))
            }
        )
        try await app.test(
            .GET, "/dashboard/groups/\(signature)?app=\(beta.id!.uuidString)",
            beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
            },
            afterResponse: { res async in
                XCTAssertEqual(res.status, .ok)
                XCTAssertTrue(res.body.string.contains("1 occurrences"))
            }
        )
        // Unscoped deep link to a signature spanning apps: the global
        // fallback keeps old bookmarks working.
        try await app.test(
            .GET, "/dashboard/groups/\(signature)",
            beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
            },
            afterResponse: { res async in
                XCTAssertEqual(res.status, .ok)
                XCTAssertTrue(res.body.string.contains("3 occurrences"))
            }
        )
    }

    func testOverviewSplitsCrashCountsByChannelAndShowsTrend() async throws {
        let alpha = AppModel(name: "Alpha", bundleID: "com.example.alpha")
        try await alpha.create(on: app.db)

        // Two production crashes and one TestFlight crash, all today.
        for testFlight in [false, false, true] {
            try await seedFixtureCrash(apiKey: alpha.apiKey) { submission in
                submission.reports[0].appBundleID = "com.example.alpha"
                submission.reports[0].isTestFlightApp = testFlight
            }
        }

        let sessionCookie = try await login()
        // Crash-only apps have reports but no production sessions: the rate
        // is an em dash, never a fabricated figure from TestFlight noise —
        // and the reports trend still renders: "new", not "climbing", since
        // an app registered today has no earlier week to compare with.
        try await app.test(.GET, "/dashboard", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            let card = self.overviewCard(named: "Alpha", in: res.body.string)
            XCTAssertFalse(card.isEmpty)
            XCTAssertFalse(card.contains("No reports yet"))
            XCTAssertTrue(card.contains("&mdash;"))
            XCTAssertFalse(card.contains("cf good"))
            XCTAssertTrue(card.contains("trend-word new"))
            XCTAssertFalse(card.contains("climbing"))
        })

        // The single-app view splits channels (tile caption) and trends.
        try await app.test(.GET, "/dashboard?app=\(alpha.id!.uuidString)", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            let html = res.body.string
            XCTAssertTrue(html.contains("Plus 1 on TestFlight"))
            XCTAssertTrue(html.contains("big-trend new"))
            // Diagnostic OOM reports, not the metrics page's terminations.
            XCTAssertTrue(html.contains("Out-of-memory reports"))
            XCTAssertTrue(html.contains("Under two weeks of history to compare"))
        })
    }

    func testUsersColumnAndCrashFreeUsersFromInstallTokens() async throws {
        let registered = AppModel(name: "Demo", bundleID: "com.example.demo")
        try await registered.create(on: app.db)

        // Three active production devices; one of them crashes twice in
        // production (the fixture defaults to TestFlight — overridden here).
        let crasher = UUID()
        for token in [crasher, UUID(), UUID()] {
            try await seedMetrics(apiKey: registered.apiKey, report: TestFixtures.metricsReport(
                installToken: token, isTestFlight: false
            ))
        }
        for _ in 0..<2 {
            try await seedFixtureCrash(apiKey: registered.apiKey) { submission in
                submission.reports[0].installToken = crasher
                submission.reports[0].isTestFlightApp = false
            }
        }

        let sessionCookie = try await login()
        // Crash-free users: 1 - 1/3 = 66.66…%, truncated; production
        // tokens only.
        try await app.test(.GET, "/dashboard?app=\(registered.id!.uuidString)", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            XCTAssertTrue(res.body.string.contains("66.66%"))
        })
        // The groups list counts one distinct device, not two crashes.
        try await app.test(.GET, "/dashboard/groups", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            let row = self.tableRow(containing: "/dashboard/groups/", in: res.body.string)
            XCTAssertTrue(row.contains("<td class=\"num g-count\">2</td>"), "crash count")
            XCTAssertTrue(row.contains("<td class=\"num\">1</td>"), "distinct users")
        })
    }

    func testSingleAppOverviewRendersHeroWafflesAndTopGroups() async throws {
        let alpha = AppModel(name: "Alpha", bundleID: "com.example.alpha")
        try await alpha.create(on: app.db)

        // Production sessions: 96 normal, 2 OOM, 4 abnormal → 98 / 102 =
        // 96.08% crash-free for the hero.
        try await seedMetrics(apiKey: alpha.apiKey, report: TestFixtures.metricsReport(
            appBundleID: "com.example.alpha",
            metrics: TestFixtures.metricsPayload(fgNormal: 96, fgMemoryLimit: 2, fgAbnormal: 4)
        ))
        try await seedFixtureCrash(apiKey: alpha.apiKey) { submission in
            submission.reports[0].appBundleID = "com.example.alpha"
        }

        let sessionCookie = try await login()
        try await app.test(.GET, "/dashboard?app=\(alpha.id!.uuidString)", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            let html = res.body.string
            // The single-app template renders (not the fleet template).
            XCTAssertTrue(html.contains("class=\"card hero\""))
            XCTAssertTrue(html.contains("Alpha"))
            // Hero crash-free (production) at display size.
            XCTAssertTrue(html.contains("96.07%"))  // 98/102, truncated
            // Distribution waffles are emitted (CSP-safe inline SVG) and
            // their titles render.
            XCTAssertTrue(html.contains("waffle-wrap"))
            XCTAssertTrue(html.contains("By kind"))
            // The nav is in app context, with the app name active.
            XCTAssertTrue(html.contains("nav-app is-active"))
        })
    }

    func testOverviewLatestReleaseAttributionAndRegressedMarker() async throws {
        let registered = AppModel(name: "Demo", bundleID: "com.example.demo")
        try await registered.create(on: app.db)

        // Two versions on the same (day-coarse) date: 2.0.0 wins the stable
        // latest-version tie-break. Each version has its own metrics rate.
        try await seedFixtureCrash(apiKey: registered.apiKey)
        let latest = try await seedFixtureCrash(apiKey: registered.apiKey) { submission in
            submission.reports[0].appVersion = "2.0.0"
        }
        try await seedMetrics(apiKey: registered.apiKey, report: TestFixtures.metricsReport(
            appVersion: "1.2.0",
            metrics: TestFixtures.metricsPayload(fgNormal: 96, fgMemoryLimit: 0, fgAbnormal: 4)
        ))
        try await seedMetrics(apiKey: registered.apiKey, report: TestFixtures.metricsReport(
            appVersion: "2.0.0",
            metrics: TestFixtures.metricsPayload(fgNormal: 99, fgMemoryLimit: 0, fgAbnormal: 1)
        ))

        // Mark the group regressed, as the ingest regression flip would.
        let signature = try XCTUnwrap(latest.signature)
        let state = GroupStateModel()
        state.$app.id = registered.id!
        state.signature = signature
        state.state = GroupState.regressed.rawValue
        state.updatedOn = Date()
        try await state.create(on: app.db)

        let sessionCookie = try await login()
        try await app.test(.GET, "/dashboard", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            let card = self.overviewCard(named: "Demo", in: res.body.string)
            XCTAssertFalse(card.isEmpty)
            // The card pins the latest version only, and a regression in it
            // raises the red badge no matter how good the rate is.
            XCTAssertTrue(card.contains("2.0.0 latest"))
            XCTAssertFalse(card.contains("1.2.0 latest"))
            XCTAssertTrue(card.contains("badge-regressed"))
            XCTAssertTrue(card.contains("regressed 1"))
            // The headline rate is the app-wide production blend (97.50%
            // here), never the TestFlight-tainted figure.
            XCTAssertTrue(card.contains("97.50%"))
            XCTAssertFalse(card.contains("96.00%"))
        })
    }

    func testOverviewRegressedHeroIsFleetWide() async throws {
        let registered = AppModel(name: "Demo", bundleID: "com.example.demo")
        try await registered.create(on: app.db)

        // The regressed group lives only on 1.2.0; a metrics report makes
        // 2.0.0 the app's latest version. The hero total is fleet-wide, so a
        // regression outside the latest-release rows still counts.
        let stored = try await seedFixtureCrash(apiKey: registered.apiKey)
        try await seedMetrics(apiKey: registered.apiKey, report: TestFixtures.metricsReport(
            appVersion: "2.0.0"
        ))

        let state = GroupStateModel()
        state.$app.id = registered.id!
        state.signature = try XCTUnwrap(stored.signature)
        state.state = GroupState.regressed.rawValue
        state.updatedOn = Date()
        try await state.create(on: app.db)

        let sessionCookie = try await login()
        try await app.test(.GET, "/dashboard", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            let html = res.body.string
            // 2.0.0 is the latest release (no crashes there), yet the fleet
            // strip counts the old version's regression.
            XCTAssertTrue(self.overviewCard(named: "Demo", in: html).contains("2.0.0 latest"))
            XCTAssertTrue(html.contains("<div class=\"value danger\">1</div>"))
        })
    }

    func testOverviewAppCardsPaginate() async throws {
        // 51 apps: page 1 caps the card grid at 50 and links to page 2.
        for index in 1...51 {
            let name = String(format: "App %02d", index)
            try await AppModel(name: name, bundleID: "com.example.app\(index)")
                .create(on: app.db)
        }

        let sessionCookie = try await login()
        try await app.test(.GET, "/dashboard", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            let html = res.body.string
            XCTAssertFalse(self.overviewCard(named: "App 01", in: html).isEmpty)
            XCTAssertTrue(self.overviewCard(named: "App 51", in: html).isEmpty)
            XCTAssertTrue(html.contains("href=\"/dashboard?page=2\""))
        })
        try await app.test(.GET, "/dashboard?page=2", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            let html = res.body.string
            XCTAssertFalse(self.overviewCard(named: "App 51", in: html).isEmpty)
            XCTAssertTrue(self.overviewCard(named: "App 02", in: html).isEmpty)
            XCTAssertTrue(html.contains("href=\"/dashboard?page=1\""))
        })
    }

    func testOSVersionFullBreakdownIsUncapped() async throws {
        let registered = AppModel(name: "Demo", bundleID: "com.example.demo")
        try await registered.create(on: app.db)
        // 13 distinct full versions: one more than the default query cap.
        for minor in 0...12 {
            _ = try await seedFixtureCrash(apiKey: registered.apiKey) { submission in
                submission.reports[0].osVersion = "27.\(minor)"
            }
        }

        try await Summaries.rebuildEverything(on: app.db)
        let capped = try await StatsQueries.osVersionCounts(on: app.db, major: false)
        XCTAssertEqual(capped.count, 12)
        let all = try await StatsQueries.osVersionCounts(on: app.db, major: false, limit: nil)
        XCTAssertEqual(all.count, 13)
        // Folding to majors merges them all back into one bucket.
        let major = try await StatsQueries.osVersionCounts(on: app.db, major: true)
        XCTAssertEqual(major.map(\.label), ["iOS 27"])
    }

    func testOverviewLatestVersionSameDayTieBreaksNumerically() async throws {
        let registered = AppModel(name: "Demo", bundleID: "com.example.demo")
        try await registered.create(on: app.db)

        // 9.9 and 10.0 both report today — received_on is day-coarse, so a
        // rollout overlap always ties on last-seen. Text collation ranks
        // '9.9' above '10.0'; the tie-break must use dotted-numeric ordering
        // (AppVersion.compare), matching regression detection.
        _ = try await seedFixtureCrash(apiKey: registered.apiKey) { submission in
            submission.reports[0].appVersion = "10.0"
            // Production, so the pill reads "latest" (a TestFlight-only
            // version reads "beta").
            submission.reports[0].isTestFlightApp = false
        }
        _ = try await seedFixtureCrash(apiKey: registered.apiKey) { submission in
            submission.reports[0].appVersion = "9.9"
            // Production, so the pill reads "latest" (a TestFlight-only
            // version reads "beta").
            submission.reports[0].isTestFlightApp = false
        }

        try await Summaries.rebuildEverything(on: app.db)
        let latest = try await StatsQueries.latestVersions(on: app.db)
        XCTAssertEqual(latest[registered.id!], "10.0")

        let sessionCookie = try await login()
        try await app.test(.GET, "/dashboard", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            let card = self.overviewCard(named: "Demo", in: res.body.string)
            XCTAssertTrue(card.contains("10.0 latest"))
            XCTAssertFalse(card.contains("9.9 latest"))
        })
    }

    func testOverviewLatestVersionRecencyStillBeatsVersionNumber() async throws {
        let registered = AppModel(name: "Demo", bundleID: "com.example.demo")
        try await registered.create(on: app.db)

        // The numeric tie-break only applies on equal last-seen dates: a
        // numerically larger version seen only yesterday must not outrank
        // the version seen today.
        let submission = try TestFixtures.submission()
        let report = submission.reports[0]
        let stale = CrashReportModel(
            report: report, diagnostic: report.diagnostics[0], index: 0, appID: registered.id!
        )
        stale.appVersion = "99.0"
        // Exactly one UTC day before what ingest stamps.
        stale.receivedOn = TestFixtures.utcDay(daysAgo: 1)
        try await stale.create(on: app.db)
        _ = try await seedFixtureCrash(apiKey: registered.apiKey) { submission in
            submission.reports[0].appVersion = "2.0"
        }

        try await Summaries.rebuildEverything(on: app.db)
        let latest = try await StatsQueries.latestVersions(on: app.db)
        XCTAssertEqual(latest[registered.id!], "2.0")
    }

    func testOverviewEmptyStatesWithoutAppsOrMetrics() async throws {
        let sessionCookie = try await login()
        try await app.test(.GET, "/dashboard", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            let html = res.body.string
            XCTAssertTrue(html.contains("No apps registered yet"))
            // A missing rate is a dash, never 0% or 100%.
            XCTAssertFalse(html.contains("0.00%"))
            XCTAssertFalse(html.contains("100.00%"))
        })
    }

    func testCrashesListChannelFilter() async throws {
        let registered = AppModel(name: "Demo", bundleID: "com.example.demo")
        try await registered.create(on: app.db)
        // The fixture crash is TestFlight (version 1.2.0); add an explicit
        // production crash and one with no channel flag at all (NULL).
        try await seedFixtureCrash(apiKey: registered.apiKey)
        try await seedFixtureCrash(apiKey: registered.apiKey) { submission in
            submission.reports[0].isTestFlightApp = false
            submission.reports[0].appVersion = "9.9.9"
        }
        try await seedFixtureCrash(apiKey: registered.apiKey) { submission in
            submission.reports[0].isTestFlightApp = nil
            submission.reports[0].appVersion = "8.8.8"
        }

        let sessionCookie = try await login()
        try await app.test(
            .GET, "/dashboard/crashes?channel=testflight",
            beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
            },
            afterResponse: { res async in
                XCTAssertEqual(res.status, .ok)
                let html = res.body.string
                XCTAssertTrue(html.contains("<td>1.2.0</td>"))
                XCTAssertFalse(html.contains("<td>9.9.9</td>"))
                XCTAssertFalse(html.contains("<td>8.8.8</td>"))
                // The select round-trips the choice.
                XCTAssertTrue(html.contains("value=\"testflight\" selected"))
            }
        )
        // Production includes reports without a channel flag (unknown).
        try await app.test(
            .GET, "/dashboard/crashes?channel=production",
            beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
            },
            afterResponse: { res async in
                XCTAssertEqual(res.status, .ok)
                let html = res.body.string
                XCTAssertFalse(html.contains("<td>1.2.0</td>"))
                XCTAssertTrue(html.contains("<td>9.9.9</td>"))
                XCTAssertTrue(html.contains("<td>8.8.8</td>"))
            }
        )
        // No channel parameter: everything.
        try await app.test(.GET, "/dashboard/crashes", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            let html = res.body.string
            XCTAssertTrue(html.contains("<td>1.2.0</td>"))
            XCTAssertTrue(html.contains("<td>9.9.9</td>"))
            XCTAssertTrue(html.contains("<td>8.8.8</td>"))
        })
    }

    func testCrashFreeUsersNeverFabricatedByCrashOnlyDevices() async throws {
        let alpha = AppModel(name: "Alpha", bundleID: "com.example.demo")
        try await alpha.create(on: app.db)
        let beta = AppModel(name: "Beta", bundleID: "com.example.beta")
        try await beta.create(on: app.db)

        // Alpha: one healthy production device (metrics, no crash).
        try await seedMetrics(apiKey: alpha.apiKey, report: TestFixtures.metricsReport(
            installToken: UUID(),
            metrics: TestFixtures.metricsPayload(fgNormal: 90, fgMemoryLimit: 0, fgAbnormal: 10)
        ))
        // Beta: a device that crash-reports without ever sending metrics —
        // crashed=1 with active=0 for its app. Unclamped this reads as 0%
        // (or negative with more devices); with no denominator it must be
        // an em dash instead.
        try await seedFixtureCrash(apiKey: beta.apiKey) { submission in
            submission.reports[0].appBundleID = "com.example.beta"
            submission.reports[0].installToken = UUID()
            submission.reports[0].isTestFlightApp = false
        }
        let sessionCookie = try await login()

        try await app.test(.GET, "/dashboard?app=\(alpha.id!.uuidString)", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            // Alpha's one active device is crash-free: 100.00% users.
            XCTAssertTrue(res.body.string.contains(">100.00%"))
        })
        try await app.test(.GET, "/dashboard?app=\(beta.id!.uuidString)", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            let html = res.body.string
            // Beta has a crasher but no active-device denominator: em dash,
            // never 0.00% or a negative figure.
            XCTAssertFalse(html.contains(">0.00%"))
            XCTAssertFalse(html.contains(">-"))
        })
    }

    func testWeeklyDigestComparesWindows() async throws {
        let registered = AppModel(name: "Demo", bundleID: "com.example.demo")
        try await registered.create(on: app.db)
        // One crash and production sessions (90/10 → 90.00%), ingested today
        // and moved to yesterday: this week is the last 7 complete days.
        try await seedFixtureCrash(apiKey: registered.apiKey)
        try await seedMetrics(apiKey: registered.apiKey, report: TestFixtures.metricsReport(
            metrics: TestFixtures.metricsPayload(fgNormal: 90, fgMemoryLimit: 0, fgAbnormal: 10)
        ))
        let sql = try XCTUnwrap(app.db as? SQLDatabase)
        try await sql.raw("UPDATE crash_reports SET received_on = CURRENT_DATE - 1").run()
        try await sql.raw("UPDATE metrics_reports SET received_on = CURRENT_DATE - 1").run()
        let sessionCookie = try await login()

        try await app.test(.GET, "/dashboard/digest", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            let html = res.body.string
            XCTAssertTrue(html.contains("Weekly digest"))
            XCTAssertTrue(html.contains("1 this week"))
            XCTAssertTrue(html.contains("0 the week before"))
            XCTAssertTrue(html.contains("90.00%"))
            // The group first appeared this week.
            XCTAssertTrue(html.contains("1 first seen this week"))
        })
    }

    func testDashboardSymbolUploadResolvesFramesAndInvalidatesCache() async throws {
        let registered = AppModel(name: "Demo", bundleID: "com.example.demo")
        try await registered.create(on: app.db)
        let stored = try await seedFixtureCrash(apiKey: registered.apiKey)
        let sessionCookie = try await login()

        // First render (populates the symbolication cache): unresolved.
        try await app.test(
            .GET, "/dashboard/crashes/\(stored.id!.uuidString)",
            beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
            },
            afterResponse: { res async in
                XCTAssertEqual(res.status, .ok)
                XCTAssertFalse(res.body.string.contains("crashy()"))
            }
        )

        // Upload via the dashboard form (multipart, session + admin + CSRF).
        let token = try await appsPageCSRFToken(cookie: sessionCookie)
        let payload = """
            {"schemaVersion": 1, "appVersion": "1.2.0", "buildNumber": "42", "symbolMaps": [
                {"binaryUUID": "8EA6FE07-CD91-3D42-BB7A-4E3832AA9E5A", "binaryName": "DemoApp",
                 "symbols": [[0, "_start"], [100, "crashy()"]]}
            ]}
            """
        try await app.test(
            .POST, "/dashboard/apps/\(registered.id!.uuidString)/symbols",
            beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
                struct Form: Content {
                    var csrfToken: String
                    var payload: File
                }
                try req.content.encode(
                    Form(
                        csrfToken: token,
                        payload: File(data: payload, filename: "symbols.json")
                    ),
                    as: .formData
                )
            },
            afterResponse: { res async in
                XCTAssertEqual(res.status, .seeOther)
                XCTAssertEqual(res.headers.first(name: .location), "/dashboard/apps")
            }
        )

        // The upload bumped the cache generation: the same page now resolves.
        try await app.test(
            .GET, "/dashboard/crashes/\(stored.id!.uuidString)",
            beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
            },
            afterResponse: { res async in
                XCTAssertEqual(res.status, .ok)
                XCTAssertTrue(res.body.string.contains("crashy()"))
            }
        )

        // And the audit trail names the actor.
        let events = try await AdminEvents.recent(on: app.db)
        XCTAssertTrue(events.contains { $0.action == "app.symbols-upload" })
    }

    func testMissingSymbolsAreNamedPerBuild() async throws {
        let registered = AppModel(name: "Demo", bundleID: "com.example.demo")
        try await registered.create(on: app.db)
        let stored = try await seedFixtureCrash(apiKey: registered.apiKey)
        // Map for one of the crash's binaries only — the others must be
        // named as missing, not hidden behind a generic hint.
        try await uploadSymbolMaps(
            """
            {"schemaVersion": 1, "appVersion": "1.2.0", "buildNumber": "42", "symbolMaps": [
                {"binaryUUID": "8EA6FE07-CD91-3D42-BB7A-4E3832AA9E5A", "binaryName": "DemoApp",
                 "symbols": [[0, "_start"]]}
            ]}
            """,
            apiKey: registered.symbolsKey
        )
        let sessionCookie = try await login()

        try await app.test(
            .GET, "/dashboard/crashes/\(stored.id!.uuidString)",
            beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
            },
            afterResponse: { res async in
                XCTAssertEqual(res.status, .ok)
                let html = res.body.string
                XCTAssertTrue(html.contains("binaries (1.2.0 (42)) have no symbol map"))
                // The mapped binary is not listed; unmapped ones are, by UUID.
                XCTAssertFalse(html.contains("(8EA6FE07-CD91-3D42-BB7A-4E3832AA9E5A)"))
                XCTAssertTrue(html.contains("(1B4D9B1F-3F0A-3E9B-8E4C-6C0A1F5C2D77)"))
            }
        )

        // Versions page: coverage column shows the binary count per build.
        try await app.test(
            .GET, "/dashboard/apps/\(registered.id!.uuidString)/versions",
            beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
            },
            afterResponse: { res async in
                XCTAssertEqual(res.status, .ok)
                let html = res.body.string
                XCTAssertTrue(html.contains("Symbols"))
                XCTAssertFalse(html.contains("no maps"))
            }
        )
    }

    func testCSVExportsCarryAggregatesOnly() async throws {
        let registered = AppModel(name: "Demo", bundleID: "com.example.demo")
        try await registered.create(on: app.db)
        let stored = try await seedFixtureCrash(apiKey: registered.apiKey) { submission in
            submission.reports[0].installToken = UUID()
        }
        let sessionCookie = try await login()

        try await app.test(.GET, "/dashboard/groups.csv", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            XCTAssertTrue(
                res.headers.first(name: .contentType)?.hasPrefix("text/csv") ?? false)
            let csv = res.body.string
            XCTAssertTrue(csv.hasPrefix("signature,kind,state,assignee,count,versions,first_seen,last_seen"))
            XCTAssertTrue(csv.contains(stored.signature!))
            // Aggregates only: no row-level sample pointer, no tokens.
            XCTAssertFalse(csv.contains("sample"))
            XCTAssertFalse(csv.contains(stored.id!.uuidString))
            XCTAssertFalse(csv.contains(stored.installToken!.uuidString))
        })

        try await app.test(
            .GET, "/dashboard/apps/\(registered.id!.uuidString)/versions.csv",
            beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
            },
            afterResponse: { res async in
                XCTAssertEqual(res.status, .ok)
                // version, build, crashes, ooms, hangs, groups.
                XCTAssertTrue(res.body.string.contains("1.2.0,42,1,0,0,1"))
            }
        )

        try await app.test(.GET, "/dashboard/reports-per-day.csv", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            XCTAssertTrue(res.body.string.hasPrefix("day,reports"))
        })

        // Exports sit behind the dashboard session like every other screen.
        try await app.test(.GET, "/dashboard/groups.csv", afterResponse: { res async in
            XCTAssertEqual(res.status, .seeOther)
        })
    }

    func testCSVFieldEscapingNeutralizesFormulasAndQuotes() {
        XCTAssertEqual(ExportsController.csvField("plain"), "plain")
        XCTAssertEqual(ExportsController.csvField("a,b"), "\"a,b\"")
        XCTAssertEqual(ExportsController.csvField("say \"hi\""), "\"say \"\"hi\"\"\"")
        XCTAssertEqual(ExportsController.csvField("=1+2"), "'=1+2")
        XCTAssertEqual(ExportsController.csvField("@cmd"), "'@cmd")
    }

    func testGroupDetailRendersSampleCallStack() async throws {
        let registered = AppModel(name: "Demo", bundleID: "com.example.demo")
        try await registered.create(on: app.db)
        let stored = try await seedFixtureCrash(apiKey: registered.apiKey)
        let sessionCookie = try await login()

        try await app.test(
            .GET, "/dashboard/groups/\(stored.signature!)",
            beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
            },
            afterResponse: { res async in
                XCTAssertEqual(res.status, .ok)
                let html = res.body.string
                XCTAssertTrue(html.contains("Sample call stack"))
                // The fixture stack's frames render binary + offset.
                XCTAssertTrue(html.contains("DemoApp + 0x"))
                // Linked through to the full crash detail.
                XCTAssertTrue(html.contains("/dashboard/crashes/\(stored.id!.uuidString)"))
            }
        )
    }

    func testCrashDetailRendersStructuredExceptionRows() async throws {
        let registered = AppModel(name: "Demo", bundleID: "com.example.demo")
        try await registered.create(on: app.db)
        // Fixture: signal 11, exceptionType 1, exceptionCode
        // 0xC000000000000001 (above Int64.max — the hex must round-trip).
        let stored = try await seedFixtureCrash(apiKey: registered.apiKey)
        let sessionCookie = try await login()

        try await app.test(
            .GET, "/dashboard/crashes/\(stored.id!.uuidString)",
            beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
            },
            afterResponse: { res async in
                XCTAssertEqual(res.status, .ok)
                let html = res.body.string
                XCTAssertTrue(html.contains("SIGSEGV (11)"))
                XCTAssertTrue(html.contains("Exception type"))
                XCTAssertTrue(html.contains("0xC000000000000001"))
            }
        )

        // Hang duration renders for hangs.
        let hang = try await seedFixtureCrash(apiKey: registered.apiKey) { submission in
            submission.reports[0].diagnostics[0].kind = .hang
            submission.reports[0].diagnostics[0].signal = nil
            submission.reports[0].diagnostics[0].exceptionType = nil
            submission.reports[0].diagnostics[0].exceptionCode = nil
            submission.reports[0].diagnostics[0].hangDurationSeconds = 3.5
        }
        try await app.test(
            .GET, "/dashboard/crashes/\(hang.id!.uuidString)",
            beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
            },
            afterResponse: { res async in
                XCTAssertEqual(res.status, .ok)
                let html = res.body.string
                XCTAssertTrue(html.contains("Hang duration"))
                XCTAssertTrue(html.contains("3.5s"))
                XCTAssertFalse(html.contains("SIGSEGV (11)"))
            }
        )
    }

    func testCrashDetailRendersAndEscapesBreadcrumbs() async throws {
        let registered = AppModel(name: "Demo", bundleID: "com.example.demo")
        try await registered.create(on: app.db)

        // Ingest a crash whose breadcrumb message contains HTML that must be escaped.
        let stored = try await seedFixtureCrash(apiKey: registered.apiKey) { submission in
            submission.reports[0].diagnostics[0].breadcrumbs = [
                Breadcrumb(sessionOffsetSeconds: 2.0, message: "opened <script>alert(1)</script>"),
                Breadcrumb(sessionOffsetSeconds: 3_723.4, message: "tapped checkout"),
            ]
        }
        let sessionCookie = try await login()
        try await app.test(
            .GET, "/dashboard/crashes/\(stored.id!.uuidString)",
            beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
            },
            afterResponse: { res async in
                XCTAssertEqual(res.status, .ok)
                let html = res.body.string
                XCTAssertTrue(html.contains("Breadcrumbs"))
                // Humanized pacing: sub-10s keeps a decimal; an hour-plus
                // offset reads as h/m/s with the gap since the prior crumb;
                // the last crumb before termination is called out.
                XCTAssertTrue(html.contains("2.0s"))
                XCTAssertTrue(html.contains("1h 2m 3s"))
                XCTAssertTrue(html.contains("(+1h 2m 1s)"))
                XCTAssertTrue(html.contains("last before termination"))
                // Leaf escapes the client-submitted message.
                XCTAssertTrue(html.contains("opened &lt;script&gt;alert(1)&lt;/script&gt;"))
                XCTAssertFalse(html.contains("<script>alert(1)</script>"))
            }
        )
    }
}

final class SVGChartTests: XCTestCase {
    func testColumnsEscapesLabelsAndRendersBars() {
        let svg = SVGChart.columns([
            .init(label: "07-01", count: 3),
            .init(label: "<script>", count: 0),
        ])
        XCTAssertTrue(svg.contains("<svg"))
        XCTAssertTrue(svg.contains("&lt;script&gt;"))
        XCTAssertFalse(svg.contains("<script>"))
        XCTAssertTrue(svg.contains("07-01: 3"))
    }

    func testRowsRendersCounts() {
        let html = SVGChart.rows([
            .init(label: "crash", count: 10),
            .init(label: "hang", count: 2),
        ])
        XCTAssertTrue(html.contains("crash"))
        // Data-driven <progress> bars: value is the count, max is the largest.
        XCTAssertTrue(html.contains(">10</span>"))
        XCTAssertTrue(html.contains("value=\"10\" max=\"10\""))
        XCTAssertTrue(html.contains("value=\"2\" max=\"10\""))
    }

    func testEmptyDataRendersPlaceholder() {
        XCTAssertTrue(SVGChart.columns([]).contains("No data yet"))
        XCTAssertTrue(SVGChart.rows([]).contains("No data yet"))
    }

    /// Every count in one bucket is a sentence, not one full-width bar;
    /// two filled buckets are a chart again.
    func testSingleBucketHistogramIsASentence() {
        let single = SVGChart.histogram([
            .init(label: "0–0.25 s", count: 0),
            .init(label: "0.25–0.5 s", count: 1_832),
        ])
        XCTAssertFalse(single.contains("<svg"))
        XCTAssertTrue(single.contains(#"<span class="n">1,832</span>"#))
        XCTAssertTrue(single.contains("all in 0.25–0.5 s"))

        let spread = SVGChart.histogram([
            .init(label: "0–0.25 s", count: 4),
            .init(label: "0.25–0.5 s", count: 9),
        ])
        XCTAssertTrue(spread.contains("<svg"))
        XCTAssertFalse(spread.contains("hist-single"))
        XCTAssertTrue(SVGChart.histogram([]).contains("No data yet"))
    }
}

final class CallStackFormatterTests: XCTestCase {
    func testFormatsFixtureThreads() throws {
        let tree = try TestFixtures.callStackTree()
        let threads = CallStackFormatter.threads(from: tree)

        XCTAssertEqual(threads.count, 2)
        XCTAssertTrue(threads[0].attributed)
        XCTAssertEqual(threads[0].frames.count, 4)
        // Binary names resolve through the binaryInfo map, not per-frame.
        XCTAssertEqual(threads[0].frames[0].text, "DemoApp + 0x7b")
        XCTAssertEqual(threads[0].frames[2].text, "UIKitCore + 0x315")
        XCTAssertEqual(threads[0].frames[0].depth, 0)
        XCTAssertEqual(threads[0].frames[3].depth, 3)
        XCTAssertEqual(threads[1].frames[0].text, "libsystem_pthread.dylib + 0x800")
    }

    func testUnknownBinaryUUIDFallsBack() throws {
        let tree = CallStackTree(
            callStackPerThread: true,
            threads: [
                .init(threadAttributed: true, rootFrames: [
                    .init(binaryUUID: "00000000-0000-0000-0000-000000000000", offsetIntoBinaryTextSegment: 16)
                ])
            ],
            binaryInfo: [:]
        )
        let threads = CallStackFormatter.threads(from: tree)
        XCTAssertEqual(threads[0].frames[0].text, "<unknown> + 0x10")
    }

    func testEmptyTreeYieldsNoThreads() {
        XCTAssertTrue(CallStackFormatter.threads(from: TestFixtures.emptyTree).isEmpty)
    }
}

final class OIDCValidationTests: XCTestCase {
    let config = OIDCConfig(
        issuer: "https://idp.test", clientID: "debris-dashboard", clientSecret: "secret"
    )

    // MARK: - Config resolution

    func testResolveReturnsNilWhenAnyFieldMissing() {
        XCTAssertNil(OIDCConfig.resolve(issuer: nil, clientID: "c", clientSecret: "s"))
        XCTAssertNil(OIDCConfig.resolve(issuer: "https://idp", clientID: "", clientSecret: "s"))
        XCTAssertNil(OIDCConfig.resolve(issuer: "https://idp", clientID: "c", clientSecret: nil))
    }

    func testResolveTrimsIssuerSlash() {
        let resolved = OIDCConfig.resolve(
            issuer: "https://idp.test/", clientID: "c", clientSecret: "s"
        )
        XCTAssertEqual(resolved?.issuer, "https://idp.test")
    }

    // MARK: - Claim decoding and validation

    func makeClaims(
        iss: String = "https://idp.test", aud: IDTokenClaims.Audience = .single("debris-dashboard"),
        exp: Double = Date().addingTimeInterval(300).timeIntervalSince1970,
        nonce: String? = "N", email: String? = "admin@debris.dev", emailVerified: Bool? = true
    ) -> IDTokenClaims {
        IDTokenClaims(iss: iss, aud: aud, exp: exp, nonce: nonce, email: email, emailVerified: emailVerified)
    }

    func testValidClaimsReturnLowercasedEmail() throws {
        let email = try validateIDToken(
            makeClaims(email: "Admin@Debris.dev"), config: config, expectedNonce: "N"
        )
        XCTAssertEqual(email, "admin@debris.dev")
    }

    func testAudienceArrayWithoutAuthorizedPartyRejected() throws {
        // Several audiences: the token must name this client in azp too
        // (OIDCHardeningTests covers the azp cases).
        let claims = makeClaims(aud: .multiple(["other", "debris-dashboard"]))
        XCTAssertThrowsError(try validateIDToken(claims, config: config, expectedNonce: "N")) {
            XCTAssertEqual($0 as? IDTokenValidationError, .authorizedPartyMismatch)
        }
    }

    func testValidationFailures() {
        func assertThrows(_ claims: IDTokenClaims, nonce: String = "N", _ expected: IDTokenValidationError) {
            XCTAssertThrowsError(try validateIDToken(claims, config: config, expectedNonce: nonce)) {
                XCTAssertEqual($0 as? IDTokenValidationError, expected)
            }
        }
        assertThrows(makeClaims(iss: "https://evil"), .issuerMismatch)
        assertThrows(makeClaims(aud: .single("other-client")), .audienceMismatch)
        assertThrows(makeClaims(exp: Date().addingTimeInterval(-10).timeIntervalSince1970), .expired)
        assertThrows(makeClaims(nonce: "different"), .nonceMismatch)
        assertThrows(makeClaims(email: nil), .emailMissing)
        assertThrows(makeClaims(emailVerified: false), .emailNotVerified)
    }

    func testAbsentEmailVerifiedRejectedWhileDomainEntriesExist() throws {
        // Domain entries make an unverified address spoofable, so absence is
        // only tolerated when the caller says no @domain entry exists.
        XCTAssertThrowsError(
            try validateIDToken(
                makeClaims(emailVerified: nil), config: config, expectedNonce: "N",
                requireVerifiedEmail: true
            )
        ) { XCTAssertEqual($0 as? IDTokenValidationError, .emailNotVerified) }
    }

    func testDecodeIDTokenClaimsFromJWTPayload() throws {
        let payload = #"{"iss":"https://idp.test","aud":"debris-dashboard","exp":9999999999,"nonce":"N","email":"admin@debris.dev","email_verified":true}"#
        let b64 = Data(payload.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let claims = try decodeIDTokenClaims("header.\(b64).sig")
        XCTAssertEqual(claims.iss, "https://idp.test")
        XCTAssertEqual(claims.aud.values, ["debris-dashboard"])
        XCTAssertEqual(claims.email, "admin@debris.dev")
        XCTAssertEqual(claims.emailVerified, true)
    }

    func testDecodeMalformedIDTokenThrows() {
        XCTAssertThrowsError(try decodeIDTokenClaims("notajwt"))
    }
}
