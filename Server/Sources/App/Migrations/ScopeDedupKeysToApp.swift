import Fluent
import SQLKit

/// Idempotent ingest dedups on the client-minted report ID, but the unique
/// keys didn't include the app: app B reusing an ID app A already sent got a
/// 202 "duplicate" and its row was silently dropped. Report IDs are only
/// unique within the app whose key sent them.
struct ScopeDedupKeysToApp: AsyncMigration {
    struct Key {
        let table: String
        let oldColumns: [String]
        let newName: String
        let restoredName: String
    }

    static let keys = [
        Key(
            table: "crash_reports", oldColumns: ["client_report_id", "diagnostic_index"],
            newName: "uq_crash_reports_app_report", restoredName: "uq_crash_reports_report"),
        Key(
            table: "metrics_reports", oldColumns: ["client_report_id"],
            newName: "uq_metrics_reports_app_report", restoredName: "uq_metrics_reports_report"),
    ]

    func prepare(on database: Database) async throws {
        try await database.transaction { database in
            guard let sql = database as? SQLDatabase else { return }
            for key in Self.keys {
                // Fluent named the original constraints (truncated to 63
                // chars by Postgres), so find them by definition.
                try await Self.dropUnique(on: key.table, columns: key.oldColumns, sql: sql)
                let columns = (["app_id"] + key.oldColumns).map { SQLIdentifier($0) }
                try await sql.raw(
                    """
                    ALTER TABLE \(ident: key.table) ADD CONSTRAINT \(ident: key.newName)
                    UNIQUE (\(SQLList(columns)))
                    """
                ).run()
            }
        }
    }

    func revert(on database: Database) async throws {
        try await database.transaction { database in
            guard let sql = database as? SQLDatabase else { return }
            for key in Self.keys {
                try await sql.raw(
                    "ALTER TABLE \(ident: key.table) DROP CONSTRAINT \(ident: key.newName)"
                ).run()
                // The narrower key can't hold report IDs two apps share;
                // reverting keeps one row per old key.
                let sameKey = SQLList(
                    key.oldColumns.map { column in
                        SQLBinaryExpression(
                            SQLColumn(column, table: "a"), .equal, SQLColumn(column, table: "b"))
                    },
                    separator: SQLRaw(" AND ")
                )
                try await sql.raw(
                    """
                    DELETE FROM \(ident: key.table) a USING \(ident: key.table) b
                    WHERE \(sameKey) AND a.id > b.id
                    """
                ).run()
                try await sql.raw(
                    """
                    ALTER TABLE \(ident: key.table) ADD CONSTRAINT \(ident: key.restoredName)
                    UNIQUE (\(SQLList(key.oldColumns.map { SQLIdentifier($0) })))
                    """
                ).run()
            }
        }
    }

    static func dropUnique(on table: String, columns: [String], sql: SQLDatabase) async throws {
        struct Row: Decodable { let conname: String }
        let definition = "UNIQUE (\(columns.joined(separator: ", ")))"
        let rows = try await sql.raw(
            """
            SELECT conname FROM pg_constraint
            WHERE conrelid = \(bind: table)::regclass AND contype = 'u'
              AND pg_get_constraintdef(oid) = \(bind: definition)
            """
        ).all(decoding: Row.self)
        for row in rows {
            try await sql.raw("ALTER TABLE \(ident: table) DROP CONSTRAINT \(ident: row.conname)").run()
        }
    }
}
