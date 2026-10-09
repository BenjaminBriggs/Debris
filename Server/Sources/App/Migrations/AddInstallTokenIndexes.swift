import Fluent
import SQLKit

/// `token-audit` and its purge look rows up by install token; without an
/// index each lookup scanned both report tables. Partial: pre-token rows
/// carry NULL and are never looked up.
struct AddInstallTokenIndexes: AsyncMigration {
    func prepare(on database: Database) async throws {
        try await database.transaction { database in
            guard let sql = database as? SQLDatabase else { return }
            try await sql.raw(
                """
                CREATE INDEX idx_cr_install_token ON crash_reports (install_token)
                WHERE install_token IS NOT NULL
                """
            ).run()
            try await sql.raw(
                """
                CREATE INDEX idx_mr_install_token ON metrics_reports (install_token)
                WHERE install_token IS NOT NULL
                """
            ).run()
        }
    }

    func revert(on database: Database) async throws {
        try await database.transaction { database in
            guard let sql = database as? SQLDatabase else { return }
            try await sql.raw("DROP INDEX idx_mr_install_token").run()
            try await sql.raw("DROP INDEX idx_cr_install_token").run()
        }
    }
}
