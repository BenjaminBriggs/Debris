import Fluent
import SQLKit

/// Small daily tables every dashboard page reads instead of the raw reports
/// (see `Summaries`). Raw rows are read to build them and to open one report.
///
/// Adds tables only, so a process still running the previous version keeps
/// working while a rolling upgrade is under way.
///
/// - `metrics_daily`, `histogram_daily`: daily metric reports, added up.
/// - `group_daily`, `environment_daily`: diagnostics, added up.
/// - `crash_groups`, `group_terms`: one row per group, and what a search finds.
/// - `install_tokens`: one row per rotating install token seen in the last 30
///   days, so counting users never re-reads a month of reports. It holds
///   nothing the reports don't: the token, two dates, a version, two weights.
/// - `app_users`, `version_users`: the users counted from those tokens, so a
///   page doesn't read millions of them.
/// - `summary_days`, `summary_state`: which days are done, and when.
///
/// Weighted sums stay fractional and round once, when read, so a page shows
/// the same figure it would have computed from the raw rows.
struct CreateDailySummaries: AsyncMigration {
    static let tables = [
        "metrics_daily", "histogram_daily", "group_daily", "environment_daily",
        "crash_groups", "group_terms", "install_tokens", "app_users", "version_users",
        "summary_days", "summary_state",
    ]

