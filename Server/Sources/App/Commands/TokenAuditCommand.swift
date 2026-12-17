import Fluent
import Vapor

/// `swift run App token-audit <uuid> [--purge]` — transparency tooling: show
/// an operator (or a support thread) the complete set of rows one install
/// token maps to, and optionally delete them. The useful property is how
/// small the answer is: one app, at most ~30 days of day-coarse rows.
struct TokenAuditCommand: AsyncCommand {
    struct Signature: CommandSignature {
        @Argument(name: "token", help: "The install token (UUID) to audit")
        var token: String

        @Flag(name: "purge", help: "Delete every listed row after printing")
        var purge: Bool
    }

    var help: String {
        "Lists (and with --purge deletes) every stored row for one install token — the maximum blast radius of a single token"
    }

    func run(using context: CommandContext, signature: Signature) async throws {
        guard let token = UUID(uuidString: signature.token) else {
            context.console.error("'\(signature.token)' is not a UUID")
            return
        }
        let db = context.application.db
        let rows = try await TokenAudit.collect(token: token, on: db)
        if rows.isEmpty {
            context.console.print("No rows carry install token \(token.uuidString).")
            return
        }
        let day = Date.ISO8601FormatStyle(dateSeparator: .dash).year().month().day()
        for row in rows {
            context.console.print(
                "\(row.table)  \(row.id?.uuidString ?? "-")  app=\(row.appID.uuidString)  "
                    + "kind=\(row.kind)  version=\(row.appVersion)  received=\(row.receivedOn.formatted(day))"
            )
        }
        let crashes = rows.count(where: { $0.table == "crash_reports" })
        let metrics = rows.count(where: { $0.table == "metrics_reports" })
        context.console.print(
            "\(rows.count) row(s): \(crashes) crash, \(metrics) metrics, "
                + "\(rows.count - crashes - metrics) in the list of devices seen. "
                + "Token rotation is client-enforced (~30 days), so this is the token's full lifetime."
        )
        if signature.purge {
            let purged = try await TokenAudit.purge(token: token, on: db)
            context.console.print(
                "Purged \(purged.crashes) crash row(s) and \(purged.metrics) metrics row(s)."
            )
        }
    }
}
