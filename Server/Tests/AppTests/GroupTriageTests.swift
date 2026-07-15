import DebrisModels
import Fluent
import XCTVapor

@testable import App

final class GroupTriageTests: XCTestCase {
    var app: Application!
    var stub: StubOIDCClient!
    var registeredApp: AppModel!

    static let issuer = "https://idp.test"
    static let clientID = "debris-dashboard"

    override func setUp() async throws {
        setenv("OIDC_ISSUER", Self.issuer, 1)
        setenv("OIDC_CLIENT_ID", Self.clientID, 1)
        setenv("OIDC_CLIENT_SECRET", "test-secret", 1)
        setenv("DASHBOARD_ALLOWED_EMAILS", "admin@debris.dev", 1)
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

        registeredApp = AppModel(name: "Demo", bundleID: "com.example.demo")
        try await registeredApp.create(on: app.db)
    }

    override func tearDown() async throws {
        try await app.asyncShutdown()
        app = nil
        stub = nil
        registeredApp = nil
    }

    // MARK: - OIDC login helpers (same pattern as DashboardTests)

    func makeIDToken(nonce: String, email: String = "admin@debris.dev") -> String {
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

    func login() async throws -> String {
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
        stub.idToken = makeIDToken(nonce: nonce)
        var authCookie = cookie
        try await app.test(
            .GET, "/dashboard/auth/callback?code=abc&state=\(state)",
            beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: cookie)
            },
            afterResponse: { res async in
                XCTAssertEqual(res.status, .seeOther)
                if let set = res.headers.first(name: .setCookie) {
                    authCookie = set.components(separatedBy: ";")[0]
                }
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

    // MARK: - Ingest helpers

    /// Posts one fixture-stack crash; the signature varies with `signal`
    /// (signal 11 → "SIGSEGV" group, 6 → "SIGABRT" group).
    @discardableResult
    func ingestCrash(
        appVersion: String, signal: Int = 11, installToken: UUID? = nil,
        expectedAccepted: Int = 1, expectedDuplicates: Int = 0
    ) async throws -> String {
        var report = CrashReport(
            reportID: UUID(),
            appBundleID: "com.example.demo",
            appVersion: appVersion,
            buildNumber: "42",
            osVersion: "27.0",
            deviceModel: "iPhone15,3",
            platformArchitecture: "arm64",
            windowStart: Date(timeIntervalSince1970: 1_752_000_000),
            windowEnd: Date(timeIntervalSince1970: 1_752_086_400),
            diagnostics: [
                Diagnostic(
                    kind: .crash,
                    terminationReason: "Namespace SIGNAL",
                    signal: signal,
                    callStackTree: try TestFixtures.callStackTree()
                )
            ]
        )
        report.installToken = installToken
        let signature = try XCTUnwrap(CrashSignature.compute(for: report.diagnostics[0]))
        let body = try CrashReportCoding.encoder().encode(CrashReportSubmission(reports: [report]))
        try await app.test(.POST, "/api/v1/reports", beforeRequest: { req in
            req.headers.replaceOrAdd(name: "X-API-Key", value: registeredApp.apiKey)
            req.headers.contentType = .json
            req.body = ByteBuffer(data: body)
        }, afterResponse: { res async throws in
            XCTAssertEqual(res.status, .accepted)
            let response = try res.content.decode(IngestController.IngestResponse.self)
            XCTAssertEqual(response.accepted, expectedAccepted)
            XCTAssertEqual(response.duplicates, expectedDuplicates)
        })
        return signature
    }

    func triage(
        _ signature: String, action: String, version: String? = nil, notes: String? = nil,
        cookie: String, token: String?, expectedStatus: HTTPStatus = .seeOther
    ) async throws {
        try await app.test(
            .POST, "/dashboard/groups/\(signature)/state",
            beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: cookie)
                var form = ["action": action]
                if let token { form["csrfToken"] = token }
                if let version { form["version"] = version }
                if let notes { form["notes"] = notes }
                try req.content.encode(form, as: .urlEncodedForm)
            },
            afterResponse: { res async in
                XCTAssertEqual(res.status, expectedStatus)
                if expectedStatus == .seeOther {
                    XCTAssertEqual(
                        res.headers.first(name: .location), "/dashboard/groups/\(signature)"
                    )
                }
            }
        )
    }

    func storedState(_ signature: String) async throws -> GroupStateModel? {
        try await GroupStateModel.query(on: app.db)
            .filter(\.$signature == signature)
            .first()
    }

    // MARK: - Tests

