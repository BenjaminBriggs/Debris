import DebrisModels
import Fluent
import SQLKit
import Vapor

/// Aggregations for the per-app metrics page (roadmap #2). Termination counts
/// sum SQL-side with jsonb extraction; histograms are merged in Swift after
/// fetching the window's payloads — rows/day = devices/day, trivially small at
/// Debris's scale, and buckets don't sum sanely in SQL.
enum MetricsQueries {
    // MARK: - Termination sums

    /// Summed termination counts over the window. Zero-valued when no reports
    /// carry the family.
    struct TerminationSums {
        let foreground: ForegroundTerminationCounts
        let background: BackgroundTerminationCounts
        /// Foreground sessions and crashes summed SQL-side exactly as
        /// `channelSums` sums them (weighted terms added before rounding), so
        /// the metrics page and the overview can never disagree by rounding.
        /// The per-field counts above round each field and are for the table.
        let sessions: Int
        let crashes: Int

        /// Crash-free session rate from **foreground counts only** — a
        /// "session" is foreground use; background terminations are shown in
        /// the table but never in the headline rate. Nil when there is no
        /// denominator (no termination data in the window).
        var crashFreeRate: Double? {
            MetricsQueries.crashFreeRate(sessions: sessions, crashes: crashes)
        }

        static let zero = TerminationSums(
            foreground: .zero, background: .zero, sessions: 0, crashes: 0)
    }

    /// The one crash-free-sessions formula, shared by the metrics page, the
    /// overview, and the digest: `(sessions - crashes) / sessions` over
    /// foreground terminations, where every foreground exit is a session and
    /// a crash is any of `ForegroundTerminationCounts.crashes`. Nil when there
    /// is no denominator — callers render an em dash, never 0% or 100%.
    static func crashFreeRate(sessions: Int, crashes: Int) -> Double? {
        guard sessions > 0 else { return nil }
        return Double(sessions - crashes) / Double(sessions)
    }

    /// The rate as displayed, "99.95%": truncated, never rounded, so
    /// "100.00%" means there were no crashes at all (rounding showed one
    /// crash in 30,000 sessions as 100.00%). Integer math, so thresholds like
    /// 99.50% land exactly. Nil without a denominator.
    ///
    /// The multiply is full width: sessions are weighted by 1/sample_rate, so
    /// a few thousand reports at the count cap and the 0.001 floor push
    /// `crashFree * 10_000` past `Int.max`, and a plain `*` would trap and
    /// take the whole process down. The quotient is at most 10,000, so the
    /// division can't overflow.
    static func crashFreePercent(sessions: Int, crashes: Int) -> String? {
        guard sessions > 0 else { return nil }
        let crashFree = sessions - min(max(crashes, 0), sessions)
        let product = crashFree.multipliedFullWidth(by: 10_000)
        let basisPoints = sessions.dividingFullWidth(product).quotient
        return String(format: "%d.%02d%%", basisPoints / 100, basisPoints % 100)
    }

    /// The jsonb paths behind `ForegroundTerminationCounts.crashes` and
    /// `.sessions`, so SQL-side sums (`channelSums`) agree with the Swift
    /// definition field for field.
    static let foregroundCrashFields = [
        "badAccessTerminationCount", "abnormalTerminationCount",
        "illegalInstructionTerminationCount", "watchdogTerminationCount",
    ]
    static let foregroundSessionFields =
        ["normalTerminationCount", "memoryLimitTerminationCount"] + foregroundCrashFields

    /// One weighted foreground sum: the fields add per row, weight by
    /// 1/sample_rate, and round once on the total. A report without the
    /// foreground family yields NULL for the whole term and drops out of the
    /// sum. bigint end to end (see `terminationSums`). Field names are
    /// compile-time constants, never user input.
    static func foregroundSum(_ fields: [String], as alias: String) -> String {
        let terms = fields
            .map { "(payload#>>'{foregroundTermination,\($0)}')::bigint" }
            .joined(separator: " + ")
        return "COALESCE(round(sum((\(terms)) / COALESCE(sample_rate, 1))), 0)::bigint AS \(alias)"
    }

