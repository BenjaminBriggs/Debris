import Fluent
import XCTVapor

@testable import App

/// Discovery, token and callback hardening: TLS and issuer checks on the
/// discovery document, the azp rule, verified email under domain entries,
/// the discovery TTL, and the callback's handling of IdP errors and the
/// pre-login session.
final class OIDCHardeningTests: XCTestCase {
    let config = OIDCConfig(
        issuer: "https://idp.test", clientID: "debris-dashboard", clientSecret: "secret"
    )

    func metadata(
        issuer: String = "https://idp.test",
        authorize: String = "https://idp.test/authorize",
        token: String = "https://idp.test/token"
    ) -> OIDCMetadata {
        OIDCMetadata(issuer: issuer, authorizationEndpoint: authorize, tokenEndpoint: token)
    }

    // MARK: - Discovery document

    func testDiscoveryIssuerMustMatchConfiguredIssuer() {
        XCTAssertThrowsError(
            try validateMetadata(
                metadata(issuer: "https://evil.test"), config: config, requireHTTPS: false
            )
        ) { XCTAssertEqual($0 as? OIDCMetadataError, .issuerMismatch) }
        // A trailing slash on either side is the same issuer.
        XCTAssertNoThrow(
            try validateMetadata(
                metadata(issuer: "https://idp.test/"), config: config, requireHTTPS: true
            )
        )
    }

    func testProductionRequiresHTTPSOnIssuerAndEveryEndpoint() {
        let httpConfig = OIDCConfig(
            issuer: "http://idp.test", clientID: "debris-dashboard", clientSecret: "s"
        )
        for (candidate, config) in [
            (metadata(issuer: "http://idp.test"), httpConfig),
            (metadata(authorize: "http://idp.test/authorize"), config),
            (metadata(token: "http://idp.test/token"), config),
        ] {
            XCTAssertThrowsError(
                try validateMetadata(candidate, config: config, requireHTTPS: true)
            ) {
                guard case .insecureEndpoint = $0 as? OIDCMetadataError else {
                    return XCTFail("expected insecureEndpoint, got \($0)")
                }
            }
            // Dev (dex over http) is allowed outside production.
            XCTAssertNoThrow(try validateMetadata(candidate, config: config, requireHTTPS: false))
        }
    }

    func testDiscoveryCacheExpiresAfterAnHour() {
        var cache = DiscoveryCache()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertNil(cache.lookup("https://idp.test", now: start))
        cache.store(metadata(), for: "https://idp.test", now: start)
        XCTAssertNotNil(cache.lookup("https://idp.test", now: start.addingTimeInterval(59 * 60)))
        XCTAssertNil(cache.lookup("https://idp.test", now: start.addingTimeInterval(61 * 60)))
        XCTAssertNil(cache.lookup("https://other.test", now: start))
    }

    // MARK: - id_token claims

    func claims(
        aud: IDTokenClaims.Audience = .single("debris-dashboard"), azp: String? = nil,
        emailVerified: Bool? = true
    ) -> IDTokenClaims {
        IDTokenClaims(
            iss: "https://idp.test", aud: aud, azp: azp,
            exp: Date().addingTimeInterval(300).timeIntervalSince1970,
            nonce: "N", email: "admin@debris.dev", emailVerified: emailVerified
        )
    }

    func testMultipleAudiencesRequireThisClientAsAuthorizedParty() {
        let multiple = IDTokenClaims.Audience.multiple(["other", "debris-dashboard"])
        XCTAssertThrowsError(
            try validateIDToken(claims(aud: multiple), config: config, expectedNonce: "N")
        ) { XCTAssertEqual($0 as? IDTokenValidationError, .authorizedPartyMismatch) }
        XCTAssertThrowsError(
            try validateIDToken(
                claims(aud: multiple, azp: "other"), config: config, expectedNonce: "N"
            )
        ) { XCTAssertEqual($0 as? IDTokenValidationError, .authorizedPartyMismatch) }
        XCTAssertNoThrow(
            try validateIDToken(
                claims(aud: multiple, azp: "debris-dashboard"), config: config, expectedNonce: "N"
            )
        )
        // A single audience with a foreign azp is still a token for someone else.
        XCTAssertThrowsError(
            try validateIDToken(claims(azp: "other"), config: config, expectedNonce: "N")
        ) { XCTAssertEqual($0 as? IDTokenValidationError, .authorizedPartyMismatch) }
    }

