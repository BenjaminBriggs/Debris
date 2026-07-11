import Fluent
import Vapor

/// Resolves `X-API-Key` to a registered app. 401 on missing/unknown key.
/// Bundle-ID binding (403) is enforced per report in IngestController.
struct APIKeyAuthenticator: AsyncMiddleware {
    struct AuthenticatedApp: Sendable {
        let id: UUID
        let bundleID: String
    }

    func respond(to request: Request, chainingTo next: AsyncResponder) async throws -> Response {
        guard let key = request.headers.first(name: "X-API-Key"), key.isEmpty == false else {
            throw Abort(.unauthorized, reason: "Missing X-API-Key header")
        }
        guard
            let app = try await AppModel.query(on: request.db)
                .filter(\.$apiKeyDigest == AppModel.digest(key))
                .first(),
            let appID = app.id
        else {
            throw Abort(.unauthorized, reason: "Unknown API key")
        }
        request.storage[AuthenticatedAppKey.self] = AuthenticatedApp(id: appID, bundleID: app.bundleID)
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