    func testOrphanedGroupStatesArePurged() async throws {
        // A triaged group whose reports still exist survives; a state row
        // whose last report aged out (notes and all) is removed.
        let live = try await ingestCrash(appVersion: "1.0.0")
        let cookie = try await login()
        let token = try await csrfToken(cookie: cookie)
        try await triage(live, action: "resolve", version: "1.0.0", cookie: cookie, token: token)

        let orphan = GroupStateModel()
        orphan.$app.id = registeredApp.id!
        orphan.signature = "deadbeef-orphan"
        orphan.state = "resolved"
        orphan.notes = "kept forever without the purge"
        orphan.updatedOn = Date()
        try await orphan.create(on: app.db)

        let purged = try await Retention.purgeOrphanGroupStates(on: app.db)
        XCTAssertEqual(purged, 1)
        let states = try await GroupStateModel.query(on: app.db).all()
        XCTAssertEqual(states.count, 1)
        XCTAssertEqual(states[0].signature, live)
    }

    func testTriageWritesAuditEvent() async throws {
        let signature = try await ingestCrash(appVersion: "1.0.0")
        let cookie = try await login()
        let token = try await csrfToken(cookie: cookie)

        try await triage(signature, action: "resolve", version: "1.0.0", cookie: cookie, token: token)

        let events = try await AdminEvents.recent(on: app.db)
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events[0].actor, "admin@debris.dev")
        XCTAssertEqual(events[0].action, "group.resolve")
        XCTAssertEqual(events[0].target, String(signature.prefix(12)))
    }

    /// The k-suppression floor: distinct-user counts under 5 render "<5"
    /// (a "2 users" row plus the group's device/OS breakdown would single
    /// out people), exact from 5 up; token-less groups keep the em dash.
    func testSmallUserCountsRenderFloored() async throws {
        for _ in 0..<2 {
            try await ingestCrash(appVersion: "1.0.0", installToken: UUID())
        }
        let cookie = try await login()

        try await app.test(.GET, "/dashboard/groups", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: cookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            XCTAssertTrue(res.body.string.contains("&lt;5"))
        })

        // Three more distinct tokens reach the floor: exact count again,
        // no floored cell anywhere on the page.
        for _ in 0..<3 {
            try await ingestCrash(appVersion: "1.0.0", installToken: UUID())
        }
        try await app.test(.GET, "/dashboard/groups", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: cookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            let html = res.body.string
            XCTAssertTrue(html.contains(#"<td class="num">5</td>"#))
            XCTAssertFalse(html.contains("&lt;5"))
        })
    }

    /// The same floor on the group detail's signature-scoped breakdowns:
    /// version/OS buckets under 5 draw at floor height labelled "<5".
    func testGroupDetailBreakdownsAreFloored() async throws {
        let signature = try await ingestCrash(appVersion: "1.0.0", installToken: UUID())
        let cookie = try await login()

        try await app.test(.GET, "/dashboard/groups/\(signature)", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: cookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            let html = res.body.string
            XCTAssertTrue(html.contains(#"<span class="bar-count mono">&lt;5</span>"#))
            XCTAssertFalse(html.contains(#"<span class="bar-count mono">1</span>"#))
        })
    }

    func testResolveThenNewerVersionRegresses() async throws {
        let signature = try await ingestCrash(appVersion: "1.0.0")
        let cookie = try await login()
        let token = try await csrfToken(cookie: cookie)

        try await triage(
            signature, action: "resolve", version: "1.0.0", notes: "fixed the nil unwrap",
            cookie: cookie, token: token
        )
        let resolvedRow = try await storedState(signature)
        let resolved = try XCTUnwrap(resolvedRow)
        XCTAssertEqual(resolved.state, "resolved")
        XCTAssertEqual(resolved.resolvedInAppVersion, "1.0.0")
        XCTAssertEqual(resolved.notes, "fixed the nil unwrap")

        // Same signature at a strictly newer version flips it to regressed,
        // and the ingest response shape is unchanged.
        try await ingestCrash(appVersion: "1.0.1")
        let flippedRow = try await storedState(signature)
        let flipped = try XCTUnwrap(flippedRow)
        XCTAssertEqual(flipped.state, "regressed")

        // Regressed groups stay visible in the default list view.
        try await app.test(.GET, "/dashboard/groups", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: cookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            XCTAssertTrue(res.body.string.contains("regressed"))
        })
    }

    func testNoFlipOnSameOrOlderVersion() async throws {
        let signature = try await ingestCrash(appVersion: "1.0.1")
        let cookie = try await login()
        let token = try await csrfToken(cookie: cookie)
        try await triage(
            signature, action: "resolve", version: "1.0.1", cookie: cookie, token: token
        )

        try await ingestCrash(appVersion: "1.0.1")
        var state = try await storedState(signature)
        XCTAssertEqual(state?.state, "resolved")

        try await ingestCrash(appVersion: "1.0.0")
        state = try await storedState(signature)
        XCTAssertEqual(state?.state, "resolved")
    }

    func testNoFlipWhenResolvedWithoutVersion() async throws {
        let signature = try await ingestCrash(appVersion: "1.0.0")
        let cookie = try await login()
        let token = try await csrfToken(cookie: cookie)
        // Empty version → resolved for good; no later version regresses it.
        try await triage(signature, action: "resolve", version: "", cookie: cookie, token: token)
        let resolvedRow = try await storedState(signature)
        let resolved = try XCTUnwrap(resolvedRow)
        XCTAssertNil(resolved.resolvedInAppVersion)

        try await ingestCrash(appVersion: "9.9.9")
        let afterRow = try await storedState(signature)
        let after = try XCTUnwrap(afterRow)
        XCTAssertEqual(after.state, "resolved")
    }

    func testIgnoredGroupsAreFilteredFromDefaultView() async throws {
        try await ingestCrash(appVersion: "1.0.0", signal: 11) // SIGSEGV group
        let ignoredSignature = try await ingestCrash(appVersion: "1.0.0", signal: 6) // SIGABRT
        let cookie = try await login()
        let token = try await csrfToken(cookie: cookie)
        try await triage(ignoredSignature, action: "ignore", cookie: cookie, token: token)

        func groupsPage(_ query: String, verify: @escaping @Sendable (String) -> Void) async throws {
            try await app.test(.GET, "/dashboard/groups\(query)", beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: cookie)
            }, afterResponse: { res async in
                XCTAssertEqual(res.status, .ok)
                verify(res.body.string)
            })
        }

        // Default view hides the ignored group, keeps the open one.
        try await groupsPage("") { html in
            XCTAssertTrue(html.contains("SIGSEGV"))
            XCTAssertFalse(html.contains("SIGABRT"))
        }
        try await groupsPage("?state=all") { html in
            XCTAssertTrue(html.contains("SIGSEGV"))
            XCTAssertTrue(html.contains("SIGABRT"))
            // State badges render.
            XCTAssertTrue(html.contains("badge-ignored"))
            XCTAssertTrue(html.contains("badge-open"))
        }
        try await groupsPage("?state=ignored") { html in
            XCTAssertFalse(html.contains("SIGSEGV"))
            XCTAssertTrue(html.contains("SIGABRT"))
        }
    }

    func testTriageRequiresCSRFToken() async throws {
        let signature = try await ingestCrash(appVersion: "1.0.0")
        let cookie = try await login()

        // Missing token.
        try await triage(
            signature, action: "resolve", version: "1.0.0",
            cookie: cookie, token: nil, expectedStatus: .forbidden
        )
        // Wrong token.
        try await triage(
            signature, action: "resolve", version: "1.0.0",
            cookie: cookie, token: "forged", expectedStatus: .forbidden
        )
        let state = try await storedState(signature)
        XCTAssertNil(state)
    }

    func testReopenDeletesState() async throws {
        let signature = try await ingestCrash(appVersion: "1.0.0")
        let cookie = try await login()
        let token = try await csrfToken(cookie: cookie)
        try await triage(
            signature, action: "resolve", version: "1.0.0", cookie: cookie, token: token
        )
        try await triage(signature, action: "reopen", cookie: cookie, token: token)

        let state = try await storedState(signature)
        XCTAssertNil(state)

        // Detail shows open again; group is back in the default list.
        try await app.test(.GET, "/dashboard/groups/\(signature)", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: cookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            XCTAssertTrue(res.body.string.contains("badge-open"))
        })
        try await app.test(.GET, "/dashboard/groups", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: cookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            XCTAssertTrue(res.body.string.contains("SIGSEGV"))
        })
    }

    func testNotesPersistOnDetailPage() async throws {
        let signature = try await ingestCrash(appVersion: "1.0.0")
        let cookie = try await login()
        let token = try await csrfToken(cookie: cookie)
        try await triage(
            signature, action: "resolve", version: "1.0.0",
            notes: "workaround shipped in settings screen", cookie: cookie, token: token
        )

        try await app.test(.GET, "/dashboard/groups/\(signature)", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: cookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            let html = res.body.string
            XCTAssertTrue(html.contains("workaround shipped in settings screen"))
            XCTAssertTrue(html.contains("Resolved in 1.0.0"))
            XCTAssertTrue(html.contains("badge-resolved"))
        })
    }

    func testTriageRequiresLogin() async throws {
        let signature = try await ingestCrash(appVersion: "1.0.0")
        try await app.test(.POST, "/dashboard/groups/\(signature)/state", beforeRequest: { req in
            try req.content.encode(["action": "resolve"], as: .urlEncodedForm)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .seeOther)
            XCTAssertEqual(res.headers.first(name: .location), "/dashboard/login")
        })
        let state = try await storedState(signature)
        XCTAssertNil(state)
    }
}
