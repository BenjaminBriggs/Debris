import Fluent
import SQLKit
import Vapor

/// Crash-report retention. The purge itself is one DELETE statement, shared by
/// the manual `purge` command and the boot/24h scheduler below.
enum Retention {
    static let defaultMonths = 6
    static let daysPerMonth = 30
    static let monthsRange = 1...24
    static let interval: Duration = .seconds(24 * 60 * 60)
    /// Expired sessions go hourly, not daily: every anonymous visit to the
    /// sign-in page leaves a pre-login row, so a day's worth can pile up.
    static let sessionPurgeInterval: Duration = .seconds(60 * 60)

    enum ScheduledWork: Equatable {
        case fullPass
        case sessionsOnly
    }

    /// The scheduler ticks every `sessionPurgeInterval`; tick 0 (boot) and
    /// every `interval` after it run the full pass, which includes sessions.
    static func work(forTick tick: Int) -> ScheduledWork {
        let ticksPerFullPass = Int(interval.components.seconds / sessionPurgeInterval.components.seconds)
        return tick % ticksPerFullPass == 0 ? .fullPass : .sessionsOnly
    }

    /// Parses `RETENTION_MONTHS` (1 month = 30 days). Unset or unparseable
    /// falls back to the default (6 months); numeric values outside 1...24
    /// clamp to the nearest bound. There is no disable value — retention
    /// always runs. Callers that have a raw value should use the logging
    /// overload so a fallback or clamp is warned about.
    static func months(fromEnvironment raw: String?) -> Int {
        guard let raw else { return defaultMonths }
        guard let months = Int(raw.trimmingCharacters(in: .whitespaces)) else {
            return defaultMonths
        }
        return Swift.min(Swift.max(months, monthsRange.lowerBound), monthsRange.upperBound)
    }

    /// Same parse, but warns when a set `RETENTION_MONTHS` was clamped or
    /// fell back to the default.
    static func months(fromEnvironment raw: String?, logger: Logger) -> Int {
        let months = months(fromEnvironment: raw)
        if let raw, Int(raw.trimmingCharacters(in: .whitespaces)) != months {
            logger.warning(
                "RETENTION_MONTHS=\(raw) is unparseable or outside \(monthsRange.lowerBound)...\(monthsRange.upperBound); using \(months) months"
            )
        }
        return months
    }

    /// Rows deleted per purge statement. Batching keeps each DELETE a short
    /// transaction, so the first boot after downtime doesn't hold a long
    /// lock over a giant backlog while ingest is trying to write.
    static let purgeBatchRows = 10_000

    /// Deletes reports received more than `days` days ago and returns how
    /// many rows were removed, in `purgeBatchRows`-sized batches.
    @discardableResult
    static func purgeReports(
        olderThanDays days: Int, batchRows: Int = purgeBatchRows, on database: any Database
    ) async throws -> Int {
        try await purge(
            table: "crash_reports", olderThanDays: days, batchRows: batchRows, on: database)
    }

    /// Same cutoff for daily metric reports — the retention promise covers
    /// both tables.
    @discardableResult
    static func purgeMetricsReports(
        olderThanDays days: Int, batchRows: Int = purgeBatchRows, on database: any Database
    ) async throws -> Int {
        try await purge(
            table: "metrics_reports", olderThanDays: days, batchRows: batchRows, on: database)
    }

    /// How long raw metric reports stay (`METRICS_RAW_DAYS`) once the day
    /// they arrived on has been added up. Pages read the daily totals, so
    /// after two weeks the rows behind them would only take up space: they
    /// are nine tenths of what a big app stores.
    static let defaultRawMetricsDays = 14
    static let minimumRawMetricsDays = 2

    static func rawMetricsDays(
        _ raw: String? = Environment.get("METRICS_RAW_DAYS"), retentionDays: Int
    ) -> Int {
        let days = raw.flatMap { Int($0.trimmingCharacters(in: .whitespaces)) } ?? defaultRawMetricsDays
        return min(max(days, minimumRawMetricsDays), retentionDays)
    }

