import Fluent
import Foundation
import SQLKit

/// Replaces plaintext API keys with SHA-256 digests (roadmap #13). Existing
/// keys keep working: their digests are computed in Swift during the
/// migration (no pgcrypto dependency), then the plaintext column is dropped.
/// Reverting cannot recover plaintext, so it issues fresh keys — every
/// client's DebrisConfig.plist would need replacing.
struct HashAPIKeys: AsyncMigration {
    func prepare(on database: Database) async throws {
        try await database.transaction { database in
            guard let sql = database as? SQLDatabase else { return }
            struct Row: Codable {
                let id: UUID
                let api_key: String
            }
            try await sql.raw("ALTER TABLE apps ADD COLUMN api_key_digest text").run()
            for row in try await sql.raw("SELECT id, api_key FROM apps").all(decoding: Row.self) {
                try await sql.raw(
                    "UPDATE apps SET api_key_digest = \(bind: AppModel.digest(row.api_key)) WHERE id = \(bind: row.id)"
                ).run()
            }
            try await sql.raw("ALTER TABLE apps ALTER COLUMN api_key_digest SET NOT NULL").run()
            try await sql.raw("ALTER TABLE apps ADD CONSTRAINT uq_apps_api_key_digest UNIQUE (api_key_digest)").run()
            try await sql.raw("ALTER TABLE apps DROP COLUMN api_key").run()
        }
    }

    func revert(on database: Database) async throws {
        try await database.transaction { database in
            guard let sql = database as? SQLDatabase else { return }
            struct Row: Codable {
                let id: UUID
            }
            try await sql.raw("ALTER TABLE apps ADD COLUMN api_key text").run()
            for row in try await sql.raw("SELECT id FROM apps").all(decoding: Row.self) {
                try await sql.raw(
                    "UPDATE apps SET api_key = \(bind: AppModel.generateAPIKey()) WHERE id = \(bind: row.id)"
                ).run()
            }
            try await sql.raw("ALTER TABLE apps ALTER COLUMN api_key SET NOT NULL").run()
            try await sql.raw("ALTER TABLE apps ADD CONSTRAINT uq_apps_api_key UNIQUE (api_key)").run()
            try await sql.raw("ALTER TABLE apps DROP COLUMN api_key_digest").run()
        }
    }
}
