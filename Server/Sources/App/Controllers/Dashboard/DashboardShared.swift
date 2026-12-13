import DebrisModels
import Fluent
import FluentSQL
import SQLKit
import Vapor

// Shared vocabulary for the dashboard's per-screen controllers (split out of
// the original monolithic DashboardController). Row/context types used by
// more than one screen live here; everything screen-specific stays with its
// controller.

/// Keyset cursor for the crashes list: the (received_on, id) sort key of a
/// boundary row, carried in `after`/`before` query parameters as
/// "<epochSeconds>_<uuid>". received_on is day-coarse, so epoch seconds
/// round-trip the stored timestamp exactly. Malformed values parse to nil
/// and fall back to the first page.
struct CrashCursor {
    let receivedOn: Date
    let id: UUID

    var encoded: String { "\(Int(receivedOn.timeIntervalSince1970))_\(id.uuidString)" }

    init(receivedOn: Date, id: UUID) {
        self.receivedOn = receivedOn
        self.id = id
    }

    init?(_ raw: String?) {
        guard let raw, raw.isEmpty == false else { return nil }
        let parts = raw.split(separator: "_", maxSplits: 1)
        guard parts.count == 2, let seconds = Int(parts[0]),
              let id = UUID(uuidString: String(parts[1])) else { return nil }
        self.init(receivedOn: Date(timeIntervalSince1970: TimeInterval(seconds)), id: id)
    }
}

/// One entry in the nav's app selector.
struct NavApp: Codable {
    let id: String
    let name: String
}

struct GroupRow: Codable {
    let signature: String
    let shortSignature: String
    /// Raw kind (the badge's CSS class) and what the badge says.
    let kind: String
    let kindLabel: String
    let count: Int
    let versions: Int
    let firstSeen: String
    let lastSeen: String
    let title: String
    let state: String
    // 30-day daily sparkline (empty = no recent signal, em dash) and its
    // climbing/steady/falling/new direction label.
    let trendSpark: String
    let trend: String
    /// Distinct install tokens over the last 30 days, k-floored: "" (no
    /// tokens — pre-token clients) renders as an em dash, counts below the
    /// floor render as "<5" — a "1 user" row plus a device/OS breakdown
    /// would identify a person to a viewer with out-of-band knowledge.
    let users: String
    /// Triage owner (free text); empty = unassigned.
    let assignee: String
}

struct CrashRow: Codable {
    let id: String
    let kind: String
    let kindLabel: String
    let summary: String
    let appVersion: String
    let osVersion: String
    let deviceModel: String
    let receivedOn: String
}

/// The crashes list's TestFlight filter. `production` deliberately includes
/// reports that carry no channel flag (NULL = unknown) — the same
/// "unknown counts as production" choice the overview footnotes.
enum ChannelFilter: String {
    case all = ""
    case production
    case testflight
}

/// Helpers every dashboard screen controller needs: paging, admin gating,
/// day-coarse formatting, row builders. Conform and call unqualified.
protocol DashboardHelpers {}

extension DashboardHelpers {
    /// The `page` query parameter, clamped to 1...maxPage. Unparseable values
    /// (including integers wider than Int) fall back to page 1.
    func pageNumber(_ req: Request) -> Int {
        min(max((try? req.query.get(Int.self, at: "page")) ?? 1, 1), DashboardController.maxPage)
    }

    /// Admin-only surfaces: access-list management and app registration/key
    /// rotation (key material). Everything else is open to members.
    func requireAdmin(_ req: Request) throws {
        guard req.isDashboardAdmin else {
            throw Abort(.forbidden, reason: "Admin role required")
        }
    }

    /// All registered apps for the nav selector, sorted by name.
    func navAppList(on db: Database) async throws -> [NavApp] {
        try await AppModel.query(on: db).sort(\.$name).all().map {
            NavApp(id: $0.id?.uuidString ?? "", name: $0.name)
        }
    }



