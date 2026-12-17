import DebrisModels
import Fluent
import Foundation
import SQLKit
import Vapor

/// Builds the daily summary tables (see `CreateDailySummaries`) from raw
/// reports, one day at a time.
///
/// `received_on` is the day a report arrived, so a past day never gains
/// rows: it is added up once and closed, and only today is ever rebuilt.
/// Nothing is updated while a report is being stored. A counter that every
/// upload touches is a queue for every upload (the ingest quota was one).
enum Summaries {
    /// The window every "last 30 days" figure covers, and how long an
    /// install token stays in `install_tokens` after it was last seen. The
    /// SDK rotates tokens after 30 days, so nothing needs one for longer.
    static let windowDays = 30

    /// Distinct texts are collected from at most this many reports per
    /// group and day, and binary names (which means opening the call stack)
    /// from fewer: one group's reports crash in the same place.
    static let maxTextReportsPerGroupDay = 100
    static let maxStackReportsPerGroupDay = 20

    /// Which raw rows a rebuild covers.
    enum Scope {
        case day(Date)
        /// Every day that still has its raw rows.
        case everyDay

        func matches(_ column: String) -> SQLQueryString {
            switch self {
            case .day(let day): "\(ident: column) = (\(bind: day))::date"
            case .everyDay: "TRUE"
            }
        }

        /// The same for metrics, whose raw rows go after `METRICS_RAW_DAYS`
        /// while their summaries stay: a day without raw rows must keep the
        /// summary it has.
        func matchesRawMetrics(_ column: String) -> SQLQueryString {
            """
            \(matches(column)) AND \(ident: column) NOT IN (
                SELECT day FROM summary_days WHERE raw_metrics = FALSE
            )
            """
        }
    }

    // MARK: - Rebuilding

    /// Taken for the length of every transaction that rewrites summaries
    /// ("debrissw"). Two rebuilds of one day would otherwise each delete the
    /// old rows and each insert new ones.
    static func lockForWriting(_ sql: any SQLDatabase) async throws {
        try await sql.raw("SELECT pg_advisory_xact_lock(\(literal: 0x6465_6272_6973_7377))").run()
    }

    /// Replaces the scope's summaries in one transaction, so a page reading
    /// meanwhile sees the old figures or the new ones, never a mix.
    static func rebuild(_ scope: Scope, closing: Bool = false, on database: any Database) async throws {
        try await database.transaction { database in
            guard let sql = database as? SQLDatabase else {
                throw Abort(.internalServerError, reason: "Summaries require a SQL database")
            }
            try await lockForWriting(sql)
            try await rebuildMetrics(scope, on: sql)
            try await rebuildDiagnostics(scope, on: sql)
            try await collectTerms(matching: scope.matches("received_on"), on: sql)
            try await recordTokens(scope, on: sql)
            if case .day(let day) = scope {
                try await sql.raw(
                    """
                    INSERT INTO summary_days (day, closed) VALUES ((\(bind: day))::date, \(bind: closing))
                    ON CONFLICT (day) DO UPDATE SET closed = EXCLUDED.closed
                    """
                ).run()
            }
        }
    }

    /// Everything from the raw rows there are, then the group list. For
    /// tests, demo data, and an operator who changed rows by hand.
    static func rebuildEverything(on database: any Database) async throws {
        try await rebuild(.everyDay, on: database)
        try await refreshTotals(on: database)
    }