    /// Deletes raw metric reports past `METRICS_RAW_DAYS`, whole days at a
    /// time and only days whose totals are final. The day is marked first:
    /// from then on a rebuild leaves its totals alone, so stopping halfway
    /// through a delete can't lower them.
    @discardableResult
    static func purgeRawMetrics(
        olderThanDays days: Int, batchRows: Int = purgeBatchRows, on database: any Database
    ) async throws -> Int {
        guard let sql = database as? SQLDatabase else {
            throw Abort(.internalServerError, reason: "Retention requires a SQL database")
        }
        struct Day: Decodable { let day: Date }
        let closed = try await sql.raw(
            """
            SELECT day FROM summary_days s
            WHERE closed AND day < \(bind: cutoff(olderThanDays: days))
              AND (raw_metrics OR EXISTS (SELECT 1 FROM metrics_reports m WHERE m.received_on = s.day))
            ORDER BY day
            """
        ).all(decoding: Day.self).map(\.day)
        var total = 0
        for day in closed {
            // Under the summaries' lock: a rebuild of this day that had
            // deleted its totals would find the mark and not put them back.
            try await database.transaction { database in
                guard let sql = database as? SQLDatabase else { return }
                try await Summaries.lockForWriting(sql)
                try await sql.raw(
                    "UPDATE summary_days SET raw_metrics = FALSE WHERE day = (\(bind: day))::date"
                ).run()
            }
            total += try await deleteInBatches(
                table: "metrics_reports", where: "received_on = (\(bind: day))::date",
                batchRows: batchRows, on: database)
        }
        return total
    }

    /// `table` is a compile-time constant from the two callers above, never
    /// user input. Each loop iteration is its own statement (autocommit), so
    /// a huge backlog never holds one long transaction.
    private static func purge(
        table: String, olderThanDays days: Int, batchRows: Int, on database: any Database
    ) async throws -> Int {
        try await deleteInBatches(
            table: table, where: "received_on < \(bind: cutoff(olderThanDays: days))",
            batchRows: batchRows, on: database)
    }

    private static func deleteInBatches(
        table: String, where condition: SQLQueryString, batchRows: Int, on database: any Database
    ) async throws -> Int {
        guard let sql = database as? SQLDatabase else {
            throw Abort(.internalServerError, reason: "Retention requires a SQL database")
        }
        struct CountRow: Decodable { let count: Int }
        var total = 0
        while true {
            let row = try await sql.raw(
                """
                WITH doomed AS (
                    SELECT id FROM \(ident: table)
                    WHERE \(condition)
                    LIMIT \(bind: batchRows)
                ), deleted AS (
                    DELETE FROM \(ident: table)
                    WHERE id IN (SELECT id FROM doomed) RETURNING 1
                )
                SELECT COUNT(*)::INT AS count FROM deleted
                """
            ).first(decoding: CountRow.self)
            let deleted = row?.count ?? 0
            total += deleted
            if deleted < batchRows {
                return total
            }
        }
    }

    /// Session-scoped advisory lock key for a scheduled pass ("debrisrt").
    static let passLockKey: Int64 = 0x6465_6272_6973_7274

    /// One scheduled pass, run by at most one replica at a time: every
    /// instance schedules its own 24h loop, so without the lock N replicas
    /// ran N overlapping purges of the same rows. A replica that finds the
    /// lock held skips its turn — the holder is doing the same work.
    static func runScheduledPass(
        days: Int, months: Int, on database: any Database, logger: Logger
    ) async {
        struct Acquired: Decodable { let acquired: Bool }
        do {
            try await database.withConnection { connection in
                guard let sql = connection as? SQLDatabase else { return }
                let acquired = try await sql.raw(
                    "SELECT pg_try_advisory_lock(\(bind: passLockKey)) AS acquired"
                ).first(decoding: Acquired.self)?.acquired == true
                guard acquired else {
                    logger.info("Retention pass skipped: another instance holds the retention lock")
                    return
                }
                await runPurges(days: days, months: months, on: connection, logger: logger)
                _ = try? await sql.raw("SELECT pg_advisory_unlock(\(bind: passLockKey))").run()
            }
        } catch {
            logger.error("Retention pass could not start: \(String(reflecting: error))")
        }
    }

