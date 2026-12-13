import DebrisModels
import Fluent
import SQLKit
import Vapor

/// Aggregations for the dashboard, as raw SQL — Fluent's query builder is a
/// poor fit for GROUP BY.
///
/// Sampling: report rows carry the client's `sample_rate`
/// (`SampleRateLimits.range`, NULL = 1; enforced at ingest and by a CHECK
/// constraint). Count aggregates weight each row by 1/rate so a sampled
/// fleet reads as an estimated total; distinct-device counts weight each
/// distinct token the same way. Weighted sums are bigint: at the 0.001
/// floor one row weighs 1000, which outgrows int4 well inside a retention
/// window. Group/version *cardinalities* (how many groups, how many
/// versions) stay unweighted — sampling thins rows, not categories.
enum StatsQueries {
    struct DayCount: Codable {
        let day: Date
        let count: Int
    }

    struct LabelCount: Codable {
        let label: String
        let count: Int
    }

    /// One crash group: a signature within one app. Triage state lives per
    /// (app, signature), so the same signature in two apps is two groups.
    struct GroupSummary: Codable {
        let appID: UUID
        let signature: String
        let kind: String
        let count: Int
        let firstSeen: Date
        let lastSeen: Date
        let versions: Int
        let sampleID: UUID
        let state: String
        /// Triage owner from this app's group_states row.
        let assignee: String?

        enum CodingKeys: String, CodingKey {
            case appID = "app_id"
            case signature, kind, count
            case firstSeen = "first_seen"
            case lastSeen = "last_seen"
            case versions
            case sampleID = "sample_id"
            case state
            case assignee
        }
    }

    /// Which triage states the group list shows. The raw values are the query
    /// parameter values; `defaultView` (empty) hides resolved and ignored.
    enum GroupStateFilter: String {
        case defaultView = ""
        case all
        case open
        case resolved
        case ignored
        case regressed
    }

    static func crashesPerDay(on db: Database, days: Int = 30, appID: UUID? = nil) async throws -> [DayCount] {
        guard let sql = db as? SQLDatabase else { return [] }
        let query: SQLQueryString
        
        if let appID {
            query = """
                SELECT received_on AS day, round(sum(1.0 / COALESCE(sample_rate, 1)))::bigint AS count
                FROM crash_reports
                WHERE received_on > CURRENT_DATE - \(literal: days) AND app_id = \(bind: appID)
                GROUP BY received_on ORDER BY received_on
                """
        } else {
            query = """
                SELECT received_on AS day, round(sum(1.0 / COALESCE(sample_rate, 1)))::bigint AS count
                FROM crash_reports
                WHERE received_on > CURRENT_DATE - \(literal: days)
                GROUP BY received_on ORDER BY received_on
                """
        }
        
        return try await sql.raw(query).all(decoding: DayCount.self)
    }

    /// Daily counts for a set of crash groups in one grouped query (never one
    /// per row), for the group-row sparklines. Only days with reports come
    /// back; callers pad the gaps.
    struct SignatureDayCount: Codable {
        let signature: String
        let day: Date
        let count: Int
    }

    static func perGroupDailyCounts(
        on db: Database, signatures: [String], days: Int = 30, appID: UUID? = nil
    ) async throws -> [SignatureDayCount] {
        guard let sql = db as? SQLDatabase, signatures.isEmpty == false else { return [] }
        let scope: SQLQueryString = appID.map { "AND app_id = \(bind: $0)" } ?? ""
        
        return try await sql.raw(
            """
            SELECT signature, received_on AS day, round(sum(1.0 / COALESCE(sample_rate, 1)))::bigint AS count
            FROM crash_reports
            WHERE signature = ANY(\(bind: signatures))
              AND received_on > CURRENT_DATE - \(literal: days) \(scope)
            GROUP BY signature, received_on ORDER BY received_on
            """
        ).all(decoding: SignatureDayCount.self)
    }

    /// Daily counts per app in one grouped query, for the app-row sparklines.
    struct AppDayCount: Codable {
        let appID: UUID
        let day: Date
        let count: Int

        enum CodingKeys: String, CodingKey {
            case appID = "app_id"
            case day, count
        }
    }

    static func perAppDailyCounts(on db: Database, days: Int = 30) async throws -> [AppDayCount] {
        guard let sql = db as? SQLDatabase else { return [] }
        return try await sql.raw(
            """
            SELECT app_id, received_on AS day, round(sum(1.0 / COALESCE(sample_rate, 1)))::bigint AS count
            FROM crash_reports
            WHERE received_on > CURRENT_DATE - \(literal: days)
            GROUP BY app_id, received_on ORDER BY received_on
            """
        ).all(decoding: AppDayCount.self)
    }

