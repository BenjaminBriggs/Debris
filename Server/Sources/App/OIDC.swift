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
    /// Lowercased allowlist entries: full emails (`a@b.com`) and/or domain
    /// suffixes (`@b.com`).
    let allowedEmails: [String]

    static func resolve(
        issuer: String?, clientID: String?, clientSecret: String?, allowedEmails: String?
    ) -> OIDCConfig? {
        guard
            let issuer = nonEmpty(issuer),
            let clientID = nonEmpty(clientID),
            let clientSecret = nonEmpty(clientSecret),
            let allowedRaw = nonEmpty(allowedEmails)
        else { return nil }

        let allowed = allowedRaw
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .filter { $0.isEmpty == false }
        guard allowed.isEmpty == false else { return nil }

        // Normalize a trailing slash so discovery-URL building is consistent.
        let normalizedIssuer = issuer.hasSuffix("/") ? String(issuer.dropLast()) : issuer
        return OIDCConfig(
            issuer: normalizedIssuer, clientID: clientID,
            clientSecret: clientSecret, allowedEmails: allowed
        )
    }

    static func fromEnvironment() -> OIDCConfig? {
        resolve(
            issuer: Environment.get("OIDC_ISSUER"),
            clientID: Environment.get("OIDC_CLIENT_ID"),
            clientSecret: Environment.get("OIDC_CLIENT_SECRET"),
            allowedEmails: Environment.get("DASHBOARD_ALLOWED_EMAILS")
        )
    }

    /// Case-insensitive allowlist check. An `@domain` entry matches any address
    /// in that domain; anything else must match a full address.
    func allows(email: String) -> Bool {
        let candidate = email.lowercased()
        return allowedEmails.contains { entry in
            if entry.hasPrefix("@") { return candidate.hasSuffix(entry) }
            return candidate == entry
        }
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

    enum CodingKeys: String, CodingKey {
        case issuer
        case authorizationEndpoint = "authorization_endpoint"
        case tokenEndpoint = "token_endpoint"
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
/// the OIDC spec; `email_verified` may be absent.
struct IDTokenClaims: Codable {
    let iss: String
    let aud: Audience
    let exp: Double
    let nonce: String?
    let email: String?
    let emailVerified: Bool?

    enum CodingKeys: String, CodingKey {
        case iss, aud, exp, nonce, email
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
    case expired
    case nonceMismatch
    case emailMissing
    case emailNotVerified
    case emailNotAllowed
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

/// Validates the claims and returns the lowercased, allowlisted email.
func validateIDToken(
    _ claims: IDTokenClaims, config: OIDCConfig, expectedNonce: String, now: Date = Date()
) throws -> String {
    guard claims.iss == config.issuer else { throw IDTokenValidationError.issuerMismatch }
    guard claims.aud.values.contains(config.clientID) else {
        throw IDTokenValidationError.audienceMismatch
    }
    guard claims.exp > now.timeIntervalSince1970 else { throw IDTokenValidationError.expired }
    guard let nonce = claims.nonce, nonce == expectedNonce else {
        throw IDTokenValidationError.nonceMismatch
    }
    guard let email = claims.email, email.isEmpty == false else {
        throw IDTokenValidationError.emailMissing
    }
    // email_verified must be true when present; absence is tolerated.
    if let verified = claims.emailVerified, verified == false {
        throw IDTokenValidationError.emailNotVerified
    }
    guard config.allows(email: email) else { throw IDTokenValidationError.emailNotAllowed }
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

/// Live client backed by Vapor's HTTP client. Caches discovery per issuer.
final class LiveOIDCClient: OIDCClient {
    private let cache = NIOLockedValueBox<[String: OIDCMetadata]>([:])

    func metadata(_ req: Request, issuer: String) async throws -> OIDCMetadata {
        if let cached = cache.withLockedValue({ $0[issuer] }) { return cached }
        let response = try await req.client.get(URI(string: issuer + "/.well-known/openid-configuration"))
        guard response.status == .ok else { throw OIDCError.discoveryFailed }
        let metadata = try response.content.decode(OIDCMetadata.self)
        cache.withLockedValue { $0[issuer] = metadata }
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