    /// All purges, each failure logged AND folded into the persisted outcome
    /// (see `RetentionState`) so a silently failing nightly purge is visible
    /// on the Ops page, not just in logs.
    private static func runPurges(
        days: Int, months: Int, on database: any Database, logger: Logger
    ) async {
        var reports = 0, metrics = 0, sessions = 0
        var failures: [String] = []
        // Before anything is deleted, so every day that is about to lose its
        // raw rows has its totals.
        do {
            try await SummaryRefresher.refresh(on: database, logger: logger)
        } catch {
            failures.append("summaries: \(PrivacyErrorMiddleware.loggable(error))")
            logger.error("Daily summaries failed: \(PrivacyErrorMiddleware.loggable(error))")
        }
        do {
            reports = try await purgeReports(olderThanDays: days, on: database)
            logger.info(
                "Retention purge removed \(reports) reports older than \(months) months (\(days) days)"
            )
        } catch {
            failures.append("reports: \(String(reflecting: error))")
            logger.error("Retention purge failed: \(String(reflecting: error))")
        }
        do {
            metrics = try await purgeMetricsReports(olderThanDays: days, on: database)
            let rawDays = rawMetricsDays(retentionDays: days)
            let raw = try await purgeRawMetrics(olderThanDays: rawDays, on: database)
            metrics += raw
            logger.info(
                "Retention purge removed \(metrics) metric reports, \(raw) of them past \(rawDays) days with their day already added up"
            )
        } catch {
            failures.append("metrics: \(String(reflecting: error))")
            logger.error("Metrics retention purge failed: \(String(reflecting: error))")
        }
        do {
            let summaries = try await Summaries.purge(
                before: cutoff(olderThanDays: days), on: database)
            logger.info("Summary purge removed \(summaries) rows")
        } catch {
            failures.append("summaries: \(PrivacyErrorMiddleware.loggable(error))")
            logger.error("Summary purge failed: \(PrivacyErrorMiddleware.loggable(error))")
        }
        do {
            sessions = try await purgeExpiredSessions(on: database)
            logger.info("Session purge removed \(sessions) expired dashboard sessions")
        } catch {
            failures.append("sessions: \(String(reflecting: error))")
            logger.error("Session purge failed: \(String(reflecting: error))")
        }
        do {
            let orphans = try await purgeOrphanGroupStates(on: database)
            logger.info("Group-state purge removed \(orphans) orphaned triage rows")
        } catch {
            failures.append("group-states: \(String(reflecting: error))")
            logger.error("Group-state purge failed: \(String(reflecting: error))")
        }
        do {
            let quotas = try await purgeStaleQuotas(olderThanDays: days, on: database)
            logger.info("Quota purge removed \(quotas) stale ingest-quota rows")
        } catch {
            failures.append("quotas: \(String(reflecting: error))")
            logger.error("Quota purge failed: \(String(reflecting: error))")
        }
        do {
            let events = try await purgeAdminEvents(olderThanDays: days, on: database)
            logger.info("Audit purge removed \(events) admin events")
        } catch {
            failures.append("admin-events: \(String(reflecting: error))")
            logger.error("Admin-event purge failed: \(String(reflecting: error))")
        }
        do {
            let rejections = try await purgeSchemaRejections(olderThanDays: days, on: database)
            logger.info("Schema-rejection purge removed \(rejections) stale counters")
        } catch {
            failures.append("schema-rejections: \(String(reflecting: error))")
            logger.error("Schema-rejection purge failed: \(String(reflecting: error))")
        }
        do {
            let maps = try await purgeSymbolMaps(olderThanDays: days, on: database)
            logger.info("Symbol-map purge removed \(maps) maps for retired versions")
        } catch {
            failures.append("symbol-maps: \(String(reflecting: error))")
            logger.error("Symbol-map purge failed: \(String(reflecting: error))")
        }
        do {
            try await RetentionState.record(
                RetentionState.Snapshot(
                    lastRunOn: Date(),
                    ok: failures.isEmpty,
                    reportsPurged: reports,
                    metricsPurged: metrics,
                    sessionsPurged: sessions,
                    failure: failures.isEmpty
                        ? nil : String(failures.joined(separator: " | ").prefix(500))
                ),
                on: database
            )
        } catch {
            logger.error("Recording retention outcome failed: \(String(reflecting: error))")
        }
    }