    /// Distinct install tokens per crash group over the last `days` days, one
    /// grouped query. Tokens rotate monthly client-side, so this reads as
    /// "users affected (30d)"; groups whose reports carry no token (pre-token
    /// clients) are simply absent — the dashboard shows an em dash.
    static func usersPerGroup(
        on db: Database, signatures: [String], days: Int = 30, appID: UUID? = nil
    ) async throws -> [String: UserCount] {
        guard let sql = db as? SQLDatabase, signatures.isEmpty == false else { return [:] }
        struct Row: Codable {
            let signature: String
            let users: Int
            let distinct: Int
        }

        let scope: SQLQueryString = appID.map { "AND app_id = \(bind: $0)" } ?? ""
        let rows = try await sql.raw(
            """
            SELECT signature, round(sum(w))::bigint AS users, count(*)::bigint AS distinct FROM (
                SELECT signature, install_token,
                       max(1.0 / COALESCE(sample_rate, 1)) AS w
                FROM crash_reports
                WHERE signature = ANY(\(bind: signatures))
                  AND install_token IS NOT NULL
                  AND received_on > CURRENT_DATE - \(literal: days) \(scope)
                GROUP BY signature, install_token
            ) tokens GROUP BY signature
            """
        ).all(decoding: Row.self)

        return Dictionary(uniqueKeysWithValues: rows.map {
            ($0.signature, UserCount(estimated: $0.users, distinct: $0.distinct))
        })
    }

    /// A user count two ways. `estimated` weights each install token by
    /// 1/sample_rate and is what the dashboard shows. `distinct` is the raw
    /// number of tokens behind it, and is what the k-floor tests: at a 0.1
    /// sample rate one person estimates as "10 users", which cleared a
    /// floor of 5 while identifying exactly one device.
    struct UserCount: Equatable, Sendable {
        let estimated: Int
        let distinct: Int
    }

    /// Distinct production install tokens per app over the last `days` days,
    /// for crash-free users: `active` is the union of devices seen in metric
    /// reports and devices that crashed, `crashed` the devices with at least
    /// one crash. A device that crashed but never sent metrics still used the
    /// app, so it joins the denominator rather than only the numerator —
    /// otherwise three crash-only devices next to four healthy ones read 0%
    /// instead of 3/7 crash-free. OOM terminations are counted separately
    /// everywhere and do not make a device "crashed" here either.
    ///
    /// Apps with no metrics token at all are absent: crash reports alone are
    /// a crashed-only sample (always 0%), not a fleet, so the dashboard shows
    /// an em dash until metric-carrying clients report.
    /// Production-only (NULL channel counts as production), matching the
    /// session-rate rule that beta never blends into a headline.
    static func userCounts(on db: Database, days: Int = 30) async throws -> [UUID: (active: Int, crashed: Int)] {
        guard let sql = db as? SQLDatabase else { return [:] }
        struct Row: Codable {
            let appID: UUID
            let active: Int
            let crashed: Int

            enum CodingKeys: String, CodingKey {
                case appID = "app_id"
                case active, crashed
            }
        }

        let rows = try await sql.raw(
            """
            SELECT app_id,
                   round(sum(w))::bigint AS active,
                   COALESCE(round(sum(w) FILTER (WHERE crashed)), 0)::bigint AS crashed
            FROM (
                SELECT app_id, install_token, max(w) AS w,
                       bool_or(crashed) AS crashed, bool_or(from_metrics) AS from_metrics
                FROM (
                    SELECT app_id, install_token, 1.0 / COALESCE(sample_rate, 1) AS w,
                           FALSE AS crashed, TRUE AS from_metrics
                    FROM metrics_reports
                    WHERE install_token IS NOT NULL
                      AND COALESCE(is_testflight_app, false) = false
                      AND received_on > CURRENT_DATE - \(literal: days)
                    UNION ALL
                    SELECT app_id, install_token, 1.0 / COALESCE(sample_rate, 1),
                           TRUE, FALSE
                    FROM crash_reports
                    WHERE install_token IS NOT NULL
                      AND COALESCE(is_testflight_app, false) = false
                      AND kind = \(bind: DiagnosticKind.crash.rawValue)
                      AND received_on > CURRENT_DATE - \(literal: days)
                ) seen
                GROUP BY app_id, install_token
            ) tokens
            GROUP BY app_id
            HAVING bool_or(from_metrics)
            """
        ).all(decoding: Row.self)

        return Dictionary(uniqueKeysWithValues: rows.map {
            ($0.appID, (active: $0.active, crashed: $0.crashed))
        })
    }

