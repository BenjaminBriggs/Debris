import Fluent
import XCTVapor

@testable import App

final class SecurityHeadersTests: XCTestCase {
    func assertBaseHeaders(_ headers: HTTPHeaders, _ context: String) {
        XCTAssertEqual(
            headers.first(name: .contentSecurityPolicy), SecurityHeadersMiddleware.contentSecurityPolicy,
            context
        )
        let csp = headers.first(name: .contentSecurityPolicy) ?? ""
        for directive in ["frame-ancestors 'none'", "form-action 'self'", "base-uri 'none'"] {
            XCTAssertTrue(csp.contains(directive), "\(context): CSP lacks \(directive)")
        }
        XCTAssertEqual(headers.first(name: .xFrameOptions), "DENY", context)
        XCTAssertEqual(headers.first(name: .xContentTypeOptions), "nosniff", context)
        XCTAssertEqual(headers.first(name: "Referrer-Policy"), "no-referrer", context)
    }

    func testHeadersOnPagesRedirectsAndErrorResponses() async throws {
        let harness = try await DashboardHarness.make()
        do {
            let signedIn = try await harness.login(email: "admin@debris.dev")
            let cookie = try XCTUnwrap(signedIn)
            try await harness.app.test(.GET, "/dashboard", beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: cookie)
            }, afterResponse: { res async in
                XCTAssertEqual(res.status, .ok)
                self.assertBaseHeaders(res.headers, "dashboard page")
                XCTAssertEqual(res.headers.first(name: .cacheControl), "no-store")
                // HSTS is production-only (plain-HTTP local dev).
                XCTAssertNil(res.headers.first(name: .strictTransportSecurity))
            })
            try await harness.app.test(.GET, "/dashboard", afterResponse: { res async in
                XCTAssertEqual(res.status, .seeOther)
                self.assertBaseHeaders(res.headers, "login redirect")
                XCTAssertEqual(res.headers.first(name: .cacheControl), "no-store")
            })
            // Thrown errors are rendered by the error middleware, inside the
            // headers middleware: an unrouted 404 and a handler's 403.
            try await harness.app.test(.GET, "/does-not-exist", afterResponse: { res async in
                XCTAssertEqual(res.status, .notFound)
                self.assertBaseHeaders(res.headers, "404")
            })
            try await AccessList.add(entry: "member@example.com", role: .member, on: harness.app.db)
            let memberLogin = try await harness.login(email: "member@example.com")
            let member = try XCTUnwrap(memberLogin)
            try await harness.app.test(.GET, "/dashboard/access", beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: member)
            }, afterResponse: { res async in
                XCTAssertEqual(res.status, .forbidden)
                self.assertBaseHeaders(res.headers, "403")
                XCTAssertEqual(res.headers.first(name: .cacheControl), "no-store")
            })
            // Static assets stay cacheable.
            try await harness.app.test(.GET, "/styles.css", afterResponse: { res async in
                XCTAssertEqual(res.status, .ok)
                XCTAssertNotEqual(res.headers.first(name: .cacheControl), "no-store")
            })
        } catch {
            try? await harness.shutdown()
            throw error
        }
        try await harness.shutdown()
    }

    func testProductionSendsHSTS() async throws {
        let harness = try await DashboardHarness.make(DashboardHarness.production)
        do {
            try await harness.app.test(.GET, "/api/v1/health", afterResponse: { res async in
                XCTAssertEqual(
                    res.headers.first(name: .strictTransportSecurity),
                    SecurityHeadersMiddleware.strictTransportSecurity
                )
            })
        } catch {
            try? await harness.shutdown()
            throw error
        }
        try await harness.shutdown()
    }
}