    func groupRows(
        _ summaries: [StatsQueries.GroupSummary], on db: Database, appID: UUID? = nil
    ) async throws -> [GroupRow] {
        // Summary columns only: one undecodable sample row must not 500
        // every page that lists groups.
        let samples = try await CrashSummary.fetch(ids: summaries.map(\.sampleID), on: db)
        let samplesByID = Dictionary(uniqueKeysWithValues: samples.map { ($0.id, $0) })
        // One grouped query each for every row's 30-day series and distinct
        // users; scoped to the app when the summaries are (the single-app
        // overview).
        let dailyCounts = try await StatsQueries.perGroupDailyCounts(
            on: db, signatures: summaries.map(\.signature), appID: appID
        )
        let usersBySignature = try await StatsQueries.usersPerGroup(
            on: db, signatures: summaries.map(\.signature), appID: appID
        )
        let daysBySignature = Dictionary(grouping: dailyCounts, by: \.signature)
        return summaries.map { summary in
            let sample = samplesByID[summary.sampleID]
            let series = paddedDays(
                (daysBySignature[summary.signature] ?? [])
                    .map { StatsQueries.DayCount(day: $0.day, count: $0.count) },
                days: 30
            ).map(\.count)
            let trend = Trend.direction(
                of: series, hasBaseline: Trend.hasBaseline(firstSeen: summary.firstSeen)
            )
            return GroupRow(
                signature: summary.signature,
                shortSignature: String(summary.signature.prefix(12)),
                kind: summary.kind,
                kindLabel: DiagnosticKind.displayName(for: summary.kind),
                count: summary.count,
                versions: summary.versions,
                firstSeen: dayString(summary.firstSeen),
                lastSeen: dayString(summary.lastSeen),
                title: sample.map(self.summary(for:)) ?? summary.signature,
                state: summary.state,
                trendSpark: SVGChart.sparkline(series, tone: trend.rawValue),
                trend: trend.rawValue,
                users: userCountDisplay(usersBySignature[summary.signature]),
                assignee: summary.assignee ?? ""
            )
        }
    }

    /// Thousands-separated display count ("3,421") — Leaf prints raw ints, so
    /// anything user-facing that can grow past four digits formats here.
    func groupedCount(_ value: Int) -> String {
        SVGChart.grouped(value)
    }

    /// Compact count for tight spots like a donut's center ("5.9k", "12k").
    func compactCount(_ value: Int) -> String {
        if value >= 10_000 { return "\(value / 1000)k" }
        if value >= 1000 { return String(format: "%.1fk", Double(value) / 1000) }
        return "\(value)"
    }

    /// Crash-free rate display class: the same thresholds as the release
    /// traffic light — green ≥ 99.5%, amber ≥ 98%, red below.
    func rateClass(_ rate: Double?) -> String {
        guard let rate else { return "" }
        if rate >= 0.995 { return "good" }
        if rate >= 0.98 { return "warn" }
        return "danger"
    }

    /// "62%" device share for a version, or empty when there's no token
    /// denominator yet — an em dash in the template, never a fabricated 0%.
    func adoptionShare(
        _ adoption: (total: Int, byVersion: [String: Int]), version: String
    ) -> String {
        guard adoption.total > 0, let users = adoption.byVersion[version] else { return "" }
        return String(format: "%.0f%%", Double(users) / Double(adoption.total) * 100)
    }

    /// Percent-encodes a query-parameter value so it can't inject `&`/`=`.
    func urlEncoded(_ value: String) -> String {
        let allowed = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=+?/#"))
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
    }

    func summary(for model: CrashReportModel) -> String {
        summary(for: CrashSummary(model))
    }

    func summary(for row: CrashSummary) -> String {
        let frame = row.topBinary ?? "unknown frame"
        switch row.kind {
        case DiagnosticKind.crash.rawValue:
            if let name = row.objcExceptionName, name.isEmpty == false {
                return name
            }
            if let signal = row.signal {
                return "Signal \(signalName(signal)) in \(frame)"
            }
            return row.terminationReason ?? "Crash"
        case DiagnosticKind.hang.rawValue:
            let duration = row.hangDurationSeconds.map { String(format: "%.1fs", $0) } ?? "?"
            return "Hang (\(duration)) in \(frame)"
        case DiagnosticKind.cpuException.rawValue:
            return "CPU exception in \(frame)"
        case DiagnosticKind.diskWriteException.rawValue:
            return "Excessive disk writes in \(frame)"
        case DiagnosticKind.appLaunch.rawValue:
            let duration = row.launchDurationSeconds.map { String(format: "%.1fs", $0) } ?? "?"
            return "Slow launch (\(duration))"
        case DiagnosticKind.memoryException.rawValue:
            return "Memory exception (OOM) in \(frame)"
        case DiagnosticKind.nonFatal.rawValue:
            return row.nonFatalMessage ?? "Non-fatal"
        default:
            return row.kind
        }
    }

