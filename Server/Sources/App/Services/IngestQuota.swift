import Fluent
import Foundation
import SQLKit
import Vapor

/// The per-app daily ingest budget (see the `CreateIngestQuotaShards`
/// migration), in rows *and* stored bytes: a row cap alone let the public key
/// store a full day of rows at the 5 MB body limit each.
///
/// Two steps per batch. `precheck` runs before the insert, against the
/// day's committed usage plus the batch's genuinely new rows, so a throttled
/// client is refused without paying for an insert that would roll back.
/// `charge` settles the rows actually inserted as the transaction's last
/// statement, on one of `shards` counters picked at random, so uploads for
/// one app don't queue for one row while each commit is confirmed. The total
/// is read from the committed shards, so uploads in flight at that moment
/// can overshoot a limit by what they carry. Throwing
/// 429 rolls the whole batch back — a batch either fits the budget or is
/// retried after the window resets. The SDK treats 429 as transient (files
/// kept, Retry-After honored), so a throttled fleet loses nothing; reports
/// arrive after midnight UTC. Duplicates are never charged.
enum IngestQuota {
    /// Counters per app and day. With a standby confirming each commit, 16 took
    /// one app from about 165 uploads a second to about 1,900.
    static let shards = 16

    /// Generous default: a 100k-device fleet reporting a couple of rows per
    /// day fits. Operators of bigger fleets raise INGEST_DAILY_ROW_LIMIT.
    static let defaultDailyRowLimit = 250_000
    /// 1 GiB of stored diagnostics per app per day: thousands of full crash
    /// trees, while capping what a leaked key can store per retention window.
    /// Raise with INGEST_DAILY_BYTE_LIMIT.
    static let defaultDailyByteLimit = 1 << 30

    static func dailyRowLimit() -> Int {
        limit("INGEST_DAILY_ROW_LIMIT", default: defaultDailyRowLimit)
    }

    static func dailyByteLimit() -> Int {
        limit("INGEST_DAILY_BYTE_LIMIT", default: defaultDailyByteLimit)
    }

    private static func limit(_ name: String, default fallback: Int) -> Int {
        guard let raw = Environment.get(name), let value = Int(raw), value > 0 else {
            return fallback
        }
        return value
    }

    struct Usage: Codable {
        let rows: Int
        let bytes: Int
    }

    /// Refuses a batch whose new rows/bytes cannot fit today's remaining
    /// budget. Call before inserting; nothing is written.
    static func precheck(rows: Int, bytes: Int, appID: UUID, on sql: SQLDatabase) async throws {
        guard rows > 0 else { return }
        let used = try await sql.raw(
            """
            SELECT COALESCE(sum(rows), 0)::bigint AS rows, COALESCE(sum(bytes), 0)::bigint AS bytes
            FROM ingest_quota_shards
            WHERE app_id = \(bind: appID) AND day = CURRENT_DATE
            """
        ).first(decoding: Usage.self) ?? Usage(rows: 0, bytes: 0)
        try check(Usage(rows: used.rows + rows, bytes: used.bytes + bytes))
    }

    /// Charges the rows actually inserted against today's budget. Call as the
    /// last statement of the insert transaction; throws 429 (rolling it back)
    /// when the day's total would exceed either limit.
    static func charge(
        rows: Int, bytes: Int, appID: UUID, shard: Int = .random(in: 0..<shards), on sql: SQLDatabase
    ) async throws {
        guard rows > 0 else { return }
        // The other shards are read as they stood before this statement, so
        // this one's new total is added from RETURNING rather than re-read.
        let total = try await sql.raw(
            """
            WITH mine AS (
                INSERT INTO ingest_quota_shards AS quota (app_id, day, shard, rows, bytes)
                VALUES (\(bind: appID), CURRENT_DATE, \(literal: shard), \(bind: rows), \(bind: bytes))
                ON CONFLICT (app_id, day, shard)
                DO UPDATE SET rows = quota.rows + EXCLUDED.rows,
                              bytes = quota.bytes + EXCLUDED.bytes
                RETURNING rows, bytes
            )
            SELECT (mine.rows + others.rows)::bigint AS rows, (mine.bytes + others.bytes)::bigint AS bytes
            FROM mine, (
                SELECT COALESCE(sum(rows), 0) AS rows, COALESCE(sum(bytes), 0) AS bytes
                FROM ingest_quota_shards
                WHERE app_id = \(bind: appID) AND day = CURRENT_DATE AND shard <> \(literal: shard)
            ) others
            """
        ).first(decoding: Usage.self) ?? Usage(rows: rows, bytes: bytes)
        try check(total)
    }

    private static func check(_ usage: Usage) throws {
        guard usage.rows <= dailyRowLimit(), usage.bytes <= dailyByteLimit() else {
            throw Abort(
                .tooManyRequests,
                headers: ["Retry-After": "\(secondsUntilNextDay())"],
                reason: "Daily ingest quota exceeded for this app"
            )
        }
    }

    /// Seconds until the next UTC day boundary — when CURRENT_DATE rolls
    /// over and the budget resets. Coarse is fine; the SDK backs off anyway.
    static func secondsUntilNextDay(now: Date = Date()) -> Int {
        let next = UTCDay.adding(days: 1, to: UTCDay.today(now: now))
        return max(Int(next.timeIntervalSince(now).rounded(.up)), 1)
    }
}