    private static func rebuildMetrics(_ scope: Scope, on sql: any SQLDatabase) async throws {
        for table in ["metrics_daily", "histogram_daily"] {
            try await sql.raw("DELETE FROM \(ident: table) WHERE \(scope.matchesRawMetrics("day"))").run()
        }
        // Built from `TerminationColumn`, compile-time constants. Added up as
        // float8: rows from before the ingest range check can be Int64-wide,
        // and two of those overflow a bigint.
        func sum(_ fields: [TerminationColumn]) -> String {
            let terms = fields.map { "(\($0.family.rawValue)->>'\($0.field)')::float8" }
            return "COALESCE(sum((\(terms.joined(separator: " + "))) * w), 0)"
        }
        let columns = TerminationColumn.allCases
        let names = columns.map(\.rawValue).joined(separator: ", ")
        let sums = columns.map { sum([$0]) }.joined(separator: ", ")
        let sessions = sum(columns.filter(\.isSession))
        let crashes = sum(columns.filter(\.isCrash))
        // OFFSET 0 keeps the subquery separate, so each payload is opened
        // once per row rather than once per column.
        try await sql.raw(
            """
            INSERT INTO metrics_daily
                (app_id, day, app_version, is_testflight, reports, sessions, crashes, \(unsafeRaw: names))
            SELECT app_id, received_on, COALESCE(app_version, ''), COALESCE(is_testflight_app, FALSE),
                   count(*), \(unsafeRaw: sessions), \(unsafeRaw: crashes), \(unsafeRaw: sums)
            FROM (
                SELECT app_id, received_on, app_version, is_testflight_app,
                       1.0 / COALESCE(sample_rate, 1) AS w,
                       payload->'foregroundTermination' AS fg,
                       payload->'backgroundTermination' AS bg
                FROM metrics_reports WHERE \(scope.matchesRawMetrics("received_on"))
                OFFSET 0
            ) reports
            GROUP BY 1, 2, 3, 4
            """
        ).run()
        let families = HistogramFamily.allCases.map { "('\($0.rawValue)')" }.joined(separator: ", ")
        try await sql.raw(
            """
            INSERT INTO histogram_daily
                (app_id, day, app_version, is_testflight, family, lower, upper, count)
            SELECT app_id, received_on, COALESCE(app_version, ''), COALESCE(is_testflight_app, FALSE),
                   family, (bucket->>'lower')::float8, (bucket->>'upper')::float8,
                   sum((bucket->>'count')::bigint / COALESCE(sample_rate, 1))
            FROM metrics_reports,
                 LATERAL (VALUES \(unsafeRaw: families)) AS families(family),
                 LATERAL jsonb_array_elements(
                     CASE WHEN jsonb_typeof(payload->family->'buckets') = 'array'
                          THEN payload->family->'buckets' ELSE '[]'::jsonb END
                 ) AS buckets(bucket)
            WHERE \(scope.matchesRawMetrics("received_on"))
            GROUP BY 1, 2, 3, 4, 5, 6, 7
            """
        ).run()
    }

    private static func rebuildDiagnostics(_ scope: Scope, on sql: any SQLDatabase) async throws {
        for table in ["group_daily", "environment_daily"] {
            try await sql.raw("DELETE FROM \(ident: table) WHERE \(scope.matches("day"))").run()
        }
        try await sql.raw(
            """
            INSERT INTO group_daily
                (app_id, day, signature, kind, app_version, build_number, is_testflight, reports, weight)
            SELECT app_id, received_on, COALESCE(signature, ''), kind, app_version, build_number,
                   COALESCE(is_testflight_app, FALSE), count(*), sum(1.0 / COALESCE(sample_rate, 1))
            FROM crash_reports WHERE \(scope.matches("received_on"))
            GROUP BY 1, 2, 3, 4, 5, 6, 7
            """
        ).run()
        // One scan, two breakdowns: by (platform, OS version) and by device.
        try await sql.raw(
            """
            INSERT INTO environment_daily (app_id, day, dimension, platform, value, weight)
            SELECT app_id, received_on,
                   CASE WHEN GROUPING(device_model) = 0 THEN 'device' ELSE 'os' END,
                   COALESCE(platform, ''), COALESCE(device_model, os_version), sum(w)
            FROM (
                SELECT app_id, received_on, COALESCE(platform, 'iOS') AS platform, os_version,
                       device_model, 1.0 / COALESCE(sample_rate, 1) AS w
                FROM crash_reports WHERE \(scope.matches("received_on"))
            ) reports
            GROUP BY GROUPING SETS (
                (app_id, received_on, platform, os_version), (app_id, received_on, device_model)
            )
            """
        ).run()
    }

