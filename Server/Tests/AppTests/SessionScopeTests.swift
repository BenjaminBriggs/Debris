import Fluent
import XCTVapor

@testable import App

/// Sessions exist only where the dashboard needs them, and the cookie is as
/// locked down as the environment allows.
final class SessionScopeTests: XCTestCase {
    /// The sessions middleware turns an unknown session cookie into a fresh
    /// row; on the API (and anywhere outside the dashboard) that would be an
    /// unauthenticated insert per request.
    func testNonDashboardRoutesNeverCreateSessionRows() async throws {
        let harness = try await DashboardHarness.make()
        do {
            let bogus = "debris_session=forged-session-id"
            for (method, path) in [
                (HTTPMethod.GET, "/api/v1/health"), (.GET, "/api/v1/ready"),
                (.POST, "/api/v1/reports"), (.POST, "/api/v1/metrics"), (.POST, "/api/v1/symbols"),
                (.GET, "/"), (.GET, "/does-not-exist"),
            ] {
                try await harness.app.test(method, path, beforeRequest: { req in
                    req.headers.replaceOrAdd(name: .cookie, value: bogus)
                }, afterResponse: { res async in
                    XCTAssertNil(res.headers.first(name: .setCookie), "\(path) set a cookie")
                })
            }
            let rows = try await harness.sessionRowCount()
            XCTAssertEqual(rows, 0)
        } catch {
            try? await harness.shutdown()
            throw error
        }
        try await harness.shutdown()
    }

    func testProductionSessionCookieIsHostPrefixedAndSecure() async throws {
        let harness = try await DashboardHarness.make(DashboardHarness.production)
        do {
            var setCookie = ""
            try await harness.app.test(.GET, "/dashboard/login", afterResponse: { res async in
                setCookie = res.headers.first(name: .setCookie) ?? ""
            })
            XCTAssertTrue(setCookie.hasPrefix("__Host-debris_session="), setCookie)
            for attribute in ["Secure", "HttpOnly", "Path=/", "SameSite=Lax"] {
                XCTAssertTrue(setCookie.contains(attribute), "missing \(attribute): \(setCookie)")
            }
            XCTAssertFalse(setCookie.contains("Domain="), setCookie)

            // Logout clears the cookie with an expiry browsers will honor for
            // a __Host- cookie: it must be Secure too.
            let signedIn = try await harness.login(email: "admin@debris.dev")
            let cookie = try XCTUnwrap(signedIn)
            let token = try await harness.csrfToken(cookie: cookie)
            try await harness.app.test(.POST, "/dashboard/logout", beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: cookie)
                try req.content.encode(["csrfToken": token], as: .urlEncodedForm)
            }, afterResponse: { res async in
                let cleared = res.headers.first(name: .setCookie) ?? ""
                XCTAssertTrue(cleared.hasPrefix("__Host-debris_session=;"), cleared)
                XCTAssertTrue(cleared.contains("Secure"), cleared)
            })
        } catch {
            try? await harness.shutdown()
            throw error
        }
        try await harness.shutdown()
    }

    func testDevelopmentSessionCookieStaysPlainForHTTP() async throws {
        let harness = try await DashboardHarness.make()
        do {
            try await harness.app.test(.GET, "/dashboard/login", afterResponse: { res async in
                let setCookie = res.headers.first(name: .setCookie) ?? ""
                XCTAssertTrue(setCookie.hasPrefix("debris_session="), setCookie)
                XCTAssertFalse(setCookie.contains("Secure"), setCookie)
            })
        } catch {
            try? await harness.shutdown()
            throw error
        }
        try await harness.shutdown()
    }

    func testExpiredSessionsArePurgedHourlyAndEverythingDaily() {
        XCTAssertEqual(Retention.work(forTick: 0), .fullPass)
        for tick in 1..<24 {
            XCTAssertEqual(Retention.work(forTick: tick), .sessionsOnly, "tick \(tick)")
        }
        XCTAssertEqual(Retention.work(forTick: 24), .fullPass)
    }
}