    func prepare(on database: Database) async throws {
        try await database.transaction { database in
            guard let sql = database as? SQLDatabase else { return }
            // An unknown version is stored as '', an unknown channel as
            // production: both are part of the key, where NULL never matches.
            try await sql.raw(
                """
                CREATE TABLE metrics_daily (
                    app_id uuid NOT NULL REFERENCES apps(id) ON DELETE CASCADE,
                    day date NOT NULL,
                    app_version text NOT NULL,
                    is_testflight boolean NOT NULL,
                    reports bigint NOT NULL,
                    sessions double precision NOT NULL,
                    crashes double precision NOT NULL,
                    fg_normal double precision NOT NULL,
                    fg_memory_limit double precision NOT NULL,
                    fg_bad_access double precision NOT NULL,
                    fg_abnormal double precision NOT NULL,
                    fg_illegal_instruction double precision NOT NULL,
                    fg_watchdog double precision NOT NULL,
                    bg_normal double precision NOT NULL,
                    bg_memory_limit double precision NOT NULL,
                    bg_high_cpu double precision NOT NULL,
                    bg_system_pressure double precision NOT NULL,
                    bg_bad_access double precision NOT NULL,
                    bg_abnormal double precision NOT NULL,
                    bg_illegal_instruction double precision NOT NULL,
                    bg_watchdog double precision NOT NULL,
                    bg_file_lock double precision NOT NULL,
                    bg_task_timeout double precision NOT NULL,
                    PRIMARY KEY (app_id, day, app_version, is_testflight)
                )
                """
            ).run()
            try await sql.raw("CREATE INDEX idx_md_day ON metrics_daily (day)").run()
            try await sql.raw(
                """
                CREATE TABLE histogram_daily (
                    app_id uuid NOT NULL REFERENCES apps(id) ON DELETE CASCADE,
                    day date NOT NULL,
                    app_version text NOT NULL,
                    is_testflight boolean NOT NULL,
                    family text NOT NULL,
                    lower double precision NOT NULL,
                    upper double precision NOT NULL,
                    count double precision NOT NULL
                )
                """
            ).run()
            try await sql.raw("CREATE INDEX idx_hd_app_day ON histogram_daily (app_id, day)").run()
            try await sql.raw("CREATE INDEX idx_hd_day ON histogram_daily (day)").run()
            // signature '' holds reports with no group, so totals still add up.
            try await sql.raw(
                """
                CREATE TABLE group_daily (
                    app_id uuid NOT NULL REFERENCES apps(id) ON DELETE CASCADE,
                    day date NOT NULL,
                    signature text NOT NULL,
                    kind text NOT NULL,
                    app_version text NOT NULL,
                    build_number text NOT NULL,
                    is_testflight boolean NOT NULL,
                    reports bigint NOT NULL,
                    weight double precision NOT NULL
                )
                """
            ).run()
            try await sql.raw(
                "CREATE INDEX idx_gd_app_signature_day ON group_daily (app_id, signature, day)"
            ).run()
            try await sql.raw("CREATE INDEX idx_gd_day ON group_daily (day)").run()
            try await sql.raw(
                """
                CREATE TABLE environment_daily (
                    app_id uuid NOT NULL REFERENCES apps(id) ON DELETE CASCADE,
                    day date NOT NULL,
                    dimension text NOT NULL,
                    platform text NOT NULL,
                    value text NOT NULL,
                    weight double precision NOT NULL
                )
                """
            ).run()
            try await sql.raw("CREATE INDEX idx_ed_app ON environment_daily (app_id, dimension)").run()
            try await sql.raw("CREATE INDEX idx_ed_day ON environment_daily (day)").run()
            try await sql.raw(
                """
                CREATE TABLE crash_groups (
                    app_id uuid NOT NULL REFERENCES apps(id) ON DELETE CASCADE,
                    signature text NOT NULL,
                    kind text NOT NULL,
                    reports bigint NOT NULL,
                    weight double precision NOT NULL,
                    first_seen date NOT NULL,
                    last_seen date NOT NULL,
                    versions integer NOT NULL,
                    users double precision NOT NULL,
                    user_tokens bigint NOT NULL,
                    sample_id uuid,
                    PRIMARY KEY (app_id, signature)
                )
                """
            ).run()
            // The hash keys the term: a long one would outgrow a btree entry.
            try await sql.raw(
                """
                CREATE TABLE group_terms (
                    app_id uuid NOT NULL REFERENCES apps(id) ON DELETE CASCADE,
                    signature text NOT NULL,
                    term_hash text NOT NULL,
                    term text NOT NULL,
                    last_seen date NOT NULL,
                    PRIMARY KEY (app_id, signature, term_hash)
                )
                """
            ).run()
            // Two weights, because metrics and crashes can be sampled at
            // different rates. Daily updates touch no indexed column, and the
            // spare room on each page lets Postgres rewrite rows in place.
            try await sql.raw(
                """
                CREATE TABLE install_tokens (
                    app_id uuid NOT NULL REFERENCES apps(id) ON DELETE CASCADE,
                    install_token uuid NOT NULL,
                    metrics_on date,
                    metrics_weight double precision,
                    app_version text,
                    crash_on date,
                    crash_weight double precision,
                    PRIMARY KEY (app_id, install_token)
                ) WITH (fillfactor = 80)
                """
            ).run()
            try await sql.raw(
                """
                CREATE TABLE app_users (
                    app_id uuid PRIMARY KEY REFERENCES apps(id) ON DELETE CASCADE,
                    active double precision NOT NULL,
                    crashed double precision NOT NULL
                )
                """
            ).run()
            try await sql.raw(
                """
                CREATE TABLE version_users (
                    app_id uuid NOT NULL REFERENCES apps(id) ON DELETE CASCADE,
                    app_version text NOT NULL,
                    devices double precision NOT NULL,
                    PRIMARY KEY (app_id, app_version)
                )
                """
            ).run()
            try await sql.raw(
                """
                CREATE TABLE summary_days (
                    day date PRIMARY KEY,
                    closed boolean NOT NULL DEFAULT false,
                    raw_metrics boolean NOT NULL DEFAULT true
                )
                """
            ).run()
            try await sql.raw(
                """
                CREATE TABLE summary_state (
                    key text PRIMARY KEY,
                    refreshed_at timestamptz NOT NULL,
                    took_ms integer NOT NULL,
                    day date NOT NULL,
                    day_rows bigint NOT NULL
                )
                """
            ).run()
        }
    }

    func revert(on database: Database) async throws {
        try await database.transaction { database in
            guard let sql = database as? SQLDatabase else { return }
            for table in Self.tables {
                try await sql.raw("DROP TABLE IF EXISTS \(ident: table)").run()
            }
        }
    }
}