    /// Deletes triage rows whose last crash report has aged out of
    /// retention — otherwise a state row (including free-text notes)
    /// outlives every report with its signature, a retention-promise gap.
    /// Grows at triage speed, so one statement in the 24h loop suffices.
    @discardableResult
    static func purgeOrphanGroupStates(on database: any Database) async throws -> Int {
        guard let sql = database as? SQLDatabase else {
            throw Abort(.internalServerError, reason: "Retention requires a SQL database")
        }
        struct CountRow: Decodable { let count: Int }
        let row = try await sql.raw(
            """
            WITH deleted AS (
                DELETE FROM group_states gs
                WHERE NOT EXISTS (
                    SELECT 1 FROM crash_reports cr
                    WHERE cr.app_id = gs.app_id AND cr.signature = gs.signature
                )
                RETURNING 1
            )
            SELECT COUNT(*)::INT AS count FROM deleted
            """
        ).first(decoding: CountRow.self)
        return row?.count ?? 0
    }

    /// Ingest-quota counters are only meaningful for today; anything past
    /// the retention window is dead weight.
    @discardableResult
    static func purgeStaleQuotas(olderThanDays days: Int, on database: any Database) async throws -> Int {
        guard let sql = database as? SQLDatabase else {
            throw Abort(.internalServerError, reason: "Retention requires a SQL database")
        }
        let cutoff = cutoff(olderThanDays: days)
        struct CountRow: Decodable { let count: Int }
        let row = try await sql.raw(
            """
            WITH deleted AS (
                DELETE FROM ingest_quota_shards WHERE day < \(bind: cutoff) RETURNING 1
            ), unused AS (
                DELETE FROM ingest_quotas WHERE day < \(bind: cutoff) RETURNING 1
            )
            SELECT ((SELECT COUNT(*) FROM deleted) + (SELECT COUNT(*) FROM unused))::INT AS count
            """
        ).first(decoding: CountRow.self)
        return row?.count ?? 0
    }

    /// The audit trail names people (actor emails, and access-list entries in
    /// `target`), so it ages out on the same window as everything else.
    @discardableResult
    static func purgeAdminEvents(olderThanDays days: Int, on database: any Database) async throws -> Int {
        try await deleteCounting(
            "DELETE FROM admin_events WHERE day < \(bind: cutoff(olderThanDays: days)) RETURNING 1",
            on: database
        )
    }

    /// A rejection counter last bumped before the window describes a fleet
    /// that has since updated (or gone); keeping it forever is unbounded.
    @discardableResult
    static func purgeSchemaRejections(
        olderThanDays days: Int, on database: any Database
    ) async throws -> Int {
        try await deleteCounting(
            "DELETE FROM schema_rejections WHERE last_seen < \(bind: cutoff(olderThanDays: days)) RETURNING 1",
            on: database
        )
    }

    /// Symbol maps are build artifacts, not user data, but they are the
    /// largest rows in the database and one arrives per binary per build.
    /// A map goes once its version has no crash or metric reports left in
    /// the window — nothing remains for it to symbolicate — and it was
    /// itself uploaded before the window (a fresh upload for a version that
    /// hasn't reported yet stays).
    @discardableResult
    static func purgeSymbolMaps(olderThanDays days: Int, on database: any Database) async throws -> Int {
        let cutoff = cutoff(olderThanDays: days)
        return try await deleteCounting(
            """
            DELETE FROM symbol_maps sm
            WHERE sm.created_on < \(bind: cutoff)
              AND NOT EXISTS (
                  SELECT 1 FROM crash_reports cr
                  WHERE cr.app_id = sm.app_id AND cr.app_version = sm.app_version
                    AND cr.received_on >= \(bind: cutoff)
              )
              AND NOT EXISTS (
                  SELECT 1 FROM metrics_reports mr
                  WHERE mr.app_id = sm.app_id AND mr.app_version = sm.app_version
                    AND mr.received_on >= \(bind: cutoff)
              )
              AND NOT EXISTS (
                  SELECT 1 FROM metrics_daily md
                  WHERE md.app_id = sm.app_id AND md.app_version = sm.app_version
                    AND md.day >= \(bind: cutoff)
              )
            RETURNING 1
            """,
            on: database
        )
    }

