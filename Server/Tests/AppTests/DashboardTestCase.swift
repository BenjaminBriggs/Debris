import DebrisModels
import Fluent
import XCTVapor

@testable import App

/// Shared harness for dashboard suites: a migrated app with a stub IdP, an
/// admin login, CSRF scraping and ingest helpers (the same flow as
/// DashboardTests/GroupTriageTests). Declares no tests of its own.
class DashboardTestCase: XCTestCase {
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

    // MARK: - Login

    func login() async throws -> String {
        var cookie = ""
        var location = ""
        try await app.test(.GET, "/dashboard/login", afterResponse: { res async in
            cookie = res.headers.first(name: .setCookie)?.components(separatedBy: ";")[0] ?? ""
            location = res.headers.first(name: .location) ?? ""
        })
        let items = URLComponents(string: location)?.queryItems ?? []
        let state = try XCTUnwrap(items.first { $0.name == "state" }?.value)
        let nonce = try XCTUnwrap(items.first { $0.name == "nonce" }?.value)
        stub.idToken = idToken(nonce: nonce)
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

    private func idToken(nonce: String) -> String {
        let claims: [String: Any] = [
            "iss": Self.issuer, "aud": Self.clientID,
            "exp": Date().addingTimeInterval(300).timeIntervalSince1970,
            "nonce": nonce, "email": "admin@debris.dev", "email_verified": true,
        ]
        func base64URL(_ data: Data) -> String {
            data.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        let header = try! JSONSerialization.data(withJSONObject: ["alg": "none", "typ": "JWT"])
        let payload = try! JSONSerialization.data(withJSONObject: claims)
        return "\(base64URL(header)).\(base64URL(payload)).sig"
    }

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
        XCTAssertFalse(token.isEmpty)
        return token
    }

    /// GETs a dashboard page as the signed-in admin and returns its body.
    func page(
        _ path: String, cookie: String, expect status: HTTPStatus = .ok,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws -> String {
        var body = ""
        try await app.test(.GET, path, beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: cookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, status, "GET \(path)", file: file, line: line)
            body = res.body.string
        })
        return body
    }

    // MARK: - Ingest

    /// POSTs an encoded body with an app's ingest key; returns the status.
    @discardableResult
    func post(_ path: String, body: Data, apiKey: String? = nil) async throws -> HTTPStatus {
        var status = HTTPStatus.internalServerError
        try await app.test(.POST, path, beforeRequest: { req in
            req.headers.replaceOrAdd(name: "X-API-Key", value: apiKey ?? registeredApp.apiKey)
            req.headers.contentType = .json
            req.body = ByteBuffer(data: body)
        }, afterResponse: { res async in
            status = res.status
        })
        return status
    }

    @discardableResult
    func postReports(_ reports: [CrashReport], apiKey: String? = nil) async throws -> HTTPStatus {
        try await post(
            "/api/v1/reports",
            body: CrashReportCoding.encoder().encode(CrashReportSubmission(reports: reports)),
            apiKey: apiKey
        )
    }

    @discardableResult
    func postMetrics(_ reports: [MetricsReport], apiKey: String? = nil) async throws -> HTTPStatus {
        try await post(
            "/api/v1/metrics",
            body: CrashReportCoding.encoder().encode(MetricsSubmission(reports: reports)),
            apiKey: apiKey
        )
    }

    /// One fixture-stack crash report for `bundleID`.
    func crashReport(
        bundleID: String = "com.example.demo", appVersion: String = "1.0.0", signal: Int = 11,
        installToken: UUID? = nil, sampleRate: Double? = nil
    ) throws -> CrashReport {
        var report = CrashReport(
            reportID: UUID(),
            appBundleID: bundleID,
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
        report.sampleRate = sampleRate
        return report
    }

    /// Inserts a crash row directly (bypassing ingest) stamped `daysAgo`.
    @discardableResult
    func insertCrash(
        app owner: AppModel? = nil, daysAgo: Int = 0, appVersion: String = "1.0.0",
        signal: Int = 11, installToken: UUID? = nil, sampleRate: Double? = nil
    ) async throws -> CrashReportModel {
        let report = try crashReport(
            bundleID: (owner ?? registeredApp).bundleID, appVersion: appVersion,
            signal: signal, installToken: installToken, sampleRate: sampleRate
        )
        let model = CrashReportModel(
            report: report, diagnostic: report.diagnostics[0], index: 0,
            appID: (owner ?? registeredApp).id!
        )
        model.receivedOn = TestFixtures.utcDay(daysAgo: daysAgo)
        try await model.create(on: app.db)
        return model
    }

    func XCTUnwrapAsync<T>(
        _ expression: @autoclosure () async throws -> T?,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws -> T {
        let value = try await expression()
        return try XCTUnwrap(value, file: file, line: line)
    }
}
