import DebrisModels
import Fluent
import XCTVapor

@testable import App

final class VersionsTests: XCTestCase {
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

    func testAdoptionAndReleaseDateOnVersionsPage() async throws {
        try await seedTwoVersions()
        // Two production devices on 1.1.0, one still on 1.0.0 → 67% / 33%.
        let straggler = UUID()
        for (version, token) in [("1.1.0", UUID()), ("1.1.0", UUID()), ("1.0.0", straggler)] {
            let metrics = MetricsReportModel(
                report: TestFixtures.metricsReport(
                    installToken: token, appVersion: version, isTestFlight: false
                ),
                appID: registeredApp.id!
            )
            metrics.receivedOn = TestFixtures.utcDay()
            try await metrics.create(on: app.db)
        }
        let cookie = try await login()
        let path = "/dashboard/apps/\(registeredApp.id!.uuidString)/versions"

        // Extract the CSRF token from the admin set-release-date form.
        var token = ""
        try await app.test(.GET, path, beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: cookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            let html = res.body.string
            XCTAssertTrue(html.contains("67%"))
            XCTAssertTrue(html.contains("33%"))
            XCTAssertTrue(html.contains("Set release date"))
            if let start = html.range(of: "name=\"csrfToken\" value=\"") {
                token = String(html[start.upperBound...].prefix(while: { $0 != "\"" }))
            }
        })
        XCTAssertFalse(token.isEmpty)

