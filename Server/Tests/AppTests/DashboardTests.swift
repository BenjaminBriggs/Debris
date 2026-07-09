import DebrisModels
import Fluent
import XCTVapor

@testable import App

final class DashboardTests: XCTestCase {
    var app: Application!

    override func setUp() async throws {
        setenv("DASHBOARD_PASSWORD", "test-password", 1)
        app = try await Application.make(.testing)
        try await configure(app)
        try await app.autoRevert()
        try await app.autoMigrate()
    }

    override func tearDown() async throws {
        try await app.asyncShutdown()
        app = nil
    }

    func testDashboardRedirectsToLoginWhenUnauthenticated() async throws {
        try await app.test(.GET, "/dashboard") { res async in
            XCTAssertEqual(res.status, .seeOther)
            XCTAssertEqual(res.headers.first(name: .location), "/dashboard/login")
        }
    }

    func testWrongPasswordRejected() async throws {
        try await app.test(.POST, "/dashboard/login", beforeRequest: { req in
            try req.content.encode(["password": "nope"], as: .urlEncodedForm)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .unauthorized)
        })
    }

    func testLoginThenOverview() async throws {
        var cookie: String?
        try await app.test(.POST, "/dashboard/login", beforeRequest: { req in
            try req.content.encode(["password": "test-password"], as: .urlEncodedForm)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .seeOther)
            cookie = res.headers.first(name: .setCookie)
        })

        let sessionCookie = try XCTUnwrap(cookie).components(separatedBy: ";")[0]
        try await app.test(.GET, "/dashboard", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .ok)
            let body = res.body.string
            XCTAssertTrue(body.contains("Overview"))
            // CSP guarantees the no-external-requests property.
            XCTAssertEqual(
                res.headers.first(name: .contentSecurityPolicy),
                "default-src 'self'; img-src 'self' data:; style-src 'self'"
            )
        })
    }

    func testConfigPlistDownload() async throws {
        let registered = AppModel(name: "Demo", bundleID: "com.example.demo")
        try await registered.create(on: app.db)

        var cookie: String?
        try await app.test(.POST, "/dashboard/login", beforeRequest: { req in
            try req.content.encode(["password": "test-password"], as: .urlEncodedForm)
        }, afterResponse: { res async in
            cookie = res.headers.first(name: .setCookie)
        })
        let sessionCookie = try XCTUnwrap(cookie).components(separatedBy: ";")[0]

        try await app.test(
            .GET, "/dashboard/apps/\(registered.id!.uuidString)/config.plist",
            beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: sessionCookie)
            },
            afterResponse: { res async in
                XCTAssertEqual(res.status, .ok)
                let body = res.body.string
                XCTAssertTrue(body.contains("<key>endpoint_url</key>"))
                XCTAssertTrue(body.contains(registered.apiKey))
                XCTAssertTrue(body.contains("/api/v1/reports"))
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
        let svg = SVGChart.rows([
            .init(label: "crash", count: 10),
            .init(label: "hang", count: 2),
        ])
        XCTAssertTrue(svg.contains("crash"))
        XCTAssertTrue(svg.contains(">10</text>"))
    }

    func testEmptyDataRendersPlaceholder() {
        XCTAssertTrue(SVGChart.columns([]).contains("No data yet"))
        XCTAssertTrue(SVGChart.rows([]).contains("No data yet"))
    }
}

final class CallStackFormatterTests: XCTestCase {
    func testFormatsFixtureThreads() throws {
        let url = Bundle.module.url(
            forResource: "Fixtures/simulated-crash-diagnostic", withExtension: "json"
        )!
        let payload = try JSONValue(data: Data(contentsOf: url))
        let threads = CallStackFormatter.threads(from: payload["callStackTree"]!)

        XCTAssertEqual(threads.count, 2)
        XCTAssertTrue(threads[0].attributed)
        XCTAssertEqual(threads[0].frames.count, 4)
        XCTAssertEqual(threads[0].frames[0].text, "DemoApp + 0x7b")
        XCTAssertEqual(threads[0].frames[0].depth, 0)
        XCTAssertEqual(threads[0].frames[3].depth, 3)
    }
}
