import XCTVapor

@testable import App

/// The nav's light/dark toggle: a cookie set by a CSRF-checked POST, read
/// back into `<html data-theme>`, with the return path kept on the dashboard.
final class ThemeTests: XCTestCase {
    var harness: DashboardHarness!
    var app: Application { harness.app }

    override func setUp() async throws {
        harness = try await DashboardHarness.make()
    }

    override func tearDown() async throws {
        try await harness.shutdown()
    }

    func signIn() async throws -> String {
        let cookie = try await harness.login(email: "admin@debris.dev")
        return try XCTUnwrap(cookie)
    }

    func page(_ path: String, cookie: String) async throws -> String {
        var html = ""
        try await app.test(.GET, path, beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: cookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            html = res.body.string
        })
        return html
    }

    /// POSTs the toggle; returns the status, Location and theme Set-Cookie.
    func toggle(
        cookie: String, fields: [String: String]
    ) async throws -> (status: HTTPStatus, location: String?, setCookie: String?) {
        var result: (HTTPStatus, String?, String?) = (.ok, nil, nil)
        try await app.test(.POST, "/dashboard/theme", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: cookie)
            try req.content.encode(fields, as: .urlEncodedForm)
        }, afterResponse: { res async in
            result = (
                res.status,
                res.headers.first(name: .location),
                res.headers[.setCookie].first { $0.hasPrefix("\(DashboardTheme.cookieName)=") }
            )
        })
        return result
    }

    func testPagesFollowTheSystemUntilAThemeIsChosen() async throws {
        let session = try await signIn()
        let html = try await page("/dashboard", cookie: session)
        XCTAssertTrue(html.contains(#"<html lang="en" data-theme="auto">"#))
        // The toggle posts back to the page it is on.
        XCTAssertTrue(html.contains(#"action="/dashboard/theme""#))
        XCTAssertTrue(html.contains(#"name="back" value="/dashboard""#))
        for value in ["dark", "light", "auto"] {
            XCTAssertTrue(html.contains(#"name="theme" value="\#(value)""#), value)
        }

        // A cookie the server didn't write is ignored, never echoed.
        let forged = try await page("/dashboard", cookie: "\(session); debris_theme=%22%3E%3Cscript%3E")
        XCTAssertTrue(forged.contains(#"data-theme="auto""#))
        XCTAssertFalse(forged.contains("<script>"))
    }

    func testChoosingAThemeSetsACookieAndReturnsToThePage() async throws {
        let session = try await signIn()
        let token = try await harness.csrfToken(cookie: session)

        let dark = try await toggle(cookie: session, fields: [
            "csrfToken": token, "theme": "dark", "back": "/dashboard/ops?x=1&y=2",
        ])
        XCTAssertEqual(dark.status, .seeOther)
        XCTAssertEqual(dark.location, "/dashboard/ops?x=1&y=2")
        let setCookie = try XCTUnwrap(dark.setCookie)
        XCTAssertTrue(setCookie.hasPrefix("debris_theme=dark;"), setCookie)
        XCTAssertTrue(setCookie.contains("Max-Age=\(DashboardTheme.cookieLifetime)"), setCookie)
        XCTAssertTrue(setCookie.contains("HttpOnly"), setCookie)
        XCTAssertTrue(setCookie.contains("SameSite=Lax"), setCookie)

        let html = try await page("/dashboard", cookie: "\(session); debris_theme=dark")
        XCTAssertTrue(html.contains(#"<html lang="en" data-theme="dark">"#))

        // "auto" clears the choice.
        let auto = try await toggle(cookie: "\(session); debris_theme=dark", fields: [
            "csrfToken": token, "theme": "auto", "back": "/dashboard",
        ])
        XCTAssertEqual(auto.status, .seeOther)
        let cleared = try XCTUnwrap(auto.setCookie)
        XCTAssertTrue(cleared.hasPrefix("debris_theme=;"), cleared)
        XCTAssertTrue(cleared.contains("Max-Age=0"), cleared)
    }

    func testThePagesOwnPathAndQueryAreTheReturnPath() async throws {
        let session = try await signIn()
        let html = try await page("/dashboard/ops?a=1&b=2", cookie: session)
        // Escaped in the attribute; the browser sends it back unescaped.
        XCTAssertTrue(html.contains(#"name="back" value="/dashboard/ops?a=1&amp;b=2""#))
    }

    func testToggleRequiresCSRFAndAKnownTheme() async throws {
        let session = try await signIn()
        let token = try await harness.csrfToken(cookie: session)

        let forged = try await toggle(cookie: session, fields: ["theme": "dark", "back": "/dashboard"])
        XCTAssertEqual(forged.status, .forbidden)
        XCTAssertNil(forged.setCookie)

        let unknown = try await toggle(cookie: session, fields: [
            "csrfToken": token, "theme": "sepia", "back": "/dashboard",
        ])
        XCTAssertEqual(unknown.status, .badRequest)
        XCTAssertNil(unknown.setCookie)

        // Signed out: the auth middleware answers first.
        let signedOut = try await toggle(cookie: "", fields: ["theme": "dark"])
        XCTAssertEqual(signedOut.status, .seeOther)
        XCTAssertEqual(signedOut.location, "/dashboard/login")
        XCTAssertNil(signedOut.setCookie)
    }

    /// The return path can't be pointed off the dashboard.
    func testReturnPathStaysOnTheDashboard() {
        XCTAssertEqual(ThemeController.returnPath("/dashboard/groups?app=x"), "/dashboard/groups?app=x")
        XCTAssertEqual(ThemeController.returnPath("/dashboard"), "/dashboard")
        for hostile in [
            nil, "", "https://evil.test/dashboard", "//evil.test/dashboard",
            "/dashboardx", "/elsewhere", "/dashboard\\@evil.test", "/dashboard\r\nX: y",
        ] {
            XCTAssertEqual(ThemeController.returnPath(hostile), "/dashboard", String(describing: hostile))
        }
    }
}
