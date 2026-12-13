import NIOConcurrencyHelpers
import Vapor

// MARK: - Configuration

/// Dashboard OIDC settings resolved from the environment. Resolution returns
/// `nil` when any required value is missing or empty, so the dashboard fails
/// closed: no configuration means no way in (mirrors the old empty-password
/// behaviour, but with no dev bypass — local dev runs the same flow against dex).
struct OIDCConfig: Sendable, Equatable {
    let issuer: String
    let clientID: String
    let clientSecret: String

    static func resolve(
        issuer: String?, clientID: String?, clientSecret: String?
    ) -> OIDCConfig? {
        guard
            let issuer = nonEmpty(issuer),
            let clientID = nonEmpty(clientID),
            let clientSecret = nonEmpty(clientSecret)
        else { return nil }

        // Normalize a trailing slash so discovery-URL building is consistent.
        let normalizedIssuer = issuer.hasSuffix("/") ? String(issuer.dropLast()) : issuer
        return OIDCConfig(
            issuer: normalizedIssuer, clientID: clientID, clientSecret: clientSecret
        )
    }

    static func fromEnvironment() -> OIDCConfig? {
        resolve(
            issuer: Environment.get("OIDC_ISSUER"),
            clientID: Environment.get("OIDC_CLIENT_ID"),
            clientSecret: Environment.get("OIDC_CLIENT_SECRET")
        )
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value, value.isEmpty == false else { return nil }
        return value
    }
}

// MARK: - Provider metadata / token response

struct OIDCMetadata: Content {
    let issuer: String
    let authorizationEndpoint: String
    let tokenEndpoint: String
    /// RP-initiated logout (OIDC RP-Initiated Logout 1.0). Optional: Google
    /// and dex don't publish one.
    var endSessionEndpoint: String? = nil

    enum CodingKeys: String, CodingKey {
        case issuer
        case authorizationEndpoint = "authorization_endpoint"
        case tokenEndpoint = "token_endpoint"
        case endSessionEndpoint = "end_session_endpoint"
    }
}

enum OIDCMetadataError: Error, Equatable {
    case issuerMismatch
    case insecureEndpoint(String)
}

/// Checks a discovery document before any of its endpoints are used. The
/// id_token is accepted unsigned on the strength of arriving over TLS from
/// the token endpoint, so in production every URL in play must be https —
/// otherwise anyone on the path to the IdP could mint any email, the
/// admin's included. Discovery's `issuer` must also be the configured one
/// (OIDC Discovery §4.3), so a document served for another issuer is refused.
func validateMetadata(
    _ metadata: OIDCMetadata, config: OIDCConfig, requireHTTPS: Bool
) throws {
    let issuer = metadata.issuer.hasSuffix("/") ? String(metadata.issuer.dropLast()) : metadata.issuer
    guard issuer == config.issuer else { throw OIDCMetadataError.issuerMismatch }
    guard requireHTTPS else { return }
    let endpoints = [config.issuer, metadata.authorizationEndpoint, metadata.tokenEndpoint]
        + (metadata.endSessionEndpoint.map { [$0] } ?? [])
    for url in endpoints {
        guard
            let components = URLComponents(string: url),
            components.scheme?.lowercased() == "https",
            components.host?.isEmpty == false
        else { throw OIDCMetadataError.insecureEndpoint(url) }
    }
}

struct OIDCTokenResponse: Content {
    let idToken: String

    enum CodingKeys: String, CodingKey {
        case idToken = "id_token"
    }
}

// MARK: - ID token claims and validation

/// The id_token claims Debris relies on. `aud` may be a string or an array per
/// the OIDC spec; `azp` and `email_verified` may be absent.
struct IDTokenClaims: Codable {
    let iss: String
    let aud: Audience
    let azp: String?
    let exp: Double
    let nonce: String?
    let email: String?
    let emailVerified: Bool?

