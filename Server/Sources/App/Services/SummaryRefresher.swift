import Fluent
import Foundation
import Leaf
import SQLKit
import Vapor

/// Decides when the daily summaries are rebuilt.
///
/// Two callers: the `jobs` role's loop, and a dashboard page about to be
/// rendered. A small database rebuilds today in tens of milliseconds, so its
/// pages refresh it themselves and are as live as they were when they read
/// raw reports. A large one takes seconds, so pages leave it to the loop,
/// which spaces itself out to stay near 2% of one core.
enum SummaryRefresher {
    enum Policy: Sendable {
        case adaptive
        /// Tests insert rows on any day and read them straight back.
        case rebuildOnEveryPage
    }

    /// When, and how expensively, today was last rebuilt. `refreshed_at` is
    /// the one clock time the database keeps outside sessions: it is when a
    /// server job ran, and says nothing about any phone.
    struct State: Codable {
        let refreshedAt: Date
        let tookMS: Int
        let day: Date
        let dayRows: Int

        enum CodingKeys: String, CodingKey {
            case refreshedAt = "refreshed_at"
            case tookMS = "took_ms"
            case day
            case dayRows = "day_rows"
        }
    }

    /// Session-scoped advisory lock ("debrissm"): one rebuild at a time,
    /// however many processes there are.
    static let lockKey: Int64 = 0x6465_6272_6973_736D

    /// A day closes this long after it ends, so an upload that was being
    /// stored at midnight is counted.
    static let closingDelay: TimeInterval = 10 * 60
    static let shortestInterval: TimeInterval = 60
    static let longestInterval: TimeInterval = 60 * 60
    /// A page waits for a rebuild only when the last one was this quick.
    static let longestPageWaitMS = 500

    /// How often the loop rebuilds today: 50 times as long as it takes.
    static func interval(tookMS: Int) -> TimeInterval {
        min(max(Double(tookMS) / 1000 * 50, shortestInterval), longestInterval)
    }

    static func isDueForLoop(_ state: State?, now: Date = Date()) -> Bool {
        guard let state, UTCDay.start(of: state.day) == UTCDay.today(now: now) else { return true }
        let age = now.timeIntervalSince(state.refreshedAt)
        return age < 0 || age >= interval(tookMS: state.tookMS)
    }

    static func isDueForPage(_ state: State?, now: Date = Date()) -> Bool {
        guard let state else { return true }
        guard state.tookMS <= longestPageWaitMS else { return false }
        let age = now.timeIntervalSince(state.refreshedAt)
        return age < 0 || age >= Double(state.tookMS) / 1000 * 20
    }

    static func state(on database: any Database) async throws -> State? {
        guard let sql = database as? SQLDatabase else { return nil }
        return try await sql.raw(
            "SELECT refreshed_at, took_ms, day, day_rows FROM summary_state WHERE key = 'summaries'"
        ).first(decoding: State.self)
    }

    /// Past days that have reports and no closed summary, newest first, so
    /// the last 30 days fill in first after an upgrade. Yesterday counts
    /// once `closingDelay` has passed.
    static func pendingDays(now: Date = Date(), on database: any Database) async throws -> [Date] {
        guard let sql = database as? SQLDatabase else { return [] }
        struct Row: Decodable { let day: Date }
        let end = UTCDay.start(of: now.addingTimeInterval(-closingDelay))
        return try await sql.raw(
            """
            SELECT days.day::date AS day
            FROM generate_series(
                (SELECT LEAST((SELECT min(received_on) FROM crash_reports),
                              (SELECT min(received_on) FROM metrics_reports)))::timestamp,
                (\(bind: end))::date::timestamp - interval '1 day', interval '1 day'
            ) AS days(day)
            WHERE NOT EXISTS (
                SELECT 1 FROM summary_days s WHERE s.day = days.day::date AND s.closed
            )
            ORDER BY days.day DESC
            """
        ).all(decoding: Row.self).map(\.day)
    }

    /// Rows stored today, from the ingest quota's counters: a cheap way to
    /// see that nothing arrived since the last rebuild. The old table counts
    /// too, while a process from before the shards is still taking uploads.
    private static func rowsStoredToday(on sql: any SQLDatabase) async throws -> Int {
        struct Row: Decodable { let rows: Int }
        return try await sql.raw(
            """
            SELECT COALESCE(sum(rows), 0)::bigint AS rows FROM (
                SELECT rows FROM ingest_quota_shards WHERE day = CURRENT_DATE
                UNION ALL SELECT rows FROM ingest_quotas WHERE day = CURRENT_DATE
            ) counters
            """
        ).first(decoding: Row.self)?.rows ?? 0
    }

    /// Closes every pending day, then rebuilds today if anything arrived.
    /// Returns false when another process is already at it.
    @discardableResult
    static func refresh(
        now: Date = Date(), on database: any Database, logger: Logger
    ) async throws -> Bool {
        struct Acquired: Decodable { let acquired: Bool }
        return try await database.withConnection { connection in
            guard let sql = connection as? SQLDatabase else { return false }
            let acquired = try await sql.raw(
                "SELECT pg_try_advisory_lock(\(bind: lockKey)) AS acquired"
            ).first(decoding: Acquired.self)?.acquired == true
            guard acquired else { return false }
            let result: Result<Void, any Error>
            do {
                result = .success(try await refreshLocked(now: now, on: connection, sql: sql, logger: logger))
            } catch {
                result = .failure(error)
            }
            _ = try? await sql.raw("SELECT pg_advisory_unlock(\(bind: lockKey))").run()
            try result.get()
            return true
        }
    }

