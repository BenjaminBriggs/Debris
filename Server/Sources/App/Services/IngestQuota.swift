import Fluent
import Foundation
import SQLKit
import Vapor

/// The per-app daily ingest budget (see the `CreateIngestQuota` migration).
///
/// Charged inside the ingest transaction after the accepted-row count is
/// known: the atomic upsert-and-return makes concurrent requests settle on
/// one total, and throwing 429 rolls the whole batch back — a batch either
/// fits the budget or is retried after the window resets. The SDK treats
/// 429 as transient (files kept, Retry-After honored), so a throttled fleet
/// loses nothing; reports arrive after midnight.
enum IngestQuota {
    /// Generous default: a 100k-device fleet reporting a couple of rows per
    /// day fits. Operators of bigger fleets raise INGEST_DAILY_ROW_LIMIT.
    static let defaultDailyRowLimit = 250_000

    static func dailyRowLimit() -> Int {
        guard
            let raw = Environment.get("INGEST_DAILY_ROW_LIMIT"),
            let value = Int(raw), value > 0
        else { return defaultDailyRowLimit }
        return value
    }

    /// Charges `rows` against the app's budget for today. Call inside the
    /// insert transaction; throws 429 (rolling it back) when the day's total
    /// would exceed the limit.
    static func charge(rows: Int, appID: UUID, on sql: SQLDatabase) async throws {
        guard rows > 0 else { return }
        struct TotalRow: Codable {
            let rows: Int
        }
        let total = try await sql.raw(
            """
            INSERT INTO ingest_quotas (id, app_id, day, rows)
            VALUES (\(bind: UUID()), \(bind: appID), CURRENT_DATE, \(bind: rows))
            ON CONFLICT (app_id, day)
            DO UPDATE SET rows = ingest_quotas.rows + EXCLUDED.rows
            RETURNING rows
            """
        ).first(decoding: TotalRow.self)?.rows ?? rows
        if total > dailyRowLimit() {
            throw Abort(
                .tooManyRequests,
                headers: ["Retry-After": "\(secondsUntilNextDay())"],
                reason: "Daily ingest quota exceeded for this app"
            )
        }
    }

    /// Seconds until the local next-day boundary — when CURRENT_DATE rolls
    /// over and the budget resets. Coarse is fine; the SDK backs off anyway.
    static func secondsUntilNextDay(now: Date = Date()) -> Int {
        let calendar = Calendar(identifier: .gregorian)
        let start = calendar.startOfDay(for: now)
        let next = calendar.date(byAdding: .day, value: 1, to: start)
            ?? now.addingTimeInterval(86_400)
        return max(Int(next.timeIntervalSince(now).rounded(.up)), 1)
    }
}