    init(
        iss: String, aud: Audience, azp: String? = nil, exp: Double, nonce: String?,
        email: String?, emailVerified: Bool?
    ) {
        self.iss = iss
        self.aud = aud
        self.azp = azp
        self.exp = exp
        self.nonce = nonce
        self.email = email
        self.emailVerified = emailVerified
    }

    enum CodingKeys: String, CodingKey {
        case iss, aud, azp, exp, nonce, email
        case emailVerified = "email_verified"
    }

    enum Audience: Codable {
        case single(String)
        case multiple([String])

        var values: [String] {
            switch self {
            case .single(let value): [value]
            case .multiple(let values): values
            }
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let value = try? container.decode(String.self) {
                self = .single(value)
            } else {
                self = .multiple(try container.decode([String].self))
            }
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case .single(let value): try container.encode(value)
            case .multiple(let values): try container.encode(values)
            }
        }
    }
}

enum OIDCError: Error {
    case malformedIDToken
    case discoveryFailed
    case tokenExchangeFailed
}

enum IDTokenValidationError: Error, Equatable {
    case issuerMismatch
    case audienceMismatch
    case authorizedPartyMismatch
    case expired
    case nonceMismatch
    case emailMissing
    case emailNotVerified
}

/// Decodes the id_token payload. Signature verification is intentionally not
/// performed: the token arrives directly over TLS from the token endpoint in
/// the authorization-code flow, where OIDC (§3.1.3.7) does not require it.
func decodeIDTokenClaims(_ idToken: String) throws -> IDTokenClaims {
    let segments = idToken.split(separator: ".", omittingEmptySubsequences: false)
    guard segments.count >= 2, let payload = base64URLDecode(String(segments[1])) else {
        throw OIDCError.malformedIDToken
    }
    return try JSONDecoder().decode(IDTokenClaims.self, from: payload)
}

/// Validates the claims and returns the lowercased email. Authorization is
/// separate: the caller checks the returned email against the DB access list.
///
/// `requireVerifiedEmail` is set while the access list holds any `@domain`
/// entry: on an IdP that lets users set their own address, an unverified
/// `anyone@company.com` would otherwise match `@company.com`. An explicit
/// `email_verified: false` is always refused.
func validateIDToken(
    _ claims: IDTokenClaims, config: OIDCConfig, expectedNonce: String,
    requireVerifiedEmail: Bool = false, now: Date = Date()
) throws -> String {
    guard claims.iss == config.issuer else { throw IDTokenValidationError.issuerMismatch }
    guard claims.aud.values.contains(config.clientID) else {
        throw IDTokenValidationError.audienceMismatch
    }
    // OIDC Core §3.1.3.7: with several audiences (or any azp at all) the
    // token must have been issued to this client specifically.
    if claims.aud.values.count > 1 || claims.azp != nil {
        guard claims.azp == config.clientID else {
            throw IDTokenValidationError.authorizedPartyMismatch
        }
    }
    guard claims.exp > now.timeIntervalSince1970 else { throw IDTokenValidationError.expired }
    guard let nonce = claims.nonce, nonce == expectedNonce else {
        throw IDTokenValidationError.nonceMismatch
    }
    guard let email = claims.email, email.isEmpty == false else {
        throw IDTokenValidationError.emailMissing
    }
    if claims.emailVerified == false
        || (requireVerifiedEmail && claims.emailVerified != true)
    {
        throw IDTokenValidationError.emailNotVerified
    }
    return email.lowercased()
}

func base64URLDecode(_ string: String) -> Data? {
    var normalized = string
        .replacingOccurrences(of: "-", with: "+")
        .replacingOccurrences(of: "_", with: "/")
    let remainder = normalized.count % 4
    if remainder > 0 {
        normalized += String(repeating: "=", count: 4 - remainder)
    }
    return Data(base64Encoded: normalized)
}

// MARK: - PKCE and random tokens

enum PKCE {
    static func verifier() -> String { [UInt8].random(count: 32).base64URLEncodedString() }