    /// The texts a group search looks through: termination reason, exception
    /// name, non-fatal message and key, and the stack's binary names.
    /// Deliberately not the signature, a digest nobody searches by.
    private static func collectTerms(
        matching filter: SQLQueryString, on sql: any SQLDatabase
    ) async throws {
        try await sql.raw(
            """
            INSERT INTO group_terms (app_id, signature, term_hash, term, last_seen)
            SELECT app_id, signature, md5(term), min(term), max(received_on)
            FROM (
                SELECT app_id, COALESCE(signature, '') AS signature, received_on,
                       termination_reason, diagnostic_raw,
                       row_number() OVER (
                           PARTITION BY app_id, signature, received_on ORDER BY id
                       ) AS n
                FROM crash_reports WHERE \(filter)
            ) reports, LATERAL (
                SELECT unnest(ARRAY[
                    termination_reason,
                    diagnostic_raw->>'objcExceptionName',
                    diagnostic_raw->>'nonFatalMessage',
                    diagnostic_raw->>'nonFatalKey'
                ]) AS term
                UNION ALL
                SELECT info->>'name' FROM jsonb_each(
                    CASE WHEN n <= \(literal: maxStackReportsPerGroupDay)
                          AND jsonb_typeof(diagnostic_raw->'callStackTree'->'binaryInfo') = 'object'
                         THEN diagnostic_raw->'callStackTree'->'binaryInfo' ELSE '{}'::jsonb END
                ) AS binaries(uuid, info)
            ) terms
            WHERE n <= \(literal: maxTextReportsPerGroupDay) AND term <> ''
            GROUP BY app_id, signature, md5(term)
            ON CONFLICT (app_id, signature, term_hash)
            DO UPDATE SET last_seen = GREATEST(group_terms.last_seen, EXCLUDED.last_seen)
            WHERE group_terms.last_seen < EXCLUDED.last_seen
            """
        ).run()
    }

    /// Production devices only: every count of people is. Rows that would
    /// not change are left alone, since today is rebuilt many times over.
    ///
    /// A token whose rate changed keeps the lowest weight it had. It was
    /// counted whenever its roll was under the highest of its rates, so that
    /// one says how many devices it stands for. The highest weight would
    /// count a fleet about twice in the month after a rate is lowered: the
    /// tenth still reporting as ten devices each, beside the rest.
    private static func recordTokens(_ scope: Scope, on sql: any SQLDatabase) async throws {
        try await sql.raw(
            """
            INSERT INTO install_tokens AS known
                (app_id, install_token, metrics_on, metrics_weight, app_version, crash_on, crash_weight)
            SELECT seen.* FROM (
                SELECT app_id, install_token,
                       max(received_on) FILTER (WHERE from_metrics) AS metrics_on,
                       min(w) FILTER (WHERE from_metrics) AS metrics_weight,
                       (array_agg(app_version ORDER BY received_on DESC, app_version DESC NULLS LAST)
                           FILTER (WHERE from_metrics))[1] AS app_version,
                       max(received_on) FILTER (WHERE NOT from_metrics) AS crash_on,
                       min(w) FILTER (WHERE NOT from_metrics) AS crash_weight
                FROM (
                    SELECT app_id, install_token, received_on, app_version,
                           1.0 / COALESCE(sample_rate, 1) AS w, TRUE AS from_metrics
                    FROM metrics_reports
                    WHERE \(scope.matches("received_on")) AND install_token IS NOT NULL
                      AND COALESCE(is_testflight_app, FALSE) = FALSE
                      AND received_on > CURRENT_DATE - \(literal: windowDays)
                    UNION ALL
                    SELECT app_id, install_token, received_on, NULL,
                           1.0 / COALESCE(sample_rate, 1), FALSE
                    FROM crash_reports
                    WHERE \(scope.matches("received_on")) AND install_token IS NOT NULL
                      AND COALESCE(is_testflight_app, FALSE) = FALSE
                      AND kind = \(bind: DiagnosticKind.crash.rawValue)
                      AND received_on > CURRENT_DATE - \(literal: windowDays)
                ) reports
                GROUP BY app_id, install_token
            ) seen
            LEFT JOIN install_tokens old USING (app_id, install_token)
            WHERE old.install_token IS NULL
               OR seen.metrics_on > COALESCE(old.metrics_on, '-infinity')
               OR seen.metrics_weight < COALESCE(old.metrics_weight, 'Infinity')
               OR (seen.metrics_on = old.metrics_on
                   AND seen.app_version IS DISTINCT FROM old.app_version)
               OR seen.crash_on > COALESCE(old.crash_on, '-infinity')
               OR seen.crash_weight < COALESCE(old.crash_weight, 'Infinity')
            ON CONFLICT (app_id, install_token) DO UPDATE SET
                metrics_weight = LEAST(known.metrics_weight, EXCLUDED.metrics_weight),
                app_version = CASE
                    WHEN EXCLUDED.metrics_on >= COALESCE(known.metrics_on, '-infinity')
                    THEN EXCLUDED.app_version ELSE known.app_version END,
                metrics_on = GREATEST(known.metrics_on, EXCLUDED.metrics_on),
                crash_weight = LEAST(known.crash_weight, EXCLUDED.crash_weight),
                crash_on = GREATEST(known.crash_on, EXCLUDED.crash_on)
            """
        ).run()
    }