    /// Adoption denominator and per-version shares: distinct production
    /// install tokens per app_version in metric reports over the last `days`
    /// days, plus the app-wide distinct total. The total is its own count,
    /// not the sum — one device straddling an update reports two versions.
    static func versionAdoption(
        on db: Database, appID: UUID, days: Int = 30
    ) async throws -> (total: Int, byVersion: [String: Int]) {
        guard let sql = db as? SQLDatabase else { return (0, [:]) }
        struct Row: Codable {
            let appVersion: String?
            let users: Int

            enum CodingKeys: String, CodingKey {
                case appVersion = "app_version"
                case users
            }
        }
        // Per-version and total are separate weighted-distinct passes: a
        // device straddling an update appears under two versions but must
        // count once in the total, so the total groups by token alone.
        let rows = try await sql.raw(
            """
            SELECT app_version, COALESCE(round(sum(w)), 0)::bigint AS users FROM (
                SELECT app_version, install_token,
                       max(1.0 / COALESCE(sample_rate, 1)) AS w
                FROM metrics_reports
                WHERE app_id = \(bind: appID)
                  AND install_token IS NOT NULL
                  AND app_version IS NOT NULL
                  AND COALESCE(is_testflight_app, false) = false
                  AND received_on > CURRENT_DATE - \(literal: days)
                GROUP BY app_version, install_token
            ) tokens GROUP BY app_version
            """
        ).all(decoding: Row.self)
        struct TotalRow: Codable {
            let users: Int
        }
        let totalRow = try await sql.raw(
            """
            SELECT COALESCE(round(sum(w)), 0)::bigint AS users FROM (
                SELECT install_token, max(1.0 / COALESCE(sample_rate, 1)) AS w
                FROM metrics_reports
                WHERE app_id = \(bind: appID)
                  AND install_token IS NOT NULL
                  AND app_version IS NOT NULL
                  AND COALESCE(is_testflight_app, false) = false
                  AND received_on > CURRENT_DATE - \(literal: days)
                GROUP BY install_token
            ) tokens
            """
        ).first(decoding: TotalRow.self)
        return (
            totalRow?.users ?? 0,
            Dictionary(uniqueKeysWithValues: rows.compactMap { row in
                row.appVersion.map { ($0, row.users) }
            })
        )
    }

    static func countsByKind(on db: Database, appID: UUID? = nil) async throws -> [LabelCount] {
        guard let sql = db as? SQLDatabase else { return [] }
        let query: SQLQueryString
        if let appID {
            query = """
                SELECT kind AS label, round(sum(1.0 / COALESCE(sample_rate, 1)))::bigint AS count
                FROM crash_reports WHERE app_id = \(bind: appID)
                GROUP BY kind ORDER BY count DESC
                """
        } else {
            query = """
                SELECT kind AS label, round(sum(1.0 / COALESCE(sample_rate, 1)))::bigint AS count
                FROM crash_reports GROUP BY kind ORDER BY count DESC
                """
        }
        return try await sql.raw(query).all(decoding: LabelCount.self)
    }

    /// Breakdown by a fixed column, optionally within one crash group or one
    /// app. `column` is always a compile-time constant here, never user input.
    static func countsByColumn(
        on db: Database, column: String, signature: String? = nil,
        appID: UUID? = nil, limit: Int = 12
    ) async throws -> [LabelCount] {
        guard let sql = db as? SQLDatabase else { return [] }
        let columnRef = SQLColumn(column)
        // Scopes compose: group detail asks for one signature within one app.
        var scope: SQLQueryString = ""
        if let signature {
            scope = "AND signature = \(bind: signature)"
        }
        if let appID {
            scope = "\(scope) AND app_id = \(bind: appID)"
        }
        let query: SQLQueryString = """
            SELECT \(columnRef)::text AS label, round(sum(1.0 / COALESCE(sample_rate, 1)))::bigint AS count
            FROM crash_reports
            WHERE \(columnRef) IS NOT NULL \(scope)
            GROUP BY \(columnRef) ORDER BY count DESC LIMIT \(literal: limit)
            """
        return try await sql.raw(query).all(decoding: LabelCount.self)
    }

    /// A breakdown bucket with its weighted report count and weighted distinct
    /// users (install tokens; token-less rows add reports but no users).
    /// `rawUsers` is the unweighted token count the k-floor tests (see
    /// `UserCount`).
    struct LabelUsersCount: Codable {
        let label: String
        let count: Int
        let users: Int
        let rawUsers: Int

        enum CodingKeys: String, CodingKey {
            case label, count, users
            case rawUsers = "raw_users"
        }
    }