    private static func refreshLocked(
        now: Date, on connection: any Database, sql: any SQLDatabase, logger: Logger
    ) async throws {
        let pending = try await pendingDays(now: now, on: connection)
        for (index, day) in pending.enumerated() {
            try await Summaries.rebuild(.day(day), closing: true, on: connection)
            // A long catch-up (the first run after an upgrade) shows its
            // groups as soon as the 30-day window is in.
            if index == Summaries.windowDays {
                try await Summaries.refreshTotals(on: connection)
            }
        }
        if pending.count > 1 {
            logger.notice("Summaries: added up \(pending.count) past days")
        }

        let today = UTCDay.today(now: now)
        let previous = try await state(on: connection)
        let stored = try await rowsStoredToday(on: sql)
        var tookMS = previous?.tookMS ?? 0
        let changed = previous.map { UTCDay.start(of: $0.day) != today || $0.dayRows != stored } ?? true
        if changed || pending.isEmpty == false {
            let clock = ContinuousClock()
            let took = try await clock.measure {
                try await Summaries.rebuild(.day(today), on: connection)
                try await Summaries.refreshTotals(on: connection)
            }
            tookMS = Int(took / .milliseconds(1))
        }
        try await sql.raw(
            """
            INSERT INTO summary_state (key, refreshed_at, took_ms, day, day_rows)
            VALUES ('summaries', \(bind: now), \(bind: tookMS), (\(bind: today))::date, \(bind: stored))
            ON CONFLICT (key) DO UPDATE SET
                refreshed_at = EXCLUDED.refreshed_at, took_ms = EXCLUDED.took_ms,
                day = EXCLUDED.day, day_rows = EXCLUDED.day_rows
            """
        ).run()
    }
}

/// Runs before every dashboard page. A failure here is logged and the page
/// renders from the summaries there are.
struct SummaryMiddleware: AsyncMiddleware {
    let policy: SummaryRefresher.Policy

    func respond(to request: Request, chainingTo next: any AsyncResponder) async throws -> Response {
        guard request.method == .GET else { return try await next.respond(to: request) }
        do {
            switch policy {
            case .rebuildOnEveryPage:
                try await Summaries.rebuildEverything(on: request.db)
            case .adaptive:
                var state = try await SummaryRefresher.state(on: request.db)
                var pending = try await SummaryRefresher.pendingDays(on: request.db).count
                // More than a day behind is the loop's to catch up on.
                if pending <= 1, SummaryRefresher.isDueForPage(state),
                   try await SummaryRefresher.refresh(on: request.db, logger: request.application.logger) {
                    state = try await SummaryRefresher.state(on: request.db)
                    pending = 0
                }
                request.storage[FreshnessTag.Key.self] = FreshnessTag.text(
                    refreshedAt: state?.refreshedAt, pendingDays: pending)
            }
        } catch {
            request.application.logger.error(
                "Summaries could not be refreshed: \(PrivacyErrorMiddleware.loggable(error))")
        }
        return try await next.respond(to: request)
    }
}

/// `#freshness()`: the line under a page whose figures aren't current, or ""
/// when they are.
struct FreshnessTag: LeafTag {
    struct Key: StorageKey { typealias Value = String }

    static let staleAfter: TimeInterval = 5 * 60

    static func text(refreshedAt: Date?, pendingDays: Int, now: Date = Date()) -> String {
        if pendingDays > 1 {
            return "Debris is still adding up \(pendingDays) earlier days, newest first. "
                + "Figures that cover them are too low until it finishes."
        }
        guard let refreshedAt else { return "" }
        let age = now.timeIntervalSince(refreshedAt)
        guard age >= staleAfter else { return "" }
        let minutes = Int(age / 60)
        let ago = minutes < 120 ? "\(minutes) minutes" : "\(minutes / 60) hours"
        return "Figures are from \(ago) ago."
    }

    func render(_ ctx: LeafContext) throws -> LeafData {
        .string(ctx.request?.storage[Key.self] ?? "")
    }
}

/// The `jobs` role's loop. It looks every `tick` and rebuilds when due.
final class SummaryScheduler: LifecycleHandler, @unchecked Sendable {
    static let tick: Duration = .seconds(15)
    private var task: Task<Void, Never>?

    func didBootAsync(_ application: Application) async throws {
        let database = application.db
        let logger = application.logger
        task = Task.detached {
            while Task.isCancelled == false {
                do {
                    if SummaryRefresher.isDueForLoop(try await SummaryRefresher.state(on: database)) {
                        try await SummaryRefresher.refresh(on: database, logger: logger)
                    }
                } catch {
                    logger.error(
                        "Summaries could not be refreshed: \(PrivacyErrorMiddleware.loggable(error))")
                }
                do { try await Task.sleep(for: Self.tick) } catch { break }
            }
        }
    }

    func shutdownAsync(_ application: Application) async {
        task?.cancel()
        task = nil
    }
}
