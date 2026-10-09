import XCTVapor

@testable import App

final class ProductionConfigTests: XCTestCase {
    let valid = [
        "DATABASE_URL": "postgres://debris:secret@db.internal:5432/debris?sslmode=require",
        "PUBLIC_BASE_URL": "https://debris.example.com/",
        "OIDC_ISSUER": "https://accounts.example.com",
        "OIDC_CLIENT_ID": "debris",
        "OIDC_CLIENT_SECRET": "secret",
    ]

    func testCompleteConfigurationPasses() {
        XCTAssertEqual(ProductionConfig.problems(in: valid), [])
    }

    func testEveryMissingSettingIsReportedAtOnce() {
        let problems = ProductionConfig.problems(in: [:])
        XCTAssertEqual(problems.count, 5, "\(problems)")
        for key in ["DATABASE_URL", "PUBLIC_BASE_URL", "OIDC_ISSUER", "OIDC_CLIENT_ID", "OIDC_CLIENT_SECRET"] {
            XCTAssertTrue(problems.contains { $0.hasPrefix(key) }, "no problem names \(key)")
        }
        var blank = valid
        blank["OIDC_CLIENT_SECRET"] = "  "
        XCTAssertEqual(ProductionConfig.problems(in: blank).count, 1)
    }

    func testPlainHTTPDemoSeedAndTraceLoggingAreRefused() {
        var config = valid
        config["PUBLIC_BASE_URL"] = "http://debris.example.com"
        config["OIDC_ISSUER"] = "http://accounts.example.com"
        config["DEMO_SEED"] = "true"
        config["LOG_LEVEL"] = "trace"
        let problems = ProductionConfig.problems(in: config)
        XCTAssertEqual(problems.count, 4, "\(problems)")
        XCTAssertTrue(problems.contains { $0.hasPrefix("LOG_LEVEL=trace") })
        XCTAssertTrue(problems.contains { $0.contains("PUBLIC_BASE_URL must be an https") })
        XCTAssertTrue(problems.contains { $0.contains("OIDC_ISSUER must be an https") })
        XCTAssertTrue(problems.contains { $0.contains("DEMO_SEED") })
    }

    func testBaseURLTrailingSlashIsStripped() {
        XCTAssertEqual(PublicBaseURL.normalized("https://debris.example.com//"), "https://debris.example.com")
        XCTAssertNil(PublicBaseURL.normalized(""))
        XCTAssertNil(PublicBaseURL.normalized(nil))
    }

    /// The real boot path: a production app missing its settings refuses to
    /// configure, and the error names what is missing.
    func testProductionBootFailsClosed() async throws {
        let saved = ProcessInfo.processInfo.environment["OIDC_ISSUER"]
        unsetenv("OIDC_ISSUER")
        defer { if let saved { setenv("OIDC_ISSUER", saved, 1) } }
        let app = try await Application.make(DashboardHarness.production)
        do {
            try await configure(app)
            XCTFail("production configure must refuse a missing OIDC_ISSUER")
        } catch let error as ProductionConfig.Invalid {
            XCTAssertTrue(error.description.contains("OIDC_ISSUER is required"))
        }
        try await app.asyncShutdown()
    }
}