    /// One crash group's breakdown by a fixed column, with distinct users per
    /// bucket — what the group page's k-floor tests, since a bucket is
    /// identifying by how few *people* are in it, not how few reports (one
    /// user crashing six times is still one person). `column` is always a
    /// compile-time constant, never user input.
    ///
    /// Buckets under `userFloor` sort after every other bucket, by label: the
    /// page shows them as "<5", and ordering (or the LIMIT) by their real
    /// count would still place a floored bucket between its neighbours'
    /// counts, revealing what the floor hides.
    static func groupBreakdown(
        on db: Database, column: String, signature: String, appID: UUID?, limit: Int = 12,
        userFloor: Int = DashboardController.userCountFloor
    ) async throws -> [LabelUsersCount] {
        guard let sql = db as? SQLDatabase else { return [] }
        let columnRef = SQLColumn(column)
        let scope: SQLQueryString = appID.map { "AND app_id = \(bind: $0)" } ?? ""
        return try await sql.raw(
            """
            SELECT label, count, users, raw_users FROM (
                SELECT label,
                       round(sum(rows_w))::bigint AS count,
                       COALESCE(round(sum(user_w) FILTER (WHERE install_token IS NOT NULL)), 0)::bigint AS users,
                       count(install_token)::bigint AS raw_users
                FROM (
                    SELECT \(columnRef)::text AS label, install_token,
                           sum(1.0 / COALESCE(sample_rate, 1)) AS rows_w,
                           max(1.0 / COALESCE(sample_rate, 1)) AS user_w
                    FROM crash_reports
                    WHERE \(columnRef) IS NOT NULL AND signature = \(bind: signature) \(scope)
                    GROUP BY \(columnRef), install_token
                ) per_token
                GROUP BY label
            ) buckets
            ORDER BY raw_users >= \(literal: userFloor) DESC,
                     CASE WHEN raw_users >= \(literal: userFloor) THEN count END DESC,
                     label
            LIMIT \(literal: limit)
            """
        ).all(decoding: LabelUsersCount.self)
    }

    /// OS version distribution, platform-prefixed so iOS and tvOS never merge.
    /// `major: true` folds versions to their leading component ("iOS 27") for
    /// the at-a-glance view; `major: false` keeps the full version
    /// ("iOS 26.3.1"). Sample-rate weighted, like `countsByColumn`. A nil
    /// `limit` returns every bucket — the full-breakdown card promises every
    /// reported version, and the set is naturally bounded by Apple's releases.
    static func osVersionCounts(
        on db: Database, appID: UUID? = nil, major: Bool, limit: Int? = 12
    ) async throws -> [LabelCount] {
        guard let sql = db as? SQLDatabase else { return [] }
        // Compile-time constant, never user input — safe as raw SQL.
        let versionSQL = major ? "split_part(os_version, '.', 1)" : "os_version"
        let scope: SQLQueryString = appID.map { (id: UUID) -> SQLQueryString in
            "AND app_id = \(bind: id)"
        } ?? ""
        let limitClause: SQLQueryString = limit.map { "LIMIT \(literal: $0)" } ?? ""
        let query: SQLQueryString = """
            SELECT COALESCE(platform, 'iOS') || ' ' || \(unsafeRaw: versionSQL) AS label,
                   round(sum(1.0 / COALESCE(sample_rate, 1)))::bigint AS count
            FROM crash_reports
            WHERE os_version IS NOT NULL \(scope)
            GROUP BY label ORDER BY count DESC \(limitClause)
            """
        return try await sql.raw(query).all(decoding: LabelCount.self)
    }

    /// Report counts keyed by app, in one grouped query rather than a count
    /// per app.
    static func countsByApp(on db: Database) async throws -> [UUID: Int] {
        guard let sql = db as? SQLDatabase else { return [:] }
        struct Row: Codable {
            let appID: UUID
            let count: Int

            enum CodingKeys: String, CodingKey {
                case appID = "app_id"
                case count
            }
        }
        let rows = try await sql.raw(
            """
            SELECT app_id, round(sum(1.0 / COALESCE(sample_rate, 1)))::bigint AS count
            FROM crash_reports GROUP BY app_id
            """
        ).all(decoding: Row.self)
        return Dictionary(uniqueKeysWithValues: rows.map { ($0.appID, $0.count) })
    }

    // MARK: - Overview per-app aggregates (one grouped query per stat family)

    /// Crash and OOM (memoryException) counts per (app, version, channel) over
    /// the last `days` days, across all apps at once. App totals fold in Swift
    /// — the counts are additive — so the overview needs no per-app query.
    /// NULL channel counts as production, matching the rate split's rule.
    struct AppVersionCrashCounts: Codable {
        let appID: UUID
        let appVersion: String
        let isTestFlight: Bool
        let crashes: Int
        let ooms: Int

        enum CodingKeys: String, CodingKey {
            case appID = "app_id"
            case appVersion = "app_version"
            case isTestFlight = "is_testflight"
            case crashes, ooms
        }
    }