    /// Production-only by default (a NULL channel counts as production), the
    /// same rule as the overview and digest: beta never blends into a
    /// headline rate. `testFlight: true` reads the beta channel instead.
    static func terminationSums(
        on db: Database, appID: UUID, days: Int = 30, version: String? = nil,
        testFlight: Bool = false
    ) async throws -> TerminationSums {
        guard let sql = db as? SQLDatabase else {
            return .zero
        }
        struct Row: Codable {
            let fgNormal: Int, fgMemoryLimit: Int, fgBadAccess: Int
            let fgAbnormal: Int, fgIllegalInstruction: Int, fgWatchdog: Int
            let bgNormal: Int, bgMemoryLimit: Int, bgHighCPU: Int, bgSystemPressure: Int
            let bgBadAccess: Int, bgAbnormal: Int, bgIllegalInstruction: Int
            let bgWatchdog: Int, bgFileLock: Int, bgTaskTimeout: Int
            let sessions: Int, crashes: Int

            enum CodingKeys: String, CodingKey {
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
                case sessions, crashes
            }
        }
        // `sum(... IS NULL)` families contribute 0 via COALESCE — a report
        // without the family simply doesn't count. Casts are bigint end to
        // end: rows predating the ingest range check can carry Int64-wide
        // values, and a per-row (or summed) ::int would raise "integer out of
        // range" and 500 the metrics page. Counts weight by 1/sample_rate
        // (sampled fleets read as estimated totals); rates cancel the weight.
        func fg(_ field: String, as alias: String) -> String {
            "COALESCE(round(sum((payload#>>'{foregroundTermination,\(field)}')::bigint / COALESCE(sample_rate, 1))), 0)::bigint AS \(alias)"
        }
        func bg(_ field: String, as alias: String) -> String {
            "COALESCE(round(sum((payload#>>'{backgroundTermination,\(field)}')::bigint / COALESCE(sample_rate, 1))), 0)::bigint AS \(alias)"
        }
        let columns = [
            fg("normalTerminationCount", as: "fg_normal"),
            fg("memoryLimitTerminationCount", as: "fg_memory_limit"),
            fg("badAccessTerminationCount", as: "fg_bad_access"),
            fg("abnormalTerminationCount", as: "fg_abnormal"),
            fg("illegalInstructionTerminationCount", as: "fg_illegal_instruction"),
            fg("watchdogTerminationCount", as: "fg_watchdog"),
            bg("normalTerminationCount", as: "bg_normal"),
            bg("memoryLimitTerminationCount", as: "bg_memory_limit"),
            bg("highCPUTerminationCount", as: "bg_high_cpu"),
            bg("systemPressureTerminationCount", as: "bg_system_pressure"),
            bg("badAccessTerminationCount", as: "bg_bad_access"),
            bg("abnormalTerminationCount", as: "bg_abnormal"),
            bg("illegalInstructionTerminationCount", as: "bg_illegal_instruction"),
            bg("watchdogTerminationCount", as: "bg_watchdog"),
            bg("fileLockTerminationCount", as: "bg_file_lock"),
            bg("taskTimeoutTerminationCount", as: "bg_task_timeout"),
            foregroundSum(Self.foregroundSessionFields, as: "sessions"),
            foregroundSum(Self.foregroundCrashFields, as: "crashes"),
        ].joined(separator: ", ")

        // `columns` is a compile-time constant (field names above), never user
        // input; app/version/days are bound or literal-int.
        let versionFilter: SQLQueryString = version.map { "AND app_version = \(bind: $0)" } ?? ""
        let row = try await sql.raw(
            """
            SELECT \(unsafeRaw: columns)
            FROM metrics_reports
            WHERE app_id = \(bind: appID)
              AND COALESCE(is_testflight_app, FALSE) = \(bind: testFlight)
              AND received_on > CURRENT_DATE - \(literal: days)
              \(versionFilter)
            """
        ).first(decoding: Row.self)

        guard let row else {
            return .zero
        }
        return TerminationSums(
            foreground: ForegroundTerminationCounts(
                normalTerminationCount: row.fgNormal,
                memoryLimitTerminationCount: row.fgMemoryLimit,
                badAccessTerminationCount: row.fgBadAccess,
                abnormalTerminationCount: row.fgAbnormal,
                illegalInstructionTerminationCount: row.fgIllegalInstruction,
                watchdogTerminationCount: row.fgWatchdog
            ),
            background: BackgroundTerminationCounts(
                normalTerminationCount: row.bgNormal,
                memoryLimitTerminationCount: row.bgMemoryLimit,
                highCPUTerminationCount: row.bgHighCPU,
                systemPressureTerminationCount: row.bgSystemPressure,
                badAccessTerminationCount: row.bgBadAccess,
                abnormalTerminationCount: row.bgAbnormal,
                illegalInstructionTerminationCount: row.bgIllegalInstruction,
                watchdogTerminationCount: row.bgWatchdog,
                fileLockTerminationCount: row.bgFileLock,
                taskTimeoutTerminationCount: row.bgTaskTimeout
            ),
            sessions: row.sessions,
            crashes: row.crashes
        )
    }

