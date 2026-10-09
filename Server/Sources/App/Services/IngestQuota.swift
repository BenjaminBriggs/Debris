import Fluent
import Foundation
import SQLKit
import Vapor

/// The per-app daily ingest budget (see the `CreateIngestQuota` and
/// `AddIngestQuotaBytes` migrations), in rows *and* stored bytes: a row cap
/// alone let the public key store a full day of rows at the 5 MB body limit
/// each.
///
/// Two steps per batch. `precheck` runs before the insert, against the
/// day's committed usage plus the batch's genuinely new rows, so a throttled
/// client is refused without paying for an insert that would roll back.
/// `charge` settles the rows actually inserted as the transaction's last
/// statement: the atomic upsert-and-return makes concurrent requests settle
/// on one total and holds the quota row lock only for the commit. Throwing
/// 429 rolls the whole batch back — a batch either fits the budget or is
/// retried after the window resets. The SDK treats 429 as transient (files
/// kept, Retry-After honored), so a throttled fleet loses nothing; reports
/// arrive after midnight UTC. Duplicates are never charged.
enum IngestQuota {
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
            SELECT rows, bytes FROM ingest_quotas
            WHERE app_id = \(bind: appID) AND day = CURRENT_DATE
            """
        ).first(decoding: Usage.self) ?? Usage(rows: 0, bytes: 0)
        try check(Usage(rows: used.rows + rows, bytes: used.bytes + bytes))
    }

    /// Charges the rows actually inserted against today's budget. Call as the
    /// last statement of the insert transaction; throws 429 (rolling it back)
    /// when the day's total would exceed either limit.
    static func charge(rows: Int, bytes: Int, appID: UUID, on sql: SQLDatabase) async throws {
        guard rows > 0 else { return }
        let total = try await sql.raw(
            """
            INSERT INTO ingest_quotas (id, app_id, day, rows, bytes)
            VALUES (\(bind: UUID()), \(bind: appID), CURRENT_DATE, \(bind: rows), \(bind: bytes))
            ON CONFLICT (app_id, day)
            DO UPDATE SET rows = ingest_quotas.rows + EXCLUDED.rows,
                          bytes = ingest_quotas.bytes + EXCLUDED.bytes
            RETURNING rows, bytes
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