    static func crashOOMCounts(on db: Database, days: Int = 30) async throws -> [AppVersionCrashCounts] {
        guard let sql = db as? SQLDatabase else { return [] }
        return try await sql.raw(
            """
            SELECT app_id, app_version,
                   COALESCE(is_testflight_app, false) AS is_testflight,
                   COALESCE(round(sum(1.0 / COALESCE(sample_rate, 1)) FILTER (WHERE kind = \(bind: DiagnosticKind.crash.rawValue))), 0)::bigint AS crashes,
                   COALESCE(round(sum(1.0 / COALESCE(sample_rate, 1)) FILTER (WHERE kind = \(bind: DiagnosticKind.memoryException.rawValue))), 0)::bigint AS ooms
            FROM crash_reports
            WHERE received_on > CURRENT_DATE - \(literal: days)
            GROUP BY app_id, app_version, COALESCE(is_testflight_app, false)
            """
        ).all(decoding: AppVersionCrashCounts.self)
    }

    /// Open + regressed group counts keyed by app. A signature with no
    /// group_states row is open; group_states is unique on (app_id, signature),
    /// so a plain LEFT JOIN gives each group's effective state per app.
    static func openGroupCounts(on db: Database) async throws -> [UUID: Int] {
        guard let sql = db as? SQLDatabase else { return [:] }
        struct Row: Codable {
            let appID: UUID
            let count: Int

            enum CodingKeys: String, CodingKey {
                case appID = "app_id"
                case count
            }
        }
        let rows = try await sql.raw(
            """
            SELECT g.app_id, count(*)::int AS count
            FROM (
                SELECT DISTINCT app_id, signature
                FROM crash_reports WHERE signature IS NOT NULL
            ) g
            LEFT JOIN group_states s ON s.app_id = g.app_id AND s.signature = g.signature
            WHERE s.state IS NULL OR s.state = \(bind: GroupState.regressed.rawValue)
            GROUP BY g.app_id
            """
        ).all(decoding: Row.self)
        return Dictionary(uniqueKeysWithValues: rows.map { ($0.appID, $0.count) })
    }

    /// Fleet-wide count of regressed groups, for the overview hero. Groups are
    /// derived from crash_reports (like `openGroupCounts`), so a state row
    /// orphaned by retention never counts.
    static func regressedGroupTotal(on db: Database) async throws -> Int {
        guard let sql = db as? SQLDatabase else { return 0 }
        struct Row: Codable { let count: Int }
        let row = try await sql.raw(
            """
            SELECT count(DISTINCT (cr.app_id, cr.signature))::int AS count
            FROM crash_reports cr
            JOIN group_states gs ON gs.app_id = cr.app_id AND gs.signature = cr.signature
            WHERE gs.state = \(bind: GroupState.regressed.rawValue)
            """
        ).first(decoding: Row.self)
        return row?.count ?? 0
    }

    /// Each app's latest version by last-seen date across crash reports *and*
    /// metric reports (an app can ship a release that only phones home
    /// metrics). Dates are day-coarse, so same-day versions are the norm
    /// during a rollout overlap; ties break on `AppVersion.compare` in Swift —
    /// the same dotted-numeric ordering regression detection uses — because
    /// text collation would rank 9.9 above 10.0.
    static func latestVersions(on db: Database) async throws -> [UUID: String] {
        guard let sql = db as? SQLDatabase else { return [:] }
        struct Row: Codable {
            let appID: UUID
            let appVersion: String
            let lastSeen: Date

            enum CodingKeys: String, CodingKey {
                case appID = "app_id"
                case appVersion = "app_version"
                case lastSeen = "last_seen"
            }
        }
        let rows = try await sql.raw(
            """
            SELECT app_id, app_version, max(last_seen) AS last_seen
            FROM (
                SELECT app_id, app_version, max(received_on) AS last_seen
                FROM crash_reports GROUP BY app_id, app_version
                UNION ALL
                SELECT app_id, app_version, max(received_on)
                FROM metrics_reports WHERE app_version IS NOT NULL
                GROUP BY app_id, app_version
            ) u
            GROUP BY app_id, app_version
            """
        ).all(decoding: Row.self)
        var latest: [UUID: Row] = [:]
        for row in rows {
            guard let current = latest[row.appID] else {
                latest[row.appID] = row
                continue
            }
            if row.lastSeen > current.lastSeen
                || (row.lastSeen == current.lastSeen
                    && AppVersion.isNewer(row.appVersion, than: current.appVersion))
            {
                latest[row.appID] = row
            }
        }
        return latest.mapValues(\.appVersion)
    }

