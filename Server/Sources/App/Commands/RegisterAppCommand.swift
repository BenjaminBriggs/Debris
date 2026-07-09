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
        let app = AppModel(name: name, bundleID: bundleID)
        try await app.create(on: context.application.db)
        context.console.print("Registered \(name) (\(bundleID))")
        context.console.print("API key: \(app.apiKey)")
        context.console.print("Download DebrisConfig.plist from the dashboard's app page.")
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
        app.apiKey = AppModel.generateAPIKey()
        try await app.save(on: context.application.db)
        context.console.print("New API key: \(app.apiKey)")
        context.console.print("Re-download DebrisConfig.plist; the old key no longer works.")
    }
}

struct PurgeCommand: AsyncCommand {
    struct Signature: CommandSignature {
        @Option(name: "older-than-days", help: "Delete reports received more than N days ago")
        var olderThanDays: Int?
    }

    var help: String { "Deletes crash reports older than the retention window" }

    func run(using context: CommandContext, signature: Signature) async throws {
        let days = signature.olderThanDays ?? 90
        let cutoff = Calendar(identifier: .gregorian)
            .date(byAdding: .day, value: -days, to: Date())!
        let count = try await CrashReportModel.query(on: context.application.db)
            .filter(\.$receivedOn < cutoff)
            .count()
        try await CrashReportModel.query(on: context.application.db)
            .filter(\.$receivedOn < cutoff)
            .delete()
        context.console.print("Purged \(count) reports older than \(days) days")
    }
}
