import Fluent
import Foundation
import SQLKit
import Vapor

/// Writes and reads the admin audit trail (see `CreateAdminEvent`). Every
/// state-changing dashboard action records one row: actor email, a stable
/// action slug, a human-readable target, day-coarse date. Ordering within a
/// day is arbitrary — day-coarse is the privacy-consistent resolution.
enum AdminEvents {
    struct Event: Codable {
        let actor: String
        let action: String
        let target: String
        let day: Date
    }

    static func record(
        actor: String, action: String, target: String, on database: any Database
    ) async throws {
        guard let sql = database as? SQLDatabase else { return }
        try await sql.raw(
            """
            INSERT INTO admin_events (id, actor, action, target, day)
            VALUES (\(bind: UUID()), \(bind: actor), \(bind: action),
                    \(bind: String(target.prefix(500))), CURRENT_DATE)
            """
        ).run()
    }

    static func recent(limit: Int = 200, on database: any Database) async throws -> [Event] {
        guard let sql = database as? SQLDatabase else { return [] }
        return try await sql.raw(
            """
            SELECT actor, action, target, day FROM admin_events
            ORDER BY day DESC, id DESC
            LIMIT \(bind: limit)
            """
        ).all(decoding: Event.self)
    }
}
