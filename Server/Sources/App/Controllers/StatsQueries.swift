import Fluent
import SQLKit
import Vapor

/// Aggregations for the dashboard, as raw SQL — Fluent's query builder is a
/// poor fit for GROUP BY.
enum StatsQueries {
    struct DayCount: Codable {
        let day: Date
        let count: Int
    }

    struct LabelCount: Codable {
        let label: String
        let count: Int
    }

    struct GroupSummary: Codable {
        let signature: String
        let kind: String
        let count: Int
        let firstSeen: Date
        let lastSeen: Date
        let versions: Int
        let sampleID: UUID

        enum CodingKeys: String, CodingKey {
            case signature, kind, count
            case firstSeen = "first_seen"
            case lastSeen = "last_seen"
            case versions
            case sampleID = "sample_id"
        }
    }

    static func crashesPerDay(on db: Database, days: Int = 30) async throws -> [DayCount] {
        guard let sql = db as? SQLDatabase else { return [] }
        return try await sql.raw(
            """
            SELECT received_on AS day, count(*)::int AS count
            FROM crash_reports
            WHERE received_on > CURRENT_DATE - \(literal: days)
            GROUP BY received_on
            ORDER BY received_on
            """
        ).all(decoding: DayCount.self)
    }

    static func countsByKind(on db: Database) async throws -> [LabelCount] {
        guard let sql = db as? SQLDatabase else { return [] }
        return try await sql.raw(
            """
            SELECT kind AS label, count(*)::int AS count
            FROM crash_reports GROUP BY kind ORDER BY count DESC
            """
        ).all(decoding: LabelCount.self)
    }

    /// Breakdown by a fixed column, optionally within one crash group.
    /// `column` is always a compile-time constant here, never user input.
    static func countsByColumn(
        on db: Database, column: String, signature: String? = nil, limit: Int = 12
    ) async throws -> [LabelCount] {
        guard let sql = db as? SQLDatabase else { return [] }
        let columnRef = SQLColumn(column)
        let query: SQLQueryString
        if let signature {
            query = """
                SELECT \(columnRef)::text AS label, count(*)::int AS count
                FROM crash_reports
                WHERE \(columnRef) IS NOT NULL AND signature = \(bind: signature)
                GROUP BY \(columnRef) ORDER BY count DESC LIMIT \(literal: limit)
                """
        } else {
            query = """
                SELECT \(columnRef)::text AS label, count(*)::int AS count
                FROM crash_reports
                WHERE \(columnRef) IS NOT NULL
                GROUP BY \(columnRef) ORDER BY count DESC LIMIT \(literal: limit)
                """
        }
        return try await sql.raw(query).all(decoding: LabelCount.self)
    }

    static func groups(on db: Database, limit: Int = 100) async throws -> [GroupSummary] {
        guard let sql = db as? SQLDatabase else { return [] }
        return try await sql.raw(
            """
            SELECT signature,
                   min(kind) AS kind,
                   count(*)::int AS count,
                   min(received_on) AS first_seen,
                   max(received_on) AS last_seen,
                   count(DISTINCT app_version)::int AS versions,
                   (array_agg(id ORDER BY received_on DESC))[1] AS sample_id
            FROM crash_reports
            WHERE signature IS NOT NULL
            GROUP BY signature
            ORDER BY count DESC
            LIMIT \(literal: limit)
            """
        ).all(decoding: GroupSummary.self)
    }
}
