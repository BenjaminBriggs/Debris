import XCTVapor

@testable import App

final class ProductionConfigTests: XCTestCase {
    static let valid = [
        "DATABASE_URL": "postgres://debris:secret@db.internal:5432/debris?sslmode=require",
        "PUBLIC_BASE_URL": "https://debris.example.com/",
        "OIDC_ISSUER": "https://accounts.example.com",
        "OIDC_CLIENT_ID": "debris",
        "OIDC_CLIENT_SECRET": "secret",
    ]
    let valid = ProductionConfigTests.valid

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

    // MARK: - Database TLS

    func testRemoteDatabaseWithoutRequiredTLSIsRefused() {
        for url in [
            "postgres://debris:secret@db.example.com:5432/debris",
            "postgres://debris:secret@db.example.com/debris?sslmode=prefer",
            "postgresql://debris:secret@10.0.0.5/debris?sslmode=disable",
            "postgres://debris:secret@db.example.com/debris?sslmode=require&tlsmode=prefer",
        ] {
            var config = valid
            config["DATABASE_URL"] = url
            let problems = ProductionConfig.problems(in: config)
            XCTAssertEqual(problems.count, 1, url)
            XCTAssertTrue(problems.first?.hasPrefix("DATABASE_URL names a remote host") == true, url)
        }
    }

    func testVerifiedTLSLocalHostsAndExplicitOptOutsPass() {
        for url in [
            "postgres://debris:secret@db.example.com/debris?sslmode=require",
            "postgres://debris:secret@db.example.com/debris?sslmode=verify-full",
            "postgres://debris:secret@db.example.com/debris?tlsmode=verify-ca",
            "postgres://debris:secret@postgres:5432/debris",
            "postgres://debris:secret@localhost:5432/debris",
            "postgres://debris:secret@127.0.0.1:5432/debris",
            "postgres+uds://debris@localhost/var/run/postgresql/.s.PGSQL.5432#debris",
        ] {
            var config = valid
            config["DATABASE_URL"] = url
            XCTAssertEqual(ProductionConfig.problems(in: config), [], url)
        }
        var withCA = valid
        withCA["DATABASE_URL"] = "postgres://debris:secret@db.example.com/debris"
        withCA["DATABASE_CA_FILE"] = "/run/secrets/rds-ca.pem"
        XCTAssertEqual(ProductionConfig.problems(in: withCA), [])
        var optOut = valid
        optOut["DATABASE_URL"] = "postgres://debris:secret@10.0.0.5/debris"
        optOut["DATABASE_ALLOW_PLAINTEXT"] = "true"
        XCTAssertEqual(ProductionConfig.problems(in: optOut), [])
    }

    // MARK: - Hardened environments

    /// Hardening used to switch on only for an environment named exactly
    /// `production`, so a `staging` deploy got no config validation, HSTS,
    /// Secure cookies, https-only OIDC or bootstrap lock.
    func testEveryEnvironmentButDevelopmentAndTestingIsHardened() {
        XCTAssertTrue(Environment.production.isHardened)
        XCTAssertTrue(Environment(name: "staging").isHardened)
        XCTAssertFalse(Environment.development.isHardened)
        XCTAssertFalse(Environment.testing.isHardened)
        XCTAssertFalse(AccessList.bootstrapPermitted(in: Environment(name: "staging"), flag: nil))
        XCTAssertTrue(AccessList.bootstrapPermitted(in: .development, flag: nil))
    }

    func testStagingBootFailsClosed() async throws {
        let saved = ProcessInfo.processInfo.environment["OIDC_ISSUER"]
        unsetenv("OIDC_ISSUER")
        defer { if let saved { setenv("OIDC_ISSUER", saved, 1) } }
        let app = try await Application.make(
            Environment(name: "staging", arguments: ["vapor", "harness"]))
        do {
            try await configure(app)
            XCTFail("a staging configure must refuse a missing OIDC_ISSUER")
        } catch let error as ProductionConfig.Invalid {
            XCTAssertTrue(error.description.contains("OIDC_ISSUER is required"))
        }
        try await app.asyncShutdown()
    }
}