    // MARK: - Overview channel sums

    /// Foreground termination sums per (app, version, channel) over the
    /// window — one grouped query across all apps, following the
    /// `StatsQueries.countsByApp` pattern (the overview must not query per
    /// app). App-level figures fold in Swift; the sums are additive.
    ///
    /// A NULL `is_testflight_app` (the wire's metric environment is optional)
    /// coalesces to **production** — the overview footnotes this choice rather
    /// than silently blending channels the other way.
    struct ChannelSums: Codable {
        let appID: UUID
        /// Nil = report carried no app version; counts toward the app's rate
        /// but no version's.
        let appVersion: String?
        let isTestFlight: Bool
        /// Foreground session ends (`ForegroundTerminationCounts.sessions`).
        let sessions: Int
        /// Foreground crashes (`ForegroundTerminationCounts.crashes`).
        let crashes: Int

        enum CodingKeys: String, CodingKey {
            case appID = "app_id"
            case appVersion = "app_version"
            case isTestFlight = "is_testflight"
            case sessions, crashes
        }
    }

    /// `days` days of reports ending `endingDaysAgo` days before today
    /// (0 includes today; the digest passes 1 to compare complete days).
    static func channelSums(
        on db: Database, days: Int = 30, endingDaysAgo: Int = 0
    ) async throws -> [ChannelSums] {
        guard let sql = db as? SQLDatabase else { return [] }
        // The same weighted sums terminationSums selects.
        let columns = [
            foregroundSum(Self.foregroundSessionFields, as: "sessions"),
            foregroundSum(Self.foregroundCrashFields, as: "crashes"),
        ].joined(separator: ", ")
        return try await sql.raw(
            """
            SELECT app_id, app_version,
                   COALESCE(is_testflight_app, FALSE) AS is_testflight,
                   \(unsafeRaw: columns)
            FROM metrics_reports
            WHERE received_on > CURRENT_DATE - \(literal: days + endingDaysAgo)
              AND received_on <= CURRENT_DATE - \(literal: endingDaysAgo)
            GROUP BY app_id, app_version, COALESCE(is_testflight_app, FALSE)
            """
        ).all(decoding: ChannelSums.self)
    }

    // MARK: - Merged histograms

    /// The window's histogram families, bucket counts summed across reports.
    /// Nil family = no report in the window carried it.
    struct MergedHistograms {
        var hangTime: HistogramPayload?
        var applicationResumeTime: HistogramPayload?
        var timeToFirstDraw: HistogramPayload?
        var optimizedTimeToFirstDraw: HistogramPayload?
        var extendedLaunch: HistogramPayload?
    }

