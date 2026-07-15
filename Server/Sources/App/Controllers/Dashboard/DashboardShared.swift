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
    let kind: String
    let count: Int
    let versions: Int
    let firstSeen: String
    let lastSeen: String
    let title: String
    let state: String
    // 30-day daily sparkline (empty = no recent signal, em dash) and its
    // climbing/steady/falling direction label.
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

struct AppPickerLink: Codable {
    let name: String
    let url: String
}

/// Context for the pick-an-app interstitial single-app screens render when
/// several apps are registered and none is selected.
struct AppPickerContext: Codable {
    let heading: String
    let links: [AppPickerLink]
    let activeTab: String
    let navApps: [NavApp]
    let selectedAppID: String
    let email: String
    let csrfToken: String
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
        let sampleIDs = summaries.map(\.sampleID)
        let samples = sampleIDs.isEmpty
            ? []
            : try await CrashReportModel.query(on: db).filter(\.$id ~~ sampleIDs).all()
        let samplesByID = Dictionary(
            uniqueKeysWithValues: samples.compactMap { model in model.id.map { ($0, model) } }
        )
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
            return GroupRow(
                signature: summary.signature,
                shortSignature: String(summary.signature.prefix(12)),
                kind: summary.kind,
                count: summary.count,
                versions: summary.versions,
                firstSeen: dayString(summary.firstSeen),
                lastSeen: dayString(summary.lastSeen),
                title: sample.map(self.summary(for:)) ?? summary.signature,
                state: summary.state,
                trendSpark: SVGChart.sparkline(series),
                trend: Trend.direction(of: series).rawValue,
                users: userCountDisplay(usersBySignature[summary.signature] ?? 0),
                assignee: summary.assignee ?? ""
            )
        }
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
        switch model.kind {
        case DiagnosticKind.crash.rawValue:
            let raw = model.diagnosticRaw
            if let name = raw.objcExceptionName, name.isEmpty == false {
                return name
            }
            if let signal = model.signal {
                return "Signal \(signalName(signal)) in \(topFrame(model) ?? "unknown frame")"
            }
            return model.terminationReason ?? "Crash"
        case DiagnosticKind.hang.rawValue:
            let duration = model.hangDurationSeconds.map { String(format: "%.1fs", $0) } ?? "?"
            return "Hang (\(duration)) in \(topFrame(model) ?? "unknown frame")"
        case DiagnosticKind.cpuException.rawValue:
            return "CPU exception in \(topFrame(model) ?? "unknown frame")"
        case DiagnosticKind.diskWriteException.rawValue:
            return "Excessive disk writes in \(topFrame(model) ?? "unknown frame")"
        case DiagnosticKind.appLaunch.rawValue:
            let duration = model.diagnosticRaw.launchDurationSeconds
                .map { String(format: "%.1fs", $0) } ?? "?"
            return "Slow launch (\(duration))"
        case DiagnosticKind.memoryException.rawValue:
            return "Memory exception (OOM) in \(topFrame(model) ?? "unknown frame")"
        case DiagnosticKind.nonFatal.rawValue:
            return model.diagnosticRaw.nonFatalMessage ?? "Non-fatal"
        default:
            return model.kind
        }
    }

    func topFrame(_ model: CrashReportModel) -> String? {
        let tree = model.callStackTree
        guard
            let frame = tree.attributedThread?.flattenedFrames.first,
            let uuid = frame.binaryUUID,
            let name = tree.binaryInfo[uuid]?.name
        else { return nil }
        return name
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

    func crashRow(_ model: CrashReportModel) -> CrashRow {
        CrashRow(
            id: model.id?.uuidString ?? "",
            kind: model.kind,
            summary: summary(for: model),
            appVersion: model.appVersion,
            osVersion: model.osVersion,
            deviceModel: model.deviceModel,
            receivedOn: dayString(model.receivedOn)
        )
    }

    func dayString(_ date: Date) -> String {
        date.formatted(Date.ISO8601FormatStyle(dateSeparator: .dash).year().month().day())
    }

    /// Zero-pads day buckets so the 30-day chart shows gaps as gaps.
    func paddedDays(_ counts: [StatsQueries.DayCount], days: Int) -> [SVGChart.Bar] {
        let calendar = Calendar(identifier: .gregorian)
        let today = calendar.startOfDay(for: Date())
        let countsByDay = Dictionary(
            counts.map { (calendar.startOfDay(for: $0.day), $0.count) },
            uniquingKeysWith: +
        )
        return (0..<days).reversed().compactMap { offset in
            guard let day = calendar.date(byAdding: .day, value: -offset, to: today) else { return nil }
            return SVGChart.Bar(
                label: day.formatted(Date.ISO8601FormatStyle(dateSeparator: .dash).month().day()),
                count: countsByDay[day] ?? 0
            )
        }
    }

    // MARK: - Single-app scope

    /// The app scope for single-app screens (Crashes, Groups, Versions):
    /// the explicit `?app=` when it names a registered app, else the only
    /// registered app, else nil — the caller renders the app picker instead
    /// of a blended multi-app view.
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

    /// The pick-an-app interstitial for single-app screens on a multi-app
    /// server (or the empty state with no apps at all).
    func appPicker(
        _ req: Request, activeTab: String, heading: String,
        navApps: [NavApp], url: (NavApp) -> String
    ) async throws -> Response {
        let context = AppPickerContext(
            heading: heading,
            links: navApps.map { AppPickerLink(name: $0.name, url: url($0)) },
            activeTab: activeTab,
            navApps: navApps,
            selectedAppID: "",
            email: req.dashboardEmail,
            csrfToken: req.csrfToken()
        )
        // Explicitly typed: the async vs EventLoopFuture render() overloads
        // resolve differently across toolchains.
        let rendered: EventLoopFuture<View> = req.view.render("pick-app", context)
        let view = try await rendered.get()
        let response = Response(status: .ok, body: .init(buffer: view.data))
        response.headers.contentType = .html
        return response
    }

    // MARK: - k-suppression floor

    /// Distinct-user counts for display: "" for 0 (pre-token clients — em
    /// dash, never a fabricated count), "<5" below the floor, exact above.
    /// The trade-off is documented in the roadmap: we lose the "exactly 1
    /// user" triage signal so a small cohort can't be singled out. The raw
    /// counts stay exact in the queries; this is display-layer only.
    func userCountDisplay(_ count: Int) -> String {
        if count == 0 { return "" }
        if count < DashboardController.userCountFloor {
            return "<\(DashboardController.userCountFloor)"
        }
        return "\(count)"
    }

    /// The same floor for signature-scoped breakdown charts (per-group
    /// device/OS/version bars): buckets under the floor render "<5" and
    /// draw at floor height, so tiny cohorts aren't enumerable per group.
    func flooredBars(_ counts: [StatsQueries.LabelCount]) -> [SVGChart.Bar] {
        counts.map { row in
            row.count < DashboardController.userCountFloor
                ? SVGChart.Bar(
                    label: row.label,
                    count: DashboardController.userCountFloor,
                    displayCount: "<\(DashboardController.userCountFloor)"
                )
                : SVGChart.Bar(label: row.label, count: row.count)
        }
    }
}