    static func challenge(for verifier: String) -> String {
        Array(SHA256.hash(data: Data(verifier.utf8))).base64URLEncodedString()
    }
}

func randomURLSafeToken() -> String { [UInt8].random(count: 32).base64URLEncodedString() }

// MARK: - Provider client

/// Seam for the two network calls to the IdP, so tests can inject a fake
/// provider instead of standing up a real server.
protocol OIDCClient: Sendable {
    func metadata(_ req: Request, issuer: String) async throws -> OIDCMetadata
    func exchange(
        _ req: Request, tokenEndpoint: String, code: String,
        redirectURI: String, verifier: String, config: OIDCConfig
    ) async throws -> OIDCTokenResponse
}

/// Per-issuer discovery documents with a TTL, so a rotated endpoint (or a
/// document fetched during an incident) is re-read within the hour instead
/// of living for the process lifetime. Only successful fetches are stored.
struct DiscoveryCache: Sendable {
    static let ttl: TimeInterval = 60 * 60

    private struct Entry: Sendable {
        let metadata: OIDCMetadata
        let fetchedAt: Date
    }

    private var entries: [String: Entry] = [:]

    func lookup(_ issuer: String, now: Date) -> OIDCMetadata? {
        guard let entry = entries[issuer], now.timeIntervalSince(entry.fetchedAt) < Self.ttl else {
            return nil
        }
        return entry.metadata
    }

    mutating func store(_ metadata: OIDCMetadata, for issuer: String, now: Date) {
        entries[issuer] = Entry(metadata: metadata, fetchedAt: now)
    }
}

/// Live client backed by Vapor's HTTP client. Caches discovery per issuer.
final class LiveOIDCClient: OIDCClient {
    private let cache = NIOLockedValueBox(DiscoveryCache())

    func metadata(_ req: Request, issuer: String) async throws -> OIDCMetadata {
        if let cached = cache.withLockedValue({ $0.lookup(issuer, now: Date()) }) { return cached }
        let response = try await req.client.get(URI(string: issuer + "/.well-known/openid-configuration"))
        guard response.status == .ok else { throw OIDCError.discoveryFailed }
        let metadata = try response.content.decode(OIDCMetadata.self)
        cache.withLockedValue { $0.store(metadata, for: issuer, now: Date()) }
        return metadata
    }

    func exchange(
        _ req: Request, tokenEndpoint: String, code: String,
        redirectURI: String, verifier: String, config: OIDCConfig
    ) async throws -> OIDCTokenResponse {
        struct Form: Content {
            let grantType: String
            let code: String
            let redirectURI: String
            let clientID: String
            let clientSecret: String
            let codeVerifier: String

            enum CodingKeys: String, CodingKey {
                case grantType = "grant_type"
                case code
                case redirectURI = "redirect_uri"
                case clientID = "client_id"
                case clientSecret = "client_secret"
                case codeVerifier = "code_verifier"
            }
        }
        let form = Form(
            grantType: "authorization_code", code: code, redirectURI: redirectURI,
            clientID: config.clientID, clientSecret: config.clientSecret, codeVerifier: verifier
        )
        let response = try await req.client.post(URI(string: tokenEndpoint)) { request in
            try request.content.encode(form, as: .urlEncodedForm)
        }
        guard response.status == .ok else { throw OIDCError.tokenExchangeFailed }
        return try response.content.decode(OIDCTokenResponse.self)
    }
}

extension Application {
    private struct OIDCClientKey: StorageKey {
        typealias Value = OIDCClient
    }

    /// The dashboard's OIDC provider client. Defaults to the live client;
    /// tests assign a fake before exercising the flow.
    var oidcClient: OIDCClient {
        get {
            if let existing = storage[OIDCClientKey.self] { return existing }
            let client = LiveOIDCClient()
            storage[OIDCClientKey.self] = client
            return client
        }
        set { storage[OIDCClientKey.self] = newValue }
    }
}
