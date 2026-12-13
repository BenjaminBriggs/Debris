import Fluent
import Vapor

/// `delete-app --bundle-id <id> [--yes]`: without --yes, a dry run listing
/// what would be erased; with it, the app and all of its data are deleted.
struct DeleteAppCommand: AsyncCommand {
    struct Signature: CommandSignature {
        @Option(name: "bundle-id", help: "The app's bundle identifier")
        var bundleID: String?

        @Flag(name: "yes", help: "Actually delete (otherwise a dry run)")
        var yes: Bool
    }

    var help: String {
        "Deletes an app and every row stored for it (dry run unless --yes)"
    }

    func run(using context: CommandContext, signature: Signature) async throws {
        guard let bundleID = signature.bundleID else {
            context.console.error("Usage: delete-app --bundle-id <bundle id> [--yes]")
            return
        }
        let db = context.application.db
        guard let inventory = try await AppDeletion.inventory(bundleID: bundleID, on: db) else {
            context.console.error("No app registered with bundle ID \(bundleID)")
            return
        }
        context.console.print("\(inventory.app.name) (\(bundleID)) holds:")
        for row in inventory.rows {
            context.console.print("  \(row.table): \(row.count)")
        }
        guard signature.yes else {
            context.console.print("Dry run — nothing deleted. Re-run with --yes to delete.")
            return
        }
        _ = try await AppDeletion.delete(bundleID: bundleID, actor: "cli", on: db)
        context.console.print("Deleted \(bundleID) and all of its data.")
    }
}