    /// The apps whose given version (normally `latestVersions`) has only
    /// TestFlight reports, crash or metrics — the purple "beta" pill instead
    /// of "latest", as on the Releases page, so a beta's em-dash production
    /// figures read as "no production yet" rather than missing data. A NULL
    /// channel counts as production, as everywhere else.
    static func testFlightOnly(on db: Database, versions: [UUID: String]) async throws -> Set<UUID> {
        guard let sql = db as? SQLDatabase, versions.isEmpty == false else { return [] }
        struct Row: Codable {
            let appID: UUID
            let appVersion: String
            let testFlightOnly: Bool

            enum CodingKeys: String, CodingKey {
                case appID = "app_id"
                case appVersion = "app_version"
                case testFlightOnly = "testflight_only"
            }
        }
        let appIDs = Array(versions.keys)
        let names = Array(Set(versions.values))
        let rows = try await sql.raw(
            """
            SELECT app_id, app_version, bool_and(testflight) AS testflight_only
            FROM (
                SELECT app_id, app_version, COALESCE(is_testflight_app, FALSE) AS testflight
                FROM crash_reports
                WHERE app_id IN (\(binds: appIDs)) AND app_version IN (\(binds: names))
                UNION ALL
                SELECT app_id, app_version, COALESCE(is_testflight_app, FALSE)
                FROM metrics_reports
                WHERE app_id IN (\(binds: appIDs)) AND app_version IN (\(binds: names))
            ) u
            GROUP BY app_id, app_version
            """
        ).all(decoding: Row.self)
        return Set(rows.filter { $0.testFlightOnly && versions[$0.appID] == $0.appVersion }.map(\.appID))
    }

    /// How many regressed groups have occurrences in each (app, version) —
    /// the overview's "did the latest release bring something back" marker.
    struct RegressedCount: Codable {
        let appID: UUID
        let appVersion: String
        let count: Int

        enum CodingKeys: String, CodingKey {
            case appID = "app_id"
            case appVersion = "app_version"
            case count
        }
    }

    static func regressedCounts(on db: Database) async throws -> [RegressedCount] {
        guard let sql = db as? SQLDatabase else { return [] }
        return try await sql.raw(
            """
            SELECT cr.app_id, cr.app_version, count(DISTINCT cr.signature)::int AS count
            FROM crash_reports cr
            JOIN group_states gs ON gs.app_id = cr.app_id AND gs.signature = cr.signature
            WHERE gs.state = \(bind: GroupState.regressed.rawValue)
            GROUP BY cr.app_id, cr.app_version
            """
        ).all(decoding: RegressedCount.self)
    }

    struct SymbolMapSummary: Codable {
        let appID: UUID
        let appVersion: String
        let buildNumber: String
        let binaries: Int
        let uploadedOn: Date

        enum CodingKeys: String, CodingKey {
            case appID = "app_id"
            case appVersion = "app_version"
            case buildNumber = "build_number"
            case binaries
            case uploadedOn = "uploaded_on"
        }
    }

    /// Uploaded symbol maps grouped per app build, newest upload first;
    /// one app's when `appID` is given (filtered in SQL, not after loading
    /// every app's summaries).
    static func symbolMapSummaries(on db: Database, appID: UUID? = nil) async throws -> [SymbolMapSummary] {
        guard let sql = db as? SQLDatabase else { return [] }
        let scope: SQLQueryString = appID.map { "WHERE app_id = \(bind: $0)" } ?? ""
        return try await sql.raw(
            """
            SELECT app_id, app_version, build_number,
                   count(*)::int AS binaries,
                   max(created_on) AS uploaded_on
            FROM symbol_maps
            \(scope)
            GROUP BY app_id, app_version, build_number
            ORDER BY uploaded_on DESC, app_version, build_number
            """
        ).all(decoding: SymbolMapSummary.self)
    }

    /// The ILIKE pattern for a user search string: wildcards escaped, then
    /// wrapped in %…% for substring matching.
    static func searchPattern(_ raw: String) -> String {
        let escaped = raw
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
        return "%\(escaped)%"
    }

    /// The searchable text of one crash_reports row (`table` is the alias
    /// in the caller's query, never user input): termination reason, ObjC
    /// exception name, non-fatal message/key, and the stack's binary names.
    /// Deliberately NOT the signature — it's a SHA-256 digest, substring
    /// search over it is meaningless.
    static func searchClause(pattern: String, table: String = "crash_reports") -> SQLQueryString {
        """
        (\(ident: table).termination_reason ILIKE \(bind: pattern)
         OR \(ident: table).diagnostic_raw->>'objcExceptionName' ILIKE \(bind: pattern)
         OR \(ident: table).diagnostic_raw->>'nonFatalMessage' ILIKE \(bind: pattern)
         OR \(ident: table).diagnostic_raw->>'nonFatalKey' ILIKE \(bind: pattern)
         OR EXISTS (
            SELECT 1 FROM jsonb_each(
                CASE jsonb_typeof(\(ident: table).diagnostic_raw->'callStackTree'->'binaryInfo')
                    WHEN 'object' THEN \(ident: table).diagnostic_raw->'callStackTree'->'binaryInfo'
                    ELSE '{}'::jsonb END
            ) AS binary_info(uuid, info)
            WHERE binary_info.info->>'name' ILIKE \(bind: pattern)
         ))
        """
    }

