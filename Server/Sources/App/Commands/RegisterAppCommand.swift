import Fluent
import Vapor

struct RegisterAppCommand: AsyncCommand {
    struct Signature: CommandSignature {
        @Option(name: "name", help: "Display name for the app")
        var name: String?

        @Option(name: "bundle-id", help: "The app's bundle identifier")
        var bundleID: String?
    }

    var help: String { "Registers a client app and prints its ingest API key" }

    func run(using context: CommandContext, signature: Signature) async throws {
        guard let name = signature.name, let bundleID = signature.bundleID else {
            context.console.error("Usage: register-app --name <name> --bundle-id <bundle id>")
            return
        }
        let app: AppModel
        do {
            app = try await AppRegistration.register(
                name: name, bundleID: bundleID, on: context.application.db
            )
        } catch let error as AppRegistrationError {
            context.console.error(error.message)
            return
        }
        context.console.print("Registered \(app.name) (\(app.bundleID))")
        context.console.print("Ingest API key (shown once — stored hashed): \(app.apiKey)")
        context.console.print(
            "Symbols key for debris-symbols/CI (shown once — never bundle it): \(app.symbolsKey)")
        context.console.print("DebrisConfig.plist for the ingest key:")
        context.console.print(AppRegistration.configPlist(for: app))
    }
}

struct RotateKeyCommand: AsyncCommand {
    struct Signature: CommandSignature {
        @Option(name: "bundle-id", help: "The app's bundle identifier")
        var bundleID: String?
    }

    var help: String { "Generates a new API key for an app, invalidating the old one" }

    func run(using context: CommandContext, signature: Signature) async throws {
        guard let bundleID = signature.bundleID else {
            context.console.error("Usage: rotate-key --bundle-id <bundle id>")
            return
        }
        guard
            let app = try await AppModel.query(on: context.application.db)
                .filter(\.$bundleID == bundleID)
                .first()
        else {
            context.console.error("No app registered with bundle ID \(bundleID)")
            return
        }
        try await AppRegistration.rotateKey(for: app, on: context.application.db)
        context.console.print("New API key (shown once — stored hashed): \(app.apiKey)")
        context.console.print("The old key no longer works. DebrisConfig.plist for the new key:")
        context.console.print(AppRegistration.configPlist(for: app))
    }
}

struct RotateSymbolsKeyCommand: AsyncCommand {
    struct Signature: CommandSignature {
        @Option(name: "bundle-id", help: "The app's bundle identifier")
        var bundleID: String?
    }

    var help: String {
        "Generates a new symbols-upload key for an app (the CI-side secret for debris-symbols), invalidating the old one"
    }

    func run(using context: CommandContext, signature: Signature) async throws {
        guard let bundleID = signature.bundleID else {
            context.console.error("Usage: rotate-symbols-key --bundle-id <bundle id>")
            return
        }
        guard
            let app = try await AppModel.query(on: context.application.db)
                .filter(\.$bundleID == bundleID)
                .first()
        else {
            context.console.error("No app registered with bundle ID \(bundleID)")
            return
        }
        try await AppRegistration.rotateSymbolsKey(for: app, on: context.application.db)
        context.console.print(
            "New symbols key (shown once — stored hashed, never bundle it): \(app.symbolsKey)")
        context.console.print("The old symbols key no longer works.")
    }
}

struct PurgeCommand: AsyncCommand {
    struct Signature: CommandSignature {
        @Option(
            name: "older-than-days",
            help: "Override the RETENTION_MONTHS window: delete reports received more than N days ago"
        )
        var olderThanDays: Int?
    }

    var help: String {
        "Deletes crash and metric reports older than the retention window (RETENTION_MONTHS, default 6 months)"
    }

    func run(using context: CommandContext, signature: Signature) async throws {
        let days: Int
        if let override = signature.olderThanDays {
            // A zero or negative override would put the cutoff at or after
            // today and irreversibly delete every report (received_on is
            // day-coarse). Retention has no disable value — refuse outright
            // rather than clamp to a window the operator never asked for.
            guard override >= 1 else {
                context.console.error(
                    "--older-than-days must be at least 1 (got \(override)); nothing was purged"
                )
                return
            }
            days = override
        } else {
            let months = Retention.months(
                fromEnvironment: Environment.get("RETENTION_MONTHS"),
                logger: context.application.logger
            )
            days = months * Retention.daysPerMonth
        }
        let count = try await Retention.purgeReports(olderThanDays: days, on: context.application.db)
        let metrics = try await Retention.purgeMetricsReports(
            olderThanDays: days, on: context.application.db
        )
        try await Summaries.purge(
            before: Retention.cutoff(olderThanDays: days), on: context.application.db)
        context.console.print("Purged \(count) reports and \(metrics) metric reports older than \(days) days")
    }
}