        try await app.test(.POST, "/dashboard/apps/\(registeredApp.id!.uuidString)/release-date",
            beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: cookie)
                try req.content.encode(
                    ["csrfToken": token, "appVersion": "1.1.0", "releasedOn": "2026-07-05"],
                    as: .urlEncodedForm
                )
            }, afterResponse: { res async in
                XCTAssertEqual(res.status, .seeOther)
            }
        )
        try await app.test(.GET, path, beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: cookie)
        }, afterResponse: { res async in
            let row = res.body.string.components(separatedBy: "<tr>")
                .first { $0.contains(">1.1.0</a>") } ?? ""
            XCTAssertTrue(row.contains("2026-07-05"))
        })
    }

    // MARK: - Seeding helpers

    /// Midnight UTC for an ISO day string, matching the dashboard's day-coarse
    /// rendering (which also formats in UTC).
    func day(_ iso: String) -> Date {
        try! Date(
            iso, strategy: Date.ISO8601FormatStyle(dateSeparator: .dash).year().month().day()
        )
    }

    /// Creates one report row directly — ingest always stamps
    /// `received_on = today`, so direct creation is the only way to control
    /// dates and signatures.
    @discardableResult
    func makeReport(
        app owner: AppModel, version: String, build: String,
        kind: DiagnosticKind = .crash, signature: String?, receivedOn: Date
    ) async throws -> CrashReportModel {
        let model = CrashReportModel()
        model.clientReportID = UUID()
        model.diagnosticIndex = 0
        model.$app.id = owner.id!
        model.kind = kind.rawValue
        model.appVersion = version
        model.buildNumber = build
        model.osVersion = "iPhone OS 18.5 (22F76)"
        model.deviceModel = "iPhone15,3"
        model.signature = signature
        model.windowStart = receivedOn
        model.windowEnd = receivedOn
        model.receivedOn = receivedOn
        model.diagnosticRaw = Diagnostic(kind: kind, callStackTree: TestFixtures.emptyTree)
        try await model.create(on: app.db)
        return model
    }

    /// v1.0.0 (1): 2 crashes sig A on day 1; v1.1.0 (2): 1 crash sig A,
    /// 1 crash sig B, and 1 unsigned hang on day 5.
    func seedTwoVersions() async throws {
        try await makeReport(
            app: registeredApp, version: "1.0.0", build: "1",
            signature: "A", receivedOn: day("2026-07-01")
        )
        try await makeReport(
            app: registeredApp, version: "1.0.0", build: "1",
            signature: "A", receivedOn: day("2026-07-01")
        )
        try await makeReport(
            app: registeredApp, version: "1.1.0", build: "2",
            signature: "A", receivedOn: day("2026-07-05")
        )
        try await makeReport(
            app: registeredApp, version: "1.1.0", build: "2",
            signature: "B", receivedOn: day("2026-07-05")
        )
        try await makeReport(
            app: registeredApp, version: "1.1.0", build: "2",
            kind: .hang, signature: nil, receivedOn: day("2026-07-05")
        )
    }

    /// Joins the template's one-tag-per-line output so table rows can be
    /// asserted as contiguous cell sequences.
    func compact(_ html: String) -> String {
        html.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .joined()
    }

    // MARK: - Query tests

    func testVersionStatsCounts() async throws {
        try await seedTwoVersions()
        // A second app's reports must not leak into the stats.
        let other = AppModel(name: "Other", bundleID: "com.example.other")
        try await other.create(on: app.db)
        try await makeReport(
            app: other, version: "1.0.0", build: "1",
            signature: "Z", receivedOn: day("2026-07-06")
        )

        try await Summaries.rebuildEverything(on: app.db)
        let stats = try await StatsQueries.versionStats(on: app.db, appID: registeredApp.id!)
        XCTAssertEqual(stats.count, 2)

        // Later last_seen sorts first.
        XCTAssertEqual(stats[0].appVersion, "1.1.0")
        XCTAssertEqual(stats[0].buildNumber, "2")
        XCTAssertEqual(stats[0].crashes, 2)
        XCTAssertEqual(stats[0].ooms, 0)
        XCTAssertEqual(stats[0].hangs, 1)
        XCTAssertEqual(stats[0].groups, 2)
        XCTAssertEqual(stats[0].firstSeen, day("2026-07-05"))
        XCTAssertEqual(stats[0].lastSeen, day("2026-07-05"))

        XCTAssertEqual(stats[1].appVersion, "1.0.0")
        XCTAssertEqual(stats[1].buildNumber, "1")
        XCTAssertEqual(stats[1].crashes, 2)
        XCTAssertEqual(stats[1].hangs, 0)
        XCTAssertEqual(stats[1].groups, 1)
        XCTAssertEqual(stats[1].firstSeen, day("2026-07-01"))
        XCTAssertEqual(stats[1].lastSeen, day("2026-07-01"))
    }

    func testMemoryExceptionCountsSeparatelyInVersionHealth() async throws {
        try await seedTwoVersions()
        // An OOM in 1.1.0 (2): its own column, never folded into crashes or
        // hangs; it still forms a group.
        try await makeReport(
            app: registeredApp, version: "1.1.0", build: "2",
            kind: .memoryException, signature: "M", receivedOn: day("2026-07-05")
        )

        try await Summaries.rebuildEverything(on: app.db)
        let stats = try await StatsQueries.versionStats(on: app.db, appID: registeredApp.id!)
        XCTAssertEqual(stats[0].appVersion, "1.1.0")
        XCTAssertEqual(stats[0].crashes, 2)
        XCTAssertEqual(stats[0].ooms, 1)
        XCTAssertEqual(stats[0].hangs, 1)
        XCTAssertEqual(stats[0].groups, 3)
    }

    func testNewGroupAttribution() async throws {
        try await seedTwoVersions()
        // Same-day tie: sig C first appears in both versions on the same
        // received_on; it must count once, in the lower (version, build).
        try await makeReport(
            app: registeredApp, version: "1.0.0", build: "1",
            signature: "C", receivedOn: day("2026-07-07")
        )
        try await makeReport(
            app: registeredApp, version: "1.1.0", build: "2",
            signature: "C", receivedOn: day("2026-07-07")
        )

        try await Summaries.rebuildEverything(on: app.db)
        let counts = try await StatsQueries.newGroupCounts(on: app.db, appID: registeredApp.id!)
        let byVersion = Dictionary(
            uniqueKeysWithValues: counts.map { ("\($0.appVersion) (\($0.buildNumber))", $0.newGroups) }
        )
        // Sig A's earliest occurrence is in 1.0.0; sig C ties there too.
        XCTAssertEqual(byVersion["1.0.0 (1)"], 2)
        // Sig B first appeared in 1.1.0.
        XCTAssertEqual(byVersion["1.1.0 (2)"], 1)
        // Every signature is attributed to exactly one version.
        XCTAssertEqual(counts.map(\.newGroups).reduce(0, +), 3)
    }

    // MARK: - Page tests

    func testVersionsPageRenders() async throws {
        try await seedTwoVersions()
        let cookie = try await login()
        try await app.test(
            .GET, "/dashboard/apps/\(registeredApp.id!.uuidString)/versions",
            beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: cookie)
            },
            afterResponse: { res async in
                XCTAssertEqual(res.status, .ok)
                let html = self.compact(res.body.string)
                // Build, channel (no TestFlight flag seeded → Prod),
                // adoption/released placeholders (no tokens or markers
                // seeded), symbols coverage ("no maps" — nothing uploaded),
                // crashes, OOMs, hangs, groups, new groups, first/last seen.
                let channel = "<td class=\"chan-cell\"><span class=\"badge chan-prod\">Prod</span></td>"
                // Rows are joined arrays, not `+` chains: long chains inside
                // this closure exceed Swift 6.1's type-checker budget (the CI
                // and Docker toolchain).
                let placeholders = [
                    "<td class=\"num\"><span class=\"muted\">&mdash;</span></td>",
                    "<td class=\"num\"><span class=\"muted\">&mdash;</span></td>",
                    "<td class=\"num\"><span class=\"badge\">no maps</span></td>",
                ].joined()
                // 1.1.0 is the app's latest release: it carries the pill.
                let latestRow: String = [
                    ">1.1.0</a> <span class=\"badge pill-latest\">latest</span></td>",
                    "<td>2</td>", channel, placeholders,
                    "<td class=\"num\">2</td><td class=\"num\">0</td><td class=\"num\">1</td>",
                    "<td class=\"num\">2</td><td class=\"num\">1</td>",
                    "<td class=\"num\">2026-07-05</td><td class=\"num\">2026-07-05</td>",
                ].joined()
                XCTAssertTrue(html.contains(latestRow))
                let olderRow: String = [
                    ">1.0.0</a></td><td>1</td>", channel, placeholders,
                    "<td class=\"num\">2</td><td class=\"num\">0</td><td class=\"num\">0</td>",
                    "<td class=\"num\">1</td><td class=\"num\">1</td>",
                    "<td class=\"num\">2026-07-01</td><td class=\"num\">2026-07-01</td>",
                ].joined()
                XCTAssertTrue(html.contains(olderRow))
                XCTAssertTrue(html.contains("/dashboard/crashes?version=1.1.0"))
                XCTAssertEqual(
                    res.headers.first(name: .contentSecurityPolicy),
                    SecurityHeadersMiddleware.contentSecurityPolicy
                )
            }
        )
    }

    func testVersionsChannelBadgesAndBetaPill() async throws {
        // 2.0.0 has only TestFlight reports: the beta pill plus a lone
        // TestFlight channel badge.
        let beta = try await makeReport(
            app: registeredApp, version: "2.0.0", build: "9",
            signature: "T", receivedOn: day("2026-07-10")
        )
        beta.isTestFlightApp = true
        try await beta.save(on: app.db)
        // 1.9.0 reports from both channels: Prod and TestFlight badges, no
        // beta pill.
        try await makeReport(
            app: registeredApp, version: "1.9.0", build: "8",
            signature: "P", receivedOn: day("2026-07-09")
        )
        let mixed = try await makeReport(
            app: registeredApp, version: "1.9.0", build: "8",
            signature: "P", receivedOn: day("2026-07-09")
        )
        mixed.isTestFlightApp = true
        try await mixed.save(on: app.db)

        let cookie = try await login()
        try await app.test(
            .GET, "/dashboard/apps/\(registeredApp.id!.uuidString)/versions",
            beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: cookie)
            },
            afterResponse: { res async in
                XCTAssertEqual(res.status, .ok)
                let html = self.compact(res.body.string)
                XCTAssertTrue(html.contains(
                    ">2.0.0</a> <span class=\"badge pill-beta\">beta</span></td>"
                        + "<td>9</td>"
                        + "<td class=\"chan-cell\"><span class=\"badge chan-tf\">TestFlight</span></td>"
                ))
                XCTAssertTrue(html.contains(
                    ">1.9.0</a></td><td>8</td>"
                        + "<td class=\"chan-cell\"><span class=\"badge chan-prod\">Prod</span>"
                        + "<span class=\"badge chan-tf\">TestFlight</span></td>"
                ))
            }
        )
    }

    func testVersionsPageOrderingAndPagination() async throws {
        // pageSize + 1 distinct versions, one row each, on distinct days so
        // last-seen ordering is unambiguous: v051 (newest) … v001 (oldest).
        let base = day("2026-01-01")
        for index in 1...(DashboardController.pageSize + 1) {
            try await makeReport(
                app: registeredApp,
                version: String(format: "v%03d", index), build: "\(index)",
                signature: "S\(index)",
                receivedOn: base.addingTimeInterval(Double(index) * 86_400)
            )
        }
        let cookie = try await login()
        let path = "/dashboard/apps/\(registeredApp.id!.uuidString)/versions"

        try await app.test(.GET, path, beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: cookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            let html = res.body.string
            // Newest last-seen first.
            let newest = html.range(of: ">v051<")
            let older = html.range(of: ">v002<")
            XCTAssertNotNil(newest)
            XCTAssertNotNil(older)
            if let newest, let older {
                XCTAssertTrue(newest.lowerBound < older.lowerBound)
            }
            // 50 rows on page 1; v001 falls onto page 2.
            XCTAssertFalse(html.contains(">v001<"))
            XCTAssertTrue(html.contains("Next"))
            XCTAssertFalse(html.contains("Prev"))
        })

        try await app.test(.GET, path + "?page=2", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: cookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            let html = res.body.string
            XCTAssertTrue(html.contains(">v001<"))
            XCTAssertFalse(html.contains(">v002<"))
            XCTAssertTrue(html.contains("Prev"))
            XCTAssertFalse(html.contains("Next"))
        })
    }

    func testUnknownAppReturns404() async throws {
        let cookie = try await login()
        try await app.test(
            .GET, "/dashboard/apps/\(UUID().uuidString)/versions",
            beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: cookie)
            },
            afterResponse: { res async in
                XCTAssertEqual(res.status, .notFound)
            }
        )
    }

    func testVersionsRedirect() async throws {
        let cookie = try await login()
        // Zero apps: back to the Overview (the app switcher).
        try await registeredApp.delete(on: app.db)
        try await app.test(.GET, "/dashboard/versions", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: cookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .seeOther)
            XCTAssertEqual(res.headers.first(name: .location), "/dashboard")
        })
        // Exactly one app: straight to its versions page.
        let only = AppModel(name: "Only", bundleID: "com.example.only")
        try await only.create(on: app.db)
        try await app.test(.GET, "/dashboard/versions", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: cookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .seeOther)
            XCTAssertEqual(
                res.headers.first(name: .location),
                "/dashboard/apps/\(only.id!.uuidString)/versions"
            )
        })
        // Several apps: back to the Overview, which is the switcher.
        let second = AppModel(name: "Second", bundleID: "com.example.second")
        try await second.create(on: app.db)
        try await app.test(.GET, "/dashboard/versions", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: cookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .seeOther)
            XCTAssertEqual(res.headers.first(name: .location), "/dashboard")
        })
    }

    func testVersionLinkEncodesVersion() async throws {
        try await makeReport(
            app: registeredApp, version: "1.0&x=1", build: "1",
            signature: "A", receivedOn: day("2026-07-01")
        )
        let cookie = try await login()
        try await app.test(
            .GET, "/dashboard/apps/\(registeredApp.id!.uuidString)/versions",
            beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: cookie)
            },
            afterResponse: { res async in
                XCTAssertEqual(res.status, .ok)
                let html = res.body.string
                // `&` and `=` are percent-encoded so the client-submitted
                // version can't inject extra query parameters.
                XCTAssertTrue(html.contains("version=1.0%26x%3D1"))
                XCTAssertFalse(html.contains("version=1.0&x=1"))
            }
        )
    }
}