    /// Exclusive bound for `day < cutoff`: a row from exactly `days` UTC days
    /// ago is on the deleted side, as the window has always been documented.
    static func cutoff(olderThanDays days: Int, now: Date = Date()) -> Date {
        UTCDay.adding(days: 1 - days, to: UTCDay.today(now: now))
    }

    /// Runs a `DELETE … RETURNING 1` and returns how many rows it removed.
    private static func deleteCounting(_ delete: SQLQueryString, on database: any Database) async throws -> Int {
        guard let sql = database as? SQLDatabase else {
            throw Abort(.internalServerError, reason: "Retention requires a SQL database")
        }
        struct CountRow: Decodable { let count: Int }
        let row = try await sql.raw(
            "WITH deleted AS (\(delete)) SELECT COUNT(*)::INT AS count FROM deleted"
        ).first(decoding: CountRow.self)
        return row?.count ?? 0
    }

    /// Deletes dashboard sessions whose stored expiry has passed and returns
    /// how many rows were removed. Every session carries an expiry (an hour
    /// for pre-login OIDC-flow sessions, seven days once authenticated); rows
    /// without one predate the TTL and are stale by definition. Without this,
    /// each anonymous hit to /dashboard/login would grow `_fluent_sessions`
    /// forever.
    @discardableResult
    static func purgeExpiredSessions(on database: any Database) async throws -> Int {
        guard let sql = database as? SQLDatabase else {
            throw Abort(.internalServerError, reason: "Retention requires a SQL database")
        }
        struct CountRow: Decodable { let count: Int }
        let row = try await sql.raw(
            """
            WITH deleted AS (
                DELETE FROM _fluent_sessions
                WHERE COALESCE((data ->> \(bind: DashboardAuthMiddleware.expiresKey))::double precision, 0)
                    < \(bind: Date().timeIntervalSince1970)
                RETURNING 1
            )
            SELECT COUNT(*)::INT AS count FROM deleted
            """
        ).first(decoding: CountRow.self)
        return row?.count ?? 0
    }
}

/// Runs the retention purges once at boot and then every 24 hours, logging
/// each run's deleted counts, and purges expired sessions hourly between. Registered from configure.swift (skipped in the
/// test environment). The window comes from `RETENTION_MONTHS` (default 6;
/// clamped to 1...24, unparseable values fall back with a warning) — there is
/// no disable value. Expired sessions are purged on the same schedule so
/// anonymous login-flow sessions cannot accumulate without bound.
final class RetentionScheduler: LifecycleHandler, @unchecked Sendable {
    private var task: Task<Void, Never>?

    func didBootAsync(_ application: Application) async throws {
        let months = Retention.months(
            fromEnvironment: Environment.get("RETENTION_MONTHS"), logger: application.logger
        )
        let days = months * Retention.daysPerMonth
        let database = application.db
        let logger = application.logger
        task = Task.detached {
            var tick = 0
            while Task.isCancelled == false {
                switch Retention.work(forTick: tick) {
                case .fullPass:
                    await Retention.runScheduledPass(
                        days: days, months: months, on: database, logger: logger
                    )
                case .sessionsOnly:
                    do {
                        let sessions = try await Retention.purgeExpiredSessions(on: database)
                        logger.debug("Session purge removed \(sessions) expired dashboard sessions")
                    } catch {
                        logger.error("Session purge failed: \(String(reflecting: error))")
                    }
                }
                tick += 1
                do {
                    try await Task.sleep(for: Retention.sessionPurgeInterval)
                } catch {
                    break
                }
            }
        }
    }

    func shutdownAsync(_ application: Application) async {
        task?.cancel()
        task = nil
    }
}
