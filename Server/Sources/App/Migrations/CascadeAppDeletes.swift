import Fluent
import SQLKit

/// crash_reports, group_states and symbol_maps referenced apps with the
/// default NO ACTION, so deleting an app failed and there was no supported
/// way to erase one app's data. Every app-owned table now cascades (the
/// rest already did), which `delete-app` relies on.
struct CascadeAppDeletes: AsyncMigration {
    static let tables = ["crash_reports", "group_states", "symbol_maps"]

    func prepare(on database: Database) async throws {
        try await database.transaction { database in
            guard let sql = database as? SQLDatabase else { return }
            for table in Self.tables {
                try await Self.replaceForeignKey(on: table, cascade: true, sql: sql)
            }
        }
    }

    func revert(on database: Database) async throws {
        try await database.transaction { database in
            guard let sql = database as? SQLDatabase else { return }
            for table in Self.tables {
                try await Self.replaceForeignKey(on: table, cascade: false, sql: sql)
            }
        }
    }

    /// Drops the table's app_id → apps(id) foreign key, found by definition
    /// rather than assumed name, and re-adds it with the given delete rule.
    static func replaceForeignKey(on table: String, cascade: Bool, sql: SQLDatabase) async throws {
        struct Row: Decodable { let conname: String }
        let existing = try await sql.raw(
            """
            SELECT conname FROM pg_constraint
            WHERE conrelid = \(bind: table)::regclass AND contype = 'f'
              AND confrelid = 'apps'::regclass
            """
        ).all(decoding: Row.self)
        for row in existing {
            try await sql.raw("ALTER TABLE \(ident: table) DROP CONSTRAINT \(ident: row.conname)").run()
        }
        let rule: SQLQueryString = cascade ? "ON DELETE CASCADE" : ""
        try await sql.raw(
            """
            ALTER TABLE \(ident: table) ADD CONSTRAINT \(ident: "\(table)_app_id_fkey")
            FOREIGN KEY (app_id) REFERENCES apps(id) \(rule)
            """
        ).run()
    }
}
