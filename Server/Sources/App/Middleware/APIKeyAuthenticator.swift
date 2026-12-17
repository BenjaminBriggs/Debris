import Fluent
import Vapor

/// Resolves `X-API-Key` to a registered app. 401 on missing/unknown key.
/// Bundle-ID binding (403) is enforced per report in IngestController.
struct APIKeyAuthenticator: AsyncMiddleware {
    let gate: IngestGate

    struct AuthenticatedApp: Sendable {
        let id: UUID
        let bundleID: String
    }

    func respond(to request: Request, chainingTo next: AsyncResponder) async throws -> Response {
        guard let key = request.headers.first(name: "X-API-Key"), key.isEmpty == false else {
            throw Abort(.unauthorized, reason: "Missing X-API-Key header")
        }
        let match = try await gate.run {
            try await AppModel.query(on: request.db)
                .filter(\.$apiKeyDigest == AppModel.digest(key))
                .first()
        }
        guard
            let app = match,
            let appID = app.id
        else {
            throw Abort(.unauthorized, reason: "Unknown API key")
        }
        request.storage[AuthenticatedAppKey.self] = AuthenticatedApp(id: appID, bundleID: app.bundleID)
        return try await next.respond(to: request)
    }
}

/// Resolves `X-API-Key` against the *symbols* key digest — the CI/developer
/// secret, deliberately not the bundled ingest key. An app registered before
/// the split has no symbols key (NULL digest) and fails closed with 401.
struct SymbolsKeyAuthenticator: AsyncMiddleware {
    func respond(to request: Request, chainingTo next: AsyncResponder) async throws -> Response {
        guard let key = request.headers.first(name: "X-API-Key"), key.isEmpty == false else {
            throw Abort(.unauthorized, reason: "Missing X-API-Key header")
        }
        guard
            let app = try await AppModel.query(on: request.db)
                .filter(\.$symbolsKeyDigest == AppModel.digest(key))
                .first(),
            let appID = app.id
        else {
            throw Abort(
                .unauthorized,
                reason: "Unknown symbols key (the bundled ingest key does not authorize symbol upload)"
            )
        }
        request.storage[AuthenticatedAppKey.self] =
            APIKeyAuthenticator.AuthenticatedApp(id: appID, bundleID: app.bundleID)
        return try await next.respond(to: request)
    }
}

struct AuthenticatedAppKey: StorageKey {
    typealias Value = APIKeyAuthenticator.AuthenticatedApp
}

extension Request {
    var authenticatedApp: APIKeyAuthenticator.AuthenticatedApp? {
        storage[AuthenticatedAppKey.self]
    }
}
