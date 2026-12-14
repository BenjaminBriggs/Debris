import Fluent
import Vapor

/// `App seed-demo` — populates the database with realistic demo data so the
/// dashboard can be explored without a live SDK. No-op if apps already exist,
/// unless `--force` is passed. See `DemoData`.
struct SeedDemoCommand: AsyncCommand {
    struct Signature: CommandSignature {
        @Flag(name: "force", help: "Seed even when apps already exist")
        var force: Bool
    }

    var help: String {
        "Populates the database with realistic demo apps, crashes, and metrics for exploring the dashboard"
    }

    func run(using context: CommandContext, signature: Signature) async throws {
        let seeded = try await DemoData.seed(
            on: context.application.db, force: signature.force, logger: context.application.logger
        )
        if seeded {
            context.console.print("Demo data seeded. Sign in to the dashboard to explore it.")
        } else {
            context.console.print("Apps already exist — nothing seeded. Re-run with --force to seed anyway.")
        }
    }
}