    func testVerifiedEmailRequiredWhileDomainEntriesExist() {
        XCTAssertThrowsError(
            try validateIDToken(
                claims(emailVerified: nil), config: config, expectedNonce: "N",
                requireVerifiedEmail: true
            )
        ) { XCTAssertEqual($0 as? IDTokenValidationError, .emailNotVerified) }
        XCTAssertNoThrow(
            try validateIDToken(
                claims(emailVerified: true), config: config, expectedNonce: "N",
                requireVerifiedEmail: true
            )
        )
        // With exact-address entries only, an absent claim is tolerated…
        XCTAssertNoThrow(
            try validateIDToken(claims(emailVerified: nil), config: config, expectedNonce: "N")
        )
        // …but an explicit false never is.
        XCTAssertThrowsError(
            try validateIDToken(claims(emailVerified: false), config: config, expectedNonce: "N")
        ) { XCTAssertEqual($0 as? IDTokenValidationError, .emailNotVerified) }
    }

    // MARK: - Callback flow

    func testUnverifiedEmailCannotMatchADomainEntry() async throws {
        let harness = try await DashboardHarness.make()
        do {
            // The default list holds @allowed.com, so verification is required
            // even for the exact-address admin entry.
            let refused = try await harness.login(email: "anyone@allowed.com", emailVerified: nil)
            XCTAssertNil(refused)
            let admin = try await harness.login(email: "admin@debris.dev", emailVerified: nil)
            XCTAssertNil(admin)
            let verified = try await harness.login(email: "anyone@allowed.com", emailVerified: true)
            XCTAssertNotNil(verified)
        } catch {
            try? await harness.shutdown()
            throw error
        }
        try await harness.shutdown()
    }

    func testDiscoveryForAnotherIssuerIsRefusedAtLogin() async throws {
        let harness = try await DashboardHarness.make()
        do {
            harness.app.oidcClient = StubOIDCClient(meta: metadata(issuer: "https://evil.test"))
            try await harness.app.test(.GET, "/dashboard/login", afterResponse: { res async in
                XCTAssertEqual(res.status, .serviceUnavailable)
                XCTAssertNil(res.headers.first(name: .location))
            })
        } catch {
            try? await harness.shutdown()
            throw error
        }
        try await harness.shutdown()
    }

    func testProviderErrorTextIsNeverReflected() async throws {
        let harness = try await DashboardHarness.make()
        do {
            let marker = "Call+1-555-0100+to+restore+access"
            try await harness.app.test(
                .GET, "/dashboard/auth/callback?error=\(marker)",
                afterResponse: { res async in
                    XCTAssertEqual(res.status, .unauthorized)
                    XCTAssertFalse(res.body.string.contains("555-0100"))
                    XCTAssertTrue(res.body.string.contains("identity provider reported an error"))
                }
            )
        } catch {
            try? await harness.shutdown()
            throw error
        }
        try await harness.shutdown()
    }

    func testLoginDeletesThePreLoginSessionRow() async throws {
        let harness = try await DashboardHarness.make()
        do {
            let (preLogin, state, nonce) = try await harness.startLogin()
            let before = try await harness.sessionRowCount()
            XCTAssertEqual(before, 1)
            let result = try await harness.callback(
                cookie: preLogin, state: state,
                idToken: harness.idToken(nonce: nonce, email: "admin@debris.dev")
            )
            XCTAssertEqual(result.status, .seeOther)
            let authenticated = try XCTUnwrap(result.cookie)
            XCTAssertNotEqual(authenticated, preLogin)
            // Only the authenticated session remains; the pre-login cookie no
            // longer resolves to anything.
            let after = try await harness.sessionRowCount()
            XCTAssertEqual(after, 1)
            try await harness.app.test(.GET, "/dashboard", beforeRequest: { req in
                req.headers.replaceOrAdd(name: .cookie, value: preLogin)
            }, afterResponse: { res async in
                XCTAssertEqual(res.status, .seeOther)
                XCTAssertEqual(res.headers.first(name: .location), "/dashboard/login")
            })
        } catch {
            try? await harness.shutdown()
            throw error
        }
        try await harness.shutdown()
    }
}
