import SQLKit
import Vapor

/// Health checks, registered whatever roles the process runs.
struct HealthController: RouteCollection {
    func boot(routes: RoutesBuilder) throws {
        let api = routes.grouped("api", "v1")
        // Liveness: the process answers. Readiness: the process can serve —
        // a dead DB pool must fail load-balancer checks instead of letting
        // every real request 500.
        api.get("health") { _ in ["status": "ok"] }
        api.get("ready") { req async throws -> [String: String] in
            guard let sql = req.db as? SQLDatabase else {
                throw Abort(.serviceUnavailable, reason: "No SQL database")
            }
            struct One: Decodable {
                let one: Int
            }
            do {
                _ = try await sql.raw("SELECT 1 AS one").first(decoding: One.self)
            } catch {
                throw Abort(.serviceUnavailable, reason: "Database unreachable")
            }
            return ["status": "ready"]
        }
    }
}