    /// Brings `crash_groups` in line with `group_daily`, and recounts people,
    /// behind each group and over each app: distinct tokens can't be added up
    /// by day.
    static func refreshTotals(on database: any Database) async throws {
        try await database.transaction { database in
            guard let sql = database as? SQLDatabase else {
                throw Abort(.internalServerError, reason: "Summaries require a SQL database")
            }
            try await lockForWriting(sql)
            try await sql.raw(
                """
                INSERT INTO crash_groups AS known
                    (app_id, signature, kind, reports, weight, first_seen, last_seen, versions,
                     users, user_tokens, sample_id)
                SELECT totals.*, COALESCE(people.users, 0), COALESCE(people.tokens, 0),
                       COALESCE(
                           (SELECT id FROM crash_reports cr
                            WHERE cr.app_id = totals.app_id AND cr.signature = totals.signature
                              AND stack_omitted = FALSE
                            ORDER BY received_on DESC, id DESC LIMIT 1),
                           (SELECT id FROM crash_reports cr
                            WHERE cr.app_id = totals.app_id AND cr.signature = totals.signature
                            ORDER BY received_on DESC, id DESC LIMIT 1)
                       )
                FROM (
                    SELECT app_id, signature, min(kind), sum(reports)::bigint, sum(weight),
                           min(day), max(day), count(DISTINCT app_version)::int
                    FROM group_daily WHERE signature <> '' GROUP BY app_id, signature
                ) totals
                LEFT JOIN (
                    SELECT app_id, signature, sum(w) AS users, count(*) AS tokens
                    FROM (
                        SELECT app_id, signature, install_token,
                               min(1.0 / COALESCE(sample_rate, 1)) AS w
                        FROM crash_reports
                        WHERE signature IS NOT NULL AND install_token IS NOT NULL
                          AND received_on > CURRENT_DATE - \(literal: windowDays)
                        GROUP BY app_id, signature, install_token
                    ) devices
                    GROUP BY app_id, signature
                ) people USING (app_id, signature)
                ON CONFLICT (app_id, signature) DO UPDATE SET
                    kind = EXCLUDED.kind, reports = EXCLUDED.reports, weight = EXCLUDED.weight,
                    first_seen = EXCLUDED.first_seen, last_seen = EXCLUDED.last_seen,
                    versions = EXCLUDED.versions, users = EXCLUDED.users,
                    user_tokens = EXCLUDED.user_tokens, sample_id = EXCLUDED.sample_id
                WHERE (known.kind, known.reports, known.weight, known.first_seen, known.last_seen,
                       known.versions, known.users, known.user_tokens, known.sample_id)
                   IS DISTINCT FROM
                      (EXCLUDED.kind, EXCLUDED.reports, EXCLUDED.weight, EXCLUDED.first_seen,
                       EXCLUDED.last_seen, EXCLUDED.versions, EXCLUDED.users, EXCLUDED.user_tokens,
                       EXCLUDED.sample_id)
                """
            ).run()
            try await sql.raw(
                """
                DELETE FROM crash_groups g WHERE NOT EXISTS (
                    SELECT 1 FROM group_daily d
                    WHERE d.app_id = g.app_id AND d.signature = g.signature
                )
                """
            ).run()
            try await countUsers(on: sql)
        }
    }

