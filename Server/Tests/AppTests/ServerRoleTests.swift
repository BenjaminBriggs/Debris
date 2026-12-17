import XCTVapor

@testable import App

/// `DEBRIS_ROLES`: one process serves everything by default, and the
/// endpoint devices reach can run apart from what the team uses.
final class ServerRoleTests: XCTestCase {
    private func withEnvironment(
        _ values: [String: String], _ body: () async throws -> Void
    ) async throws {
        let saved = values.keys.map { ($0, ProcessInfo.processInfo.environment[$0]) }
        for (key, value) in values { setenv(key, value, 1) }
        defer {
            for (key, value) in saved {
                if let value { setenv(key, value, 1) } else { unsetenv(key) }
            }
        }
        try await body()
    }

    private func status(_ method: HTTPMethod, _ path: String, on app: Application) async throws -> HTTPStatus {
        var status = HTTPStatus.imATeapot
        try await app.test(method, path) { response async in status = response.status }
        return status
    }

    func testUnsetMeansEveryRole() throws {
        XCTAssertEqual(try ServerRole.parse(nil), Set(ServerRole.allCases))
        XCTAssertEqual(try ServerRole.parse(" , "), Set(ServerRole.allCases))
        XCTAssertEqual(try ServerRole.parse("dashboard, Symbols,jobs"), [.dashboard, .symbols, .jobs])
    }

    func testUnknownRoleIsAnError() {
        XCTAssertThrowsError(try ServerRole.parse("ingest,dashbord")) { error in
            XCTAssertTrue("\(error)".contains("dashbord"))
        }
    }

    func testIngestProcessServesNoDashboardOrSymbols() async throws {
        try await withEnvironment(["DEBRIS_ROLES": "ingest"]) {
            let app = try await Application.make(.testing)
            do {
                try await configure(app)
                // Registered and refusing a missing key, against not registered.
                let reports = try await status(.POST, "api/v1/reports", on: app)
                let metrics = try await status(.POST, "api/v1/metrics", on: app)
                XCTAssertEqual([reports, metrics], [.unauthorized, .unauthorized])
                for path in ["", "dashboard", "dashboard/login", "dashboard/ops", "styles.css"] {
                    let found = try await status(.GET, path, on: app)
                    XCTAssertEqual(found, .notFound, path)
                }
                let symbols = try await status(.POST, "api/v1/symbols", on: app)
                XCTAssertEqual(symbols, .notFound)
                let ready = try await status(.GET, "api/v1/ready", on: app)
                XCTAssertEqual(ready, .ok)
            } catch {
                try await app.asyncShutdown()
                throw error
            }
            try await app.asyncShutdown()
        }
    }

    func testDashboardProcessAcceptsNoReports() async throws {
        try await withEnvironment(["DEBRIS_ROLES": "dashboard,symbols,jobs"]) {
            let app = try await Application.make(.testing)
            do {
                try await configure(app)
                let reports = try await status(.POST, "api/v1/reports", on: app)
                let metrics = try await status(.POST, "api/v1/metrics", on: app)
                XCTAssertEqual([reports, metrics], [.notFound, .notFound])
                let symbols = try await status(.POST, "api/v1/symbols", on: app)
                XCTAssertEqual(symbols, .unauthorized)
                let root = try await status(.GET, "", on: app)
                XCTAssertEqual(root, .seeOther)
            } catch {
                try await app.asyncShutdown()
                throw error
            }
            try await app.asyncShutdown()
        }
    }

    func testIngestProcessNeedsNoSignInSettings() {
        let database = "postgres://debris:secret@db.internal:5432/debris?sslmode=require"
        XCTAssertEqual(
            ProductionConfig.problems(in: ["DEBRIS_ROLES": "ingest", "DATABASE_URL": database]), [])
        let dashboard = ProductionConfig.problems(
            in: ["DEBRIS_ROLES": "dashboard", "DATABASE_URL": database])
        XCTAssertEqual(dashboard.count, 4, "\(dashboard)")
        let typo = ProductionConfig.problems(in: ["DEBRIS_ROLES": "ingst", "DATABASE_URL": database])
        XCTAssertTrue(typo.contains { $0.contains("ingst") }, "\(typo)")
    }

    /// Apps upload to one origin while the team signs in on another.
    func testPlistAndSignInUseTheirOwnOrigins() async throws {
        try await withEnvironment([
            "PUBLIC_BASE_URL": "https://reports.example.com",
            "DASHBOARD_BASE_URL": "https://debris.internal.example.com/",
        ]) {
            XCTAssertEqual(
                DashboardAuthController.redirectURI(),
                "https://debris.internal.example.com/dashboard/auth/callback")
            XCTAssertTrue(
                AppRegistration.configPlist(apiKey: "dbr_x")
                    .contains("https://reports.example.com/api/v1/reports"))
        }
        var config = ProductionConfigTests().valid
        config["DASHBOARD_BASE_URL"] = "http://debris.internal.example.com"
        XCTAssertEqual(ProductionConfig.problems(in: config).count, 1)
    }
}