    static func groups(
        on db: Database, limit: Int = 100, offset: Int = 0,
        filter: GroupStateFilter = .defaultView, appID: UUID? = nil,
        search: String? = nil
    ) async throws -> [GroupSummary] {
        guard let sql = db as? SQLDatabase else { return [] }
        // A group is (app, signature) and its state is that app's
        // group_states row — no row = open. Folding state by signature
        // across apps let one app's ingest key flip another app's group to
        // "regressed". The WHERE fragment is a compile-time constant per
        // enum case, never user input.
        let stateFilter: String
        switch filter {
        case .defaultView: stateFilter = "(s.state IS NULL OR s.state = 'regressed')"
        case .all: stateFilter = "TRUE"
        case .open: stateFilter = "s.state IS NULL"
        case .regressed: stateFilter = "s.state = 'regressed'"
        case .ignored: stateFilter = "s.state = 'ignored'"
        case .resolved: stateFilter = "s.state = 'resolved'"
        }
        let appScope: SQLQueryString = appID.map { (id: UUID) -> SQLQueryString in
            "AND app_id = \(bind: id)"
        } ?? ""
        // A group matches when ANY of its member reports matches.
        let searchScope: SQLQueryString = search.map { (raw: String) -> SQLQueryString in
            "AND \(searchClause(pattern: searchPattern(raw), table: "cr"))"
        } ?? ""
        return try await sql.raw(
            """
            WITH g AS (
                SELECT app_id, signature,
                       min(kind) AS kind,
                       round(sum(1.0 / COALESCE(sample_rate, 1)))::bigint AS count,
                       min(received_on) AS first_seen,
                       max(received_on) AS last_seen,
                       count(DISTINCT app_version)::int AS versions,
                       (array_agg(id ORDER BY received_on DESC, id DESC))[1] AS sample_id
                FROM crash_reports cr
                WHERE signature IS NOT NULL \(appScope) \(searchScope)
                GROUP BY app_id, signature
            )
            SELECT g.*, COALESCE(s.state, 'open') AS state, s.assignee AS assignee
            FROM g LEFT JOIN group_states s
              ON s.app_id = g.app_id AND s.signature = g.signature
            WHERE \(unsafeRaw: stateFilter)
            ORDER BY count DESC, signature, app_id
            LIMIT \(literal: limit) OFFSET \(literal: offset)
            """
        ).all(decoding: GroupSummary.self)
    }

    struct VersionSummary: Codable {
        let appVersion: String
        let buildNumber: String
        let crashes: Int
        /// Memory exceptions (OOM terminations), counted separately from crashes.
        let ooms: Int
        let hangs: Int
        let groups: Int
        /// Channel presence from the SDK flag on each report: a version shows
        /// TestFlight while it's beta-only and gains Prod once App Store
        /// builds report in (NULL channel counts as production).
        let hasProduction: Bool
        let hasTestFlight: Bool
        let firstSeen: Date
        let lastSeen: Date

        enum CodingKeys: String, CodingKey {
            case appVersion = "app_version"
            case buildNumber = "build_number"
            case crashes, ooms, hangs, groups
            case hasProduction = "has_production"
            case hasTestFlight = "has_testflight"
            case firstSeen = "first_seen"
            case lastSeen = "last_seen"
        }
    }

    /// Per-(app_version, build_number) aggregates for one app, newest last-seen
    /// first, then newest version and build by `AppVersion.compare` — text
    /// collation put 9.9 above 10.0 among same-day versions. The sort and the
    /// page slice run in Swift over the app's (version, build) rows, a set
    /// bounded by how many builds the app has shipped. `count(DISTINCT
    /// signature)` ignores NULL signatures, matching the groups page's notion
    /// of a group. Memory exceptions (OOM terminations) are counted
    /// separately from crashes, as everywhere else on the dashboard.
    static func versionStats(
        on db: Database, appID: UUID, limit: Int = 100, offset: Int = 0
    ) async throws -> [VersionSummary] {
        guard let sql = db as? SQLDatabase else { return [] }
        let rows = try await sql.raw(
            """
            SELECT app_version, build_number,
                   COALESCE(round(sum(1.0 / COALESCE(sample_rate, 1)) FILTER (WHERE kind = \(bind: DiagnosticKind.crash.rawValue))), 0)::bigint AS crashes,
                   COALESCE(round(sum(1.0 / COALESCE(sample_rate, 1)) FILTER (WHERE kind = \(bind: DiagnosticKind.memoryException.rawValue))), 0)::bigint AS ooms,
                   COALESCE(round(sum(1.0 / COALESCE(sample_rate, 1)) FILTER (WHERE kind = \(bind: DiagnosticKind.hang.rawValue))), 0)::bigint AS hangs,
                   count(DISTINCT signature)::int AS groups,
                   bool_or(COALESCE(is_testflight_app, false) = false) AS has_production,
                   bool_or(COALESCE(is_testflight_app, false)) AS has_testflight,
                   min(received_on) AS first_seen,
                   max(received_on) AS last_seen
            FROM crash_reports
            WHERE app_id = \(bind: appID)
            GROUP BY app_version, build_number
            """
        ).all(decoding: VersionSummary.self)
        let sorted = rows.sorted { lhs, rhs in
            if lhs.lastSeen != rhs.lastSeen { return lhs.lastSeen > rhs.lastSeen }
            let version = AppVersion.compare(lhs.appVersion, rhs.appVersion)
            if version != .orderedSame { return version == .orderedDescending }
            return AppVersion.compare(lhs.buildNumber, rhs.buildNumber) == .orderedDescending
        }
        return Array(sorted.dropFirst(max(offset, 0)).prefix(max(limit, 0)))
    }

