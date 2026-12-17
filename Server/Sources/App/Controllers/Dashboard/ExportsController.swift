import DebrisModels
import Fluent
import FluentSQL
import SQLKit
import Vapor

/// CSV exports of the aggregate tables — the data-out path so leads stop
/// transcribing HTML. Reuses the page queries verbatim; exports are
/// day-coarse aggregates only: no install tokens, no row-level payloads,
/// and no sample_id (a row-level pointer) in the groups export.
struct ExportsController: RouteCollection, DashboardHelpers {
    func boot(routes: RoutesBuilder) throws {
        routes.get("groups.csv", use: groupsCSV)
        routes.get("reports-per-day.csv", use: reportsPerDayCSV)
        routes.get("apps", ":id", "versions.csv", use: versionsCSV)
    }

    @Sendable
    func groupsCSV(_ req: Request) async throws -> Response {
        let state = (try? req.query.get(String.self, at: "state")) ?? ""
        let filter = StatsQueries.GroupStateFilter(rawValue: state) ?? .defaultView
        let appID = UUID(uuidString: (try? req.query.get(String.self, at: "app")) ?? "")
        let search = ((try? req.query.get(String.self, at: "q")) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // No pagination: the export is the whole filtered set (bounded by
        // the same query the page uses, with a generous cap).
        let summaries = try await StatsQueries.groups(
            on: req.dashboardDB, limit: 10_000, offset: 0,
            filter: filter, appID: appID, search: search.isEmpty ? nil : search
        )
        var rows = [["signature", "kind", "state", "assignee", "count", "versions", "first_seen", "last_seen"]]
        for summary in summaries {
            rows.append([
                summary.signature, summary.kind, summary.state, summary.assignee ?? "",
                "\(summary.count)", "\(summary.versions)",
                dayString(summary.firstSeen), dayString(summary.lastSeen),
            ])
        }
        return Self.csvResponse(rows, filename: "debris-groups.csv")
    }

    @Sendable
    func reportsPerDayCSV(_ req: Request) async throws -> Response {
        let appID = UUID(uuidString: (try? req.query.get(String.self, at: "app")) ?? "")
        let perDay = try await StatsQueries.crashesPerDay(on: req.dashboardDB, appID: appID)
        var rows = [["day", "reports"]]
        for bucket in perDay {
            rows.append([dayString(bucket.day), "\(bucket.count)"])
        }
        return Self.csvResponse(rows, filename: "debris-reports-per-day.csv")
    }

    @Sendable
    func versionsCSV(_ req: Request) async throws -> Response {
        guard
            let id = req.parameters.get("id", as: UUID.self),
            try await AppModel.find(id, on: req.dashboardDB) != nil
        else {
            throw Abort(.notFound)
        }
        let summaries = try await StatsQueries.versionStats(
            on: req.dashboardDB, appID: id, limit: 10_000, offset: 0
        )
        var rows = [["app_version", "build_number", "crashes", "ooms", "hangs", "groups", "first_seen", "last_seen"]]
        for summary in summaries {
            rows.append([
                summary.appVersion, summary.buildNumber,
                "\(summary.crashes)", "\(summary.ooms)", "\(summary.hangs)", "\(summary.groups)",
                dayString(summary.firstSeen), dayString(summary.lastSeen),
            ])
        }
        return Self.csvResponse(rows, filename: "debris-versions.csv")
    }

    // MARK: - CSV encoding

    static func csvResponse(_ rows: [[String]], filename: String) -> Response {
        let body = rows
            .map { row in row.map(csvField).joined(separator: ",") }
            .joined(separator: "\r\n")
        let response = Response(status: .ok, body: .init(string: body + "\r\n"))
        response.headers.replaceOrAdd(name: .contentType, value: "text/csv; charset=utf-8")
        response.headers.replaceOrAdd(
            name: .contentDisposition, value: "attachment; filename=\"\(filename)\"")
        return response
    }

    /// RFC 4180 quoting, plus a leading apostrophe on formula-triggering
    /// characters so client-submitted strings (app versions and build
    /// numbers come from the public ingest key) can't execute in
    /// spreadsheets. Tab and carriage return are in OWASP's trigger set too:
    /// spreadsheets strip them and evaluate what follows. The full-width
    /// forms are there because some spreadsheet locales fold them to ASCII.
    static let formulaTriggers: Set<Unicode.Scalar> = [
        "=", "+", "-", "@", "\t", "\r", "\n",
        "\u{FF1D}", "\u{FF0B}", "\u{FF0D}", "\u{FF20}",
    ]
    static let quoteTriggers: Set<Unicode.Scalar> = [",", "\"", "\n", "\r"]

    /// Checks scalars, not `Character`s: Swift folds "\r\n" into one
    /// grapheme that equals neither "\r" nor "\n", so a Character check let
    /// a CRLF through unquoted and started a new row.
    static func csvField(_ raw: String) -> String {
        var field = raw
        if let first = field.unicodeScalars.first, formulaTriggers.contains(first) {
            field = "'" + field
        }
        if field.unicodeScalars.contains(where: quoteTriggers.contains) {
            // Doubled per scalar: `replacingOccurrences` matches whole
            // graphemes, so a quote carrying a combining mark stayed single
            // and ended the field early.
            var escaped = String.UnicodeScalarView()
            for scalar in field.unicodeScalars {
                if scalar == "\"" { escaped.append(scalar) }
                escaped.append(scalar)
            }
            field = "\"" + String(escaped) + "\""
        }
        return field
    }
}