    func signalName(_ signal: Int) -> String {
        switch signal {
        case 4: "SIGILL"
        case 5: "SIGTRAP"
        case 6: "SIGABRT"
        case 8: "SIGFPE"
        case 9: "SIGKILL"
        case 10: "SIGBUS"
        case 11: "SIGSEGV"
        case 13: "SIGPIPE"
        default: "\(signal)"
        }
    }

    func crashRow(_ row: CrashSummary) -> CrashRow {
        CrashRow(
            id: row.id.uuidString,
            kind: row.kind,
            kindLabel: DiagnosticKind.displayName(for: row.kind),
            summary: summary(for: row),
            appVersion: row.appVersion,
            osVersion: row.osVersion,
            deviceModel: row.deviceModel,
            receivedOn: dayString(row.receivedOn)
        )
    }

    func dayString(_ date: Date) -> String {
        date.formatted(Date.ISO8601FormatStyle(dateSeparator: .dash).year().month().day())
    }

    /// Zero-pads day buckets so the 30-day chart shows gaps as gaps.
    func paddedDays(_ counts: [StatsQueries.DayCount], days: Int) -> [SVGChart.Bar] {
        let today = UTCDay.today()
        let countsByDay = Dictionary(
            counts.map { (UTCDay.start(of: $0.day), $0.count) },
            uniquingKeysWith: +
        )
        return (0..<days).reversed().map { offset in
            let day = UTCDay.adding(days: -offset, to: today)
            return SVGChart.Bar(
                label: UTCDay.shortLabel(day),
                count: countsByDay[day] ?? 0
            )
        }
    }

    // MARK: - Single-app scope

    /// The app scope for single-app screens (Crashes, Groups, Versions):
    /// the explicit `?app=` when it names a registered app, else the only
    /// registered app, else nil — the caller redirects to the Overview,
    /// which is the app switcher.
    func resolvedAppScope(_ req: Request, navApps: [NavApp]) -> UUID? {
        if let id = UUID(uuidString: (try? req.query.get(String.self, at: "app")) ?? ""),
            navApps.contains(where: { $0.id == id.uuidString }) {
            return id
        }
        if navApps.count == 1 {
            return UUID(uuidString: navApps[0].id)
        }
        return nil
    }

    // MARK: - k-suppression floor

    /// Distinct-user counts for display: "" for none (pre-token clients —
    /// em dash, never a fabricated count), "<5" below the floor, the
    /// sample-weighted estimate above. The floor tests the raw token count,
    /// never the estimate: one sampled device can estimate as ten users.
    /// The trade-off is documented in the roadmap: we lose the "exactly 1
    /// user" triage signal so a small cohort can't be singled out. The raw
    /// counts stay exact in the queries; this is display-layer only.
    func userCountDisplay(_ count: StatsQueries.UserCount?) -> String {
        guard let count, count.distinct > 0 else { return "" }
        if count.distinct < DashboardController.userCountFloor {
            return "<\(DashboardController.userCountFloor)"
        }
        return "\(count.estimated)"
    }

    /// The same floor for signature-scoped breakdown charts (per-group
    /// device/OS/version bars): a bucket with fewer distinct users than the
    /// floor renders "<5" at floor height instead of its report count, so a
    /// tiny cohort isn't enumerable per group. Users, not reports: one user
    /// crashing six times used to read as an exact "6". Token-less reports
    /// add no users, so they never lift a bucket over the floor, and the
    /// floor counts raw tokens, so sampling weights can't either.
    func flooredBars(_ rows: [StatsQueries.LabelUsersCount]) -> [SVGChart.Bar] {
        rows.map { row in
            row.rawUsers < DashboardController.userCountFloor
                ? SVGChart.Bar(
                    label: row.label,
                    count: DashboardController.userCountFloor,
                    displayCount: "<\(DashboardController.userCountFloor)"
                )
                : SVGChart.Bar(label: row.label, count: row.count)
        }
    }
}