    struct VersionNewGroups: Codable {
        let appVersion: String
        let buildNumber: String
        let newGroups: Int

        enum CodingKeys: String, CodingKey {
            case appVersion = "app_version"
            case buildNumber = "build_number"
            case newGroups = "new_groups"
        }
    }

    /// How many crash groups first appeared in each version: every signature is
    /// attributed to the single version holding its earliest occurrence
    /// app-wide, then counted per version. `received_on` is day-coarse (privacy
    /// invariant), so a signature can first appear in two versions on the same
    /// day; it goes to the lowest by `AppVersion.compare` (version, then
    /// build) — text order attributed a 9.9/10.0 tie to 10.0. The sum of
    /// `new_groups` across all versions equals the app's distinct signature
    /// count.
    static func newGroupCounts(on db: Database, appID: UUID) async throws -> [VersionNewGroups] {
        guard let sql = db as? SQLDatabase else { return [] }
        struct FirstDayRow: Codable {
            let signature: String
            let appVersion: String
            let buildNumber: String

            enum CodingKeys: String, CodingKey {
                case signature
                case appVersion = "app_version"
                case buildNumber = "build_number"
            }
        }
        // Every (version, build) seen on each signature's first day.
        let rows = try await sql.raw(
            """
            SELECT DISTINCT signature, app_version, build_number FROM (
                SELECT signature, app_version, build_number, received_on,
                       min(received_on) OVER (PARTITION BY signature) AS first_day
                FROM crash_reports
                WHERE app_id = \(bind: appID) AND signature IS NOT NULL
            ) seen
            WHERE received_on = first_day
            """
        ).all(decoding: FirstDayRow.self)

        func earlier(_ lhs: FirstDayRow, _ rhs: FirstDayRow) -> Bool {
            let version = AppVersion.compare(lhs.appVersion, rhs.appVersion)
            if version != .orderedSame { return version == .orderedAscending }
            let build = AppVersion.compare(lhs.buildNumber, rhs.buildNumber)
            if build != .orderedSame { return build == .orderedAscending }
            return (lhs.appVersion, lhs.buildNumber) < (rhs.appVersion, rhs.buildNumber)
        }
        var counts: [String: (appVersion: String, buildNumber: String, count: Int)] = [:]
        for (_, candidates) in Dictionary(grouping: rows, by: \.signature) {
            guard let first = candidates.min(by: earlier) else { continue }
            let key = "\(first.appVersion)\u{0}\(first.buildNumber)"
            counts[key, default: (first.appVersion, first.buildNumber, 0)].count += 1
        }
        return counts.values.map {
            VersionNewGroups(appVersion: $0.appVersion, buildNumber: $0.buildNumber, newGroups: $0.count)
        }
    }

    struct GroupStateRow: Codable {
        /// Nil = open (a row kept only for its details).
        let state: String?
        let resolvedInAppVersion: String?
        let notes: String?
        let assignee: String?
        let issueURL: String?

        enum CodingKeys: String, CodingKey {
            case state
            case resolvedInAppVersion = "resolved_in_app_version"
            case notes
            case assignee
            case issueURL = "issue_url"
        }
    }

    /// One app's triage row for a signature; nil = open.
    static func groupState(
        on db: Database, appID: UUID, signature: String
    ) async throws -> GroupStateRow? {
        guard let sql = db as? SQLDatabase else { return nil }
        return try await sql.raw(
            """
            SELECT state, resolved_in_app_version, notes, assignee, issue_url
            FROM group_states
            WHERE app_id = \(bind: appID) AND signature = \(bind: signature)
            """
        ).first(decoding: GroupStateRow.self)
    }
}