    static func mergedHistograms(
        on db: Database, appID: UUID, days: Int = 30, version: String? = nil
    ) async throws -> MergedHistograms {
        let cutoff = UTCDay.adding(days: -days, to: UTCDay.today())
        var query = MetricsReportModel.query(on: db)
            .filter(\.$app.$id == appID)
            .filter(\.$receivedOn > cutoff)
        if let version {
            query = query.filter(\.$appVersion == version)
        }
        let payloads = try await query.all().map(\.payload)

        return MergedHistograms(
            hangTime: merge(payloads.compactMap(\.hangTime)),
            applicationResumeTime: merge(payloads.compactMap(\.applicationResumeTime)),
            timeToFirstDraw: merge(payloads.compactMap(\.timeToFirstDraw)),
            optimizedTimeToFirstDraw: merge(payloads.compactMap(\.optimizedTimeToFirstDraw)),
            extendedLaunch: merge(payloads.compactMap(\.extendedLaunch))
        )
    }

    /// Sums bucket counts keyed by `(lower, upper)` across histograms;
    /// overlapping keys sum, disjoint keys union, output ordered by lower
    /// bound. Nil when no histograms were present at all.
    static func merge(_ histograms: [HistogramPayload]) -> HistogramPayload? {
        guard histograms.isEmpty == false else { return nil }
        struct Key: Hashable {
            let lower: Double
            let upper: Double
        }
        var counts: [Key: Int] = [:]
        for histogram in histograms {
            for bucket in histogram.buckets {
                counts[Key(lower: bucket.lower, upper: bucket.upper), default: 0] += bucket.count
            }
        }
        let buckets = counts
            .map { HistogramPayload.Bucket(lower: $0.key.lower, upper: $0.key.upper, count: $0.value) }
            .sorted { ($0.lower, $0.upper) < ($1.lower, $1.upper) }
        return HistogramPayload(buckets: buckets)
    }

    /// Distinct app versions with metric reports for one app, for the
    /// dashboard's version filter (mirrors the crashes-page filter source).
    static func versions(on db: Database, appID: UUID, limit: Int = 12) async throws -> [String] {
        guard let sql = db as? SQLDatabase else { return [] }
        struct Row: Codable {
            let label: String
        }
        return try await sql.raw(
            """
            SELECT app_version AS label
            FROM metrics_reports
            WHERE app_id = \(bind: appID) AND app_version IS NOT NULL
            GROUP BY app_version ORDER BY count(*) DESC LIMIT \(literal: limit)
            """
        ).all(decoding: Row.self).map(\.label)
    }
}

extension ForegroundTerminationCounts {
    /// Foreground exits that ended the session in a crash: bad access
    /// (SIGSEGV/SIGBUS), abnormal (SIGABRT, uncaught exceptions), illegal
    /// instruction, and watchdog. Memory-limit terminations are sessions but
    /// not crashes — OOMs get their own tile, matching the convention other
    /// crash reporters use for "crash-free". Keep in sync with
    /// `MetricsQueries.foregroundCrashFields`.
    var crashes: Int {
        badAccessTerminationCount + abnormalTerminationCount
            + illegalInstructionTerminationCount + watchdogTerminationCount
    }

    /// Every foreground exit is one session end — the crash-free denominator.
    /// Keep in sync with `MetricsQueries.foregroundSessionFields`.
    var sessions: Int {
        normalTerminationCount + memoryLimitTerminationCount + crashes
    }

    static let zero = ForegroundTerminationCounts(
        normalTerminationCount: 0, memoryLimitTerminationCount: 0,
        badAccessTerminationCount: 0, abnormalTerminationCount: 0,
        illegalInstructionTerminationCount: 0, watchdogTerminationCount: 0
    )
}

extension BackgroundTerminationCounts {
    static let zero = BackgroundTerminationCounts(
        normalTerminationCount: 0, memoryLimitTerminationCount: 0,
        highCPUTerminationCount: 0, systemPressureTerminationCount: 0,
        badAccessTerminationCount: 0, abnormalTerminationCount: 0,
        illegalInstructionTerminationCount: 0, watchdogTerminationCount: 0,
        fileLockTerminationCount: 0, taskTimeoutTerminationCount: 0
    )
}