    /// Distinct production install tokens over the last 30 days, for each app
    /// and for each version (a device counts under the last one it reported).
    ///
    /// Metrics can be sampled harder than crashes (`metrics_sample_rate`).
    /// Then a crash-only device is usually one whose metrics weren't picked,
    /// and the devices that were picked already stand for it, so it joins the
    /// denominator only if it weighs at least as much as they do.
    private static func countUsers(on sql: any SQLDatabase) async throws {
        let window: SQLQueryString = "CURRENT_DATE - \(literal: windowDays)"
        try await sql.raw("DELETE FROM app_users").run()
        // 0.999: an average of equal weights can come out a hair above them.
        try await sql.raw(
            """
            WITH reporting AS (
                SELECT app_id, sum(metrics_weight) AS devices, avg(metrics_weight) AS typical
                FROM install_tokens WHERE metrics_on > \(window) GROUP BY app_id
            ), crashing AS (
                SELECT t.app_id, sum(t.crash_weight) AS devices,
                       sum(t.crash_weight) FILTER (
                           WHERE COALESCE(t.metrics_on, '-infinity') <= \(window)
                             AND t.crash_weight >= r.typical * 0.999
                       ) AS crash_only
                FROM install_tokens t JOIN reporting r USING (app_id)
                WHERE t.crash_on > \(window) GROUP BY t.app_id
            )
            INSERT INTO app_users (app_id, active, crashed)
            SELECT r.app_id, r.devices + COALESCE(c.crash_only, 0), COALESCE(c.devices, 0)
            FROM reporting r LEFT JOIN crashing c USING (app_id)
            """
        ).run()
        try await sql.raw("DELETE FROM version_users").run()
        try await sql.raw(
            """
            INSERT INTO version_users (app_id, app_version, devices)
            SELECT app_id, app_version, sum(metrics_weight)
            FROM install_tokens
            WHERE app_version IS NOT NULL AND metrics_on > \(window)
            GROUP BY app_id, app_version
            """
        ).run()
    }

    // MARK: - Erasure and retention

    /// Re-derives what one install token's reports fed, after they were
    /// deleted: the days they arrived on, and the search texts of their
    /// groups. A day whose raw metrics are already gone keeps its totals,
    /// which hold no token. Call inside the transaction that deletes them.
    static func forget(
        token: UUID, days: [Date], groups: [(appID: UUID, signature: String)], on database: any Database
    ) async throws {
        guard let sql = database as? SQLDatabase else {
            throw Abort(.internalServerError, reason: "Summaries require a SQL database")
        }
        try await lockForWriting(sql)
        try await sql.raw("DELETE FROM install_tokens WHERE install_token = \(bind: token)").run()
        for group in groups {
            try await sql.raw(
                "DELETE FROM group_terms WHERE app_id = \(bind: group.appID) AND signature = \(bind: group.signature)"
            ).run()
            try await collectTerms(
                matching: """
                    app_id = \(bind: group.appID) AND signature IS NOT DISTINCT FROM \
                    NULLIF(\(bind: group.signature), '')
                    """,
                on: sql)
        }
        for day in days {
            try await rebuildMetrics(.day(day), on: sql)
            try await rebuildDiagnostics(.day(day), on: sql)
        }
        try await refreshTotals(on: database)
    }

