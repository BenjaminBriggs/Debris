import Fluent
import FluentPostgresDriver
import Leaf
import Vapor

func configure(_ app: Application) async throws {
    // Fail closed: production (and every environment that isn't development
    // or testing) never falls back to development defaults.
    if app.environment.isHardened {
        try ProductionConfig.validate()
    }

    // Which routes and background work this process runs (DEBRIS_ROLES).
    let roles = try ServerRole.current()

    // Privacy: no request/access logging anywhere in this app. Client IPs are
    // never read (`req.remoteAddress` is unused) and must not be logged —
    // NoIPLoggingTests fails if either regresses. A fronting proxy must keep
    // the promise too: use the no-access-log configs in deploy/.
    app.logger.logLevel = Environment.get("LOG_LEVEL")
        .flatMap { Logger.Level(rawValue: $0) } ?? .notice

    // Host port 5433 (see docker-compose.yml), clear of a local Postgres on 5432.
    let defaultDatabaseURL = app.environment == .testing
        ? "postgres://admin:admin123@localhost:5433/debris_test"
        : "postgres://admin:admin123@localhost:5433/debris"
    let databaseURL = Environment.get("DATABASE_URL") ?? defaultDatabaseURL
    let postgres = try DatabaseSettings.postgresConfiguration(
        url: databaseURL, caFile: Environment.get("DATABASE_CA_FILE")
    )
    app.postgresConfiguration = postgres
    app.databases.use(
        .postgres(
            configuration: postgres,
            maxConnectionsPerEventLoop: DatabaseSettings.maxConnectionsPerEventLoop(
                Environment.get("DATABASE_MAX_CONNECTIONS_PER_EVENT_LOOP")
            )
        ),
        as: .psql
    )
    if roles.contains(.dashboard) {
        app.databases.use(
            .postgres(
                configuration: DashboardDatabase.configuration(from: postgres),
                maxConnectionsPerEventLoop: DashboardDatabase.maxConnectionsPerEventLoop
            ),
            as: .dashboard, isDefault: false
        )
    }

    app.migrations.add(CreateApp())
    app.migrations.add(CreateCrashReport())
    app.migrations.add(AddReceivedOnIndex())
    app.migrations.add(AddBreadcrumbs())
    app.migrations.add(AddWireV2())
    app.migrations.add(CreateGroupState())
    app.migrations.add(CreateSymbolMap())
    app.migrations.add(CreateMetricsReport())
    app.migrations.add(SessionRecord.migration)
    app.migrations.add(AddReceivedOnIdIndex())
    app.migrations.add(HashAPIKeys())
    app.migrations.add(CreateDashboardAccess())
    app.migrations.add(AddInstallToken())
    app.migrations.add(CreateReleaseMarker())
    app.migrations.add(AddSampleRate())
    app.migrations.add(CreateSchemaRejection())
    app.migrations.add(AddSymbolsKey())
    app.migrations.add(CreateIngestQuota())
    app.migrations.add(DayCoarseCrashWindows())
    app.migrations.add(CreateRetentionState())
    app.migrations.add(CreateAdminEvent())
    app.migrations.add(AddMetricsReceivedOnIndex())
    app.migrations.add(AddGroupWorkflow())
    app.migrations.add(ConstrainSampleRates())
    app.migrations.add(ScopeDedupKeysToApp())
    app.migrations.add(AddIngestQuotaBytes())
    app.migrations.add(AddKeysetIndexes())
    app.migrations.add(DropDuplicateCallStack())
    app.migrations.add(CascadeAppDeletes())
    app.migrations.add(AddInstallTokenIndexes())
    app.migrations.add(AddSymbolTextSectionEnd())
    app.migrations.add(AllowOpenGroupDetails())
    app.migrations.add(CreateDailySummaries())
    app.migrations.add(CreateIngestQuotaShards())
    app.migrations.add(AddMetricsSampling())
    app.migrations.add(AddStackOmitted())

    // Ingest cap; individual count caps are enforced in IngestController.
    app.routes.defaultMaxBodySize = "5mb"
    // gzip/deflate request bodies (debris-symbols compresses its uploads).
    // A fixed ceiling on the inflated size bounds a decompression bomb no
    // matter how well it compresses (a ratio limit would also refuse
    // legitimately repetitive symbol JSON); the per-route body limits —
    // 5 MB here, 50 MB for symbols — still cap what any handler collects.
    app.http.server.configuration.requestDecompression = .enabled(
        limit: .size(64 * 1024 * 1024)
    )

    app.views.use(.leaf)
    // The nav's light/dark toggle: <html data-theme="#theme()"> and the
    // form's return path (ThemeController.swift).
    app.leaf.tags["theme"] = ThemeTag()
    app.leaf.tags["currentPath"] = CurrentPathTag()
    app.leaf.tags["freshness"] = FreshnessTag()
    // Replace Vapor's default stack: RouteLoggingMiddleware logs every
    // request (method + full URL) at info, and the default ErrorMiddleware
    // logs URL + User-Agent for every error. Security headers go outermost so
    // they land on error responses too, not only on handler-built ones.
    app.middleware = Middlewares()
    app.middleware.use(SecurityHeadersMiddleware(production: app.environment.isHardened))
    app.middleware.use(PrivacyErrorMiddleware.make(environment: app.environment))
    if roles.contains(.dashboard) {
        app.middleware.use(FileMiddleware(publicDirectory: app.directory.publicDirectory))
    }

    // Postgres-backed sessions so deploys keep users signed in and multiple
    // instances share session state.
    app.sessions.use(.fluent)
    // Session cookie hardening. Secure only in production so plain-HTTP local
    // dev still works; a TLS-terminating proxy is assumed in production,
    // where the `__Host-` prefix also makes browsers refuse the cookie unless
    // it is Secure, host-only and Path=/ (no subdomain can plant or read it).
    let secureCookies = app.environment.isHardened
    app.sessions.configuration.cookieName = secureCookies ? "__Host-debris_session" : "debris_session"
    app.sessions.configuration.cookieFactory = { sessionID in
        .init(
            string: sessionID.string,
            path: "/",
            isSecure: secureCookies,
            isHTTPOnly: true,
            sameSite: .lax
        )
    }

    // Instantiate the OIDC client now (single-threaded) so its discovery cache
    // is shared and later concurrent reads never race to create it. Same for
    // the symbolication cache.
    _ = app.oidcClient
    _ = app.symbolicationCache

    // Scheduled retention: purge on boot, then every 24h (RETENTION_MONTHS,
    // default 6; clamped to 1...24, no disable value). Only for `serve`:
    // lifecycle handlers boot before any command runs, so CLI commands must
    // not start background passes. Tests drive the purge directly, so the
    // scheduler stays off in the test environment.
    if LaunchCommand.runsBackgroundWork(in: app.environment) {
        if roles.contains(.jobs) {
            app.lifecycle.use(SummaryScheduler())
            app.lifecycle.use(RetentionScheduler())
        } else {
            app.logger.notice(
                "This process runs no retention and no daily summaries: DEBRIS_ROLES leaves out jobs, so another must include it")
        }
        // Opt-in demo data: seeds once on boot when DEMO_SEED is truthy and the
        // database has no apps yet. Explicit — never runs unless asked for.
        if DemoData.isEnabled() {
            app.lifecycle.use(DemoSeeder())
        }
    }

    app.asyncCommands.use(RegisterAppCommand(), as: "register-app")
    app.asyncCommands.use(RotateKeyCommand(), as: "rotate-key")
    app.asyncCommands.use(RotateSymbolsKeyCommand(), as: "rotate-symbols-key")
    app.asyncCommands.use(PurgeCommand(), as: "purge")
    app.asyncCommands.use(TokenAuditCommand(), as: "token-audit")
    app.asyncCommands.use(MigrateLockedCommand(), as: "migrate-locked")
    app.asyncCommands.use(SeedDemoCommand(), as: "seed-demo")
    app.asyncCommands.use(DeleteAppCommand(), as: "delete-app")

    try routes(app, roles: roles)
}
