import Fluent
import FluentPostgresDriver
import Leaf
import Vapor

func configure(_ app: Application) async throws {
    // Privacy: no request/access logging anywhere in this app. Client IPs are
    // never read (`req.remoteAddress` is unused) and must not be logged. If a
    // reverse proxy fronts this server, configure it to not log ingest paths.
    app.logger.logLevel = Environment.get("LOG_LEVEL")
        .flatMap { Logger.Level(rawValue: $0) } ?? .notice

    // Host port 5433 (see docker-compose.yml), clear of a local Postgres on 5432.
    let defaultDatabaseURL = app.environment == .testing
        ? "postgres://admin:admin123@localhost:5433/debris_test"
        : "postgres://admin:admin123@localhost:5433/debris"
    let databaseURL = Environment.get("DATABASE_URL") ?? defaultDatabaseURL
    try app.databases.use(.postgres(url: databaseURL), as: .psql)

    app.migrations.add(CreateApp())
    app.migrations.add(CreateCrashReport())

    // Ingest cap; individual count caps are enforced in IngestController.
    app.routes.defaultMaxBodySize = "5mb"

    app.views.use(.leaf)
    app.middleware.use(FileMiddleware(publicDirectory: app.directory.publicDirectory))

    app.sessions.use(.memory)

    app.asyncCommands.use(RegisterAppCommand(), as: "register-app")
    app.asyncCommands.use(RotateKeyCommand(), as: "rotate-key")
    app.asyncCommands.use(PurgeCommand(), as: "purge")

    try routes(app)
}