    /// Deletes summaries on the raw reports' schedule, and install tokens
    /// once no 30-day figure can count them, or sooner if their reports are
    /// gone sooner. Returns the rows removed.
    @discardableResult
    static func purge(before cutoff: Date, now: Date = Date(), on database: any Database) async throws -> Int {
        guard let sql = database as? SQLDatabase else {
            throw Abort(.internalServerError, reason: "Summaries require a SQL database")
        }
        struct Count: Decodable { let count: Int }
        func delete(_ statement: SQLQueryString) async throws -> Int {
            try await sql.raw(
                "WITH deleted AS (\(statement) RETURNING 1) SELECT count(*)::int AS count FROM deleted"
            ).first(decoding: Count.self)?.count ?? 0
        }
        var removed = 0
        for table in ["metrics_daily", "histogram_daily", "group_daily", "environment_daily", "summary_days"] {
            removed += try await delete("DELETE FROM \(ident: table) WHERE day < \(bind: cutoff)")
        }
        removed += try await delete("DELETE FROM group_terms WHERE last_seen < \(bind: cutoff)")
        let firstDay = max(UTCDay.adding(days: 1 - windowDays, to: UTCDay.today(now: now)), cutoff)
        removed += try await delete(
            """
            DELETE FROM install_tokens
            WHERE GREATEST(COALESCE(metrics_on, '-infinity'), COALESCE(crash_on, '-infinity'))
                  < \(bind: firstDay)
            """
        )
        try await refreshTotals(on: database)
        return removed
    }
}

/// The histogram families the Metrics page draws, by their wire name.
enum HistogramFamily: String, CaseIterable {
    case hangTime
    case applicationResumeTime
    case timeToFirstDraw
    case optimizedTimeToFirstDraw
    case extendedLaunch
}

/// The termination counts in `metrics_daily`: column name, and where the
/// count sits in a report's payload. `isCrash` and `isSession` mirror
/// `ForegroundTerminationCounts.crashes` and `.sessions`.
enum TerminationColumn: String, CaseIterable {
    case fgNormal = "fg_normal"
    case fgMemoryLimit = "fg_memory_limit"
    case fgBadAccess = "fg_bad_access"
    case fgAbnormal = "fg_abnormal"
    case fgIllegalInstruction = "fg_illegal_instruction"
    case fgWatchdog = "fg_watchdog"
    case bgNormal = "bg_normal"
    case bgMemoryLimit = "bg_memory_limit"
    case bgHighCPU = "bg_high_cpu"
    case bgSystemPressure = "bg_system_pressure"
    case bgBadAccess = "bg_bad_access"
    case bgAbnormal = "bg_abnormal"
    case bgIllegalInstruction = "bg_illegal_instruction"
    case bgWatchdog = "bg_watchdog"
    case bgFileLock = "bg_file_lock"
    case bgTaskTimeout = "bg_task_timeout"

    enum Family: String {
        case foreground = "fg"
        case background = "bg"
    }

    var family: Family {
        rawValue.hasPrefix("fg_") ? .foreground : .background
    }

    var field: String {
        switch self {
        case .fgNormal, .bgNormal: "normalTerminationCount"
        case .fgMemoryLimit, .bgMemoryLimit: "memoryLimitTerminationCount"
        case .fgBadAccess, .bgBadAccess: "badAccessTerminationCount"
        case .fgAbnormal, .bgAbnormal: "abnormalTerminationCount"
        case .fgIllegalInstruction, .bgIllegalInstruction: "illegalInstructionTerminationCount"
        case .fgWatchdog, .bgWatchdog: "watchdogTerminationCount"
        case .bgHighCPU: "highCPUTerminationCount"
        case .bgSystemPressure: "systemPressureTerminationCount"
        case .bgFileLock: "fileLockTerminationCount"
        case .bgTaskTimeout: "taskTimeoutTerminationCount"
        }
    }

    var isSession: Bool { family == .foreground }

    var isCrash: Bool {
        switch self {
        case .fgBadAccess, .fgAbnormal, .fgIllegalInstruction, .fgWatchdog: true
        default: false
        }
    }
}
