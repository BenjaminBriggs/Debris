import DebrisModels
import Fluent
import Vapor

struct DashboardController: RouteCollection {
    static let pageSize = 50

    func boot(routes: RoutesBuilder) throws {
        let dashboard = routes.grouped(SecurityHeadersMiddleware()).grouped("dashboard")
        dashboard.get("login", use: loginPage)
        dashboard.post("login", use: login)
        dashboard.post("logout", use: logout)

        let authed = dashboard.grouped(DashboardAuthMiddleware())
        authed.get(use: overview)
        authed.get("crashes", use: crashes)
        authed.get("crashes", ":id", use: crashDetail)
        authed.get("groups", use: groups)
        authed.get("groups", ":signature", use: groupDetail)
        authed.get("apps", use: apps)
        authed.get("apps", ":id", "config.plist", use: configPlist)
    }

    // MARK: - Auth

    struct LoginContext: Codable {
        var failed = false
    }

    @Sendable
    func loginPage(_ req: Request) async throws -> View {
        try await req.view.render("login", LoginContext())
    }

    @Sendable
    func login(_ req: Request) async throws -> Response {
        struct Form: Content {
            let password: String
        }
        let expected = Environment.get("DASHBOARD_PASSWORD") ?? ""
        let form = try req.content.decode(Form.self)
        guard expected.isEmpty == false, constantTimeEquals(form.password, expected) else {
            // Explicitly typed: overload resolution between the async and
            // EventLoopFuture render() variants differs across toolchains.
            let rendered: EventLoopFuture<View> = req.view.render("login", LoginContext(failed: true))
            let view = try await rendered.get()
            let response = Response(status: .unauthorized, body: .init(buffer: view.data))
            response.headers.contentType = .html
            return response
        }
        req.session.data[DashboardAuthMiddleware.sessionKey] = "true"
        return req.redirect(to: "/dashboard")
    }

    @Sendable
    func logout(_ req: Request) async throws -> Response {
        req.session.destroy()
        return req.redirect(to: "/dashboard/login")
    }

    // MARK: - Overview

    struct OverviewContext: Codable {
        let totalReports: Int
        let last30Days: Int
        let perDayChart: String
        let kindChart: String
        let topGroups: [GroupRow]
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
    }

    @Sendable
    func overview(_ req: Request) async throws -> View {
        let perDay = try await StatsQueries.crashesPerDay(on: req.db)
        let byKind = try await StatsQueries.countsByKind(on: req.db)
        let groupSummaries = try await StatsQueries.groups(on: req.db, limit: 10)
        let total = try await CrashReportModel.query(on: req.db).count()

        let context = OverviewContext(
            totalReports: total,
            last30Days: perDay.reduce(0) { $0 + $1.count },
            perDayChart: SVGChart.columns(paddedDays(perDay, days: 30)),
            kindChart: SVGChart.rows(byKind.map { .init(label: $0.label, count: $0.count) }),
            topGroups: try await groupRows(groupSummaries, on: req.db)
        )
        return try await req.view.render("dashboard", context)
    }

    // MARK: - Crash list

    struct CrashRow: Codable {
        let id: String
        let kind: String
        let summary: String
        let appVersion: String
        let osVersion: String
        let deviceModel: String
        let receivedOn: String
    }

    struct CrashListContext: Codable {
        let crashes: [CrashRow]
        let page: Int
        let hasNext: Bool
        let hasPrevious: Bool
        let filterQuery: String
        let kinds: [String]
        let versions: [String]
        let selectedKind: String
        let selectedVersion: String
    }

    @Sendable
    func crashes(_ req: Request) async throws -> View {
        let page = max((try? req.query.get(Int.self, at: "page")) ?? 1, 1)
        let kind = (try? req.query.get(String.self, at: "kind")) ?? ""
        let version = (try? req.query.get(String.self, at: "version")) ?? ""

        var query = CrashReportModel.query(on: req.db)
        if kind.isEmpty == false {
            query = query.filter(\.$kind == kind)
        }
        if version.isEmpty == false {
            query = query.filter(\.$appVersion == version)
        }
        let models = try await query
            .sort(\.$receivedOn, .descending)
            .sort(\.$id)
            .range(((page - 1) * Self.pageSize)..<(page * Self.pageSize + 1))
            .all()

        var filterQuery = ""
        if kind.isEmpty == false { filterQuery += "&kind=\(kind)" }
        if version.isEmpty == false { filterQuery += "&version=\(version)" }

        let versions = try await StatsQueries.countsByColumn(on: req.db, column: "app_version")

        let context = CrashListContext(
            crashes: models.prefix(Self.pageSize).map(crashRow),
            page: page,
            hasNext: models.count > Self.pageSize,
            hasPrevious: page > 1,
            filterQuery: filterQuery,
            kinds: DiagnosticKind.allCases.map(\.rawValue),
            versions: versions.map(\.label),
            selectedKind: kind,
            selectedVersion: version
        )
        return try await req.view.render("crashes", context)
    }

    // MARK: - Crash detail

    struct ThreadContext: Codable {
        let title: String
        let attributed: Bool
        let frames: [FrameContext]
    }

    struct FrameContext: Codable {
        let indent: Int
        let text: String
        let binaryUUID: String
    }

    struct CrashDetailContext: Codable {
        let id: String
        let kind: String
        let summary: String
        let signature: String
        let appVersion: String
        let buildNumber: String
        let osVersion: String
        let deviceModel: String
        let receivedOn: String
        let windowStart: String
        let windowEnd: String
        let terminationReason: String
        let virtualMemoryRegionInfo: String
        let threads: [ThreadContext]
        let rawJSON: String
    }

    @Sendable
    func crashDetail(_ req: Request) async throws -> View {
        guard
            let id = req.parameters.get("id", as: UUID.self),
            let model = try await CrashReportModel.find(id, on: req.db)
        else {
            throw Abort(.notFound)
        }

        let raw = model.diagnosticRaw
        let encoder = CrashReportCoding.encoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let rawJSON = String(data: try encoder.encode(raw), encoding: .utf8) ?? "{}"

        let context = CrashDetailContext(
            id: model.id?.uuidString ?? "",
            kind: model.kind,
            summary: summary(for: model),
            signature: model.signature ?? "",
            appVersion: model.appVersion,
            buildNumber: model.buildNumber,
            osVersion: model.osVersion,
            deviceModel: model.deviceModel,
            receivedOn: dayString(model.receivedOn),
            windowStart: dayString(model.windowStart),
            windowEnd: dayString(model.windowEnd),
            terminationReason: raw.terminationReason ?? "",
            virtualMemoryRegionInfo: raw.virtualMemoryRegionInfo ?? "",
            threads: CallStackFormatter.threads(from: model.callStackTreeValue).map { thread in
                ThreadContext(
                    title: thread.title,
                    attributed: thread.attributed,
                    frames: thread.frames.map {
                        FrameContext(indent: min($0.depth, 40) * 12, text: $0.text, binaryUUID: $0.binaryUUID)
                    }
                )
            },
            rawJSON: rawJSON
        )
        return try await req.view.render("crash-detail", context)
    }

    // MARK: - Groups

    struct GroupListContext: Codable {
        let groups: [GroupRow]
    }

    @Sendable
    func groups(_ req: Request) async throws -> View {
        let summaries = try await StatsQueries.groups(on: req.db)
        return try await req.view.render(
            "groups", GroupListContext(groups: try await groupRows(summaries, on: req.db))
        )
    }

    struct GroupDetailContext: Codable {
        let title: String
        let signature: String
        let count: Int
        let versionChart: String
        let osChart: String
        let crashes: [CrashRow]
    }

    @Sendable
    func groupDetail(_ req: Request) async throws -> View {
        guard let signature = req.parameters.get("signature") else {
            throw Abort(.notFound)
        }
        let members = try await CrashReportModel.query(on: req.db)
            .filter(\.$signature == signature)
            .sort(\.$receivedOn, .descending)
            .range(0..<Self.pageSize)
            .all()
        guard let sample = members.first else {
            throw Abort(.notFound)
        }
        let count = try await CrashReportModel.query(on: req.db)
            .filter(\.$signature == signature)
            .count()

        let byVersion = try await StatsQueries.countsByColumn(
            on: req.db, column: "app_version", signature: signature
        )
        let byOS = try await StatsQueries.countsByColumn(
            on: req.db, column: "os_version", signature: signature
        )

        let context = GroupDetailContext(
            title: summary(for: sample),
            signature: signature,
            count: count,
            versionChart: SVGChart.rows(byVersion.map { .init(label: $0.label, count: $0.count) }),
            osChart: SVGChart.rows(byOS.map { .init(label: $0.label, count: $0.count) }),
            crashes: members.map(crashRow)
        )
        return try await req.view.render("group-detail", context)
    }

    // MARK: - Apps

    struct AppRow: Codable {
        let id: String
        let name: String
        let bundleID: String
        let reportCount: Int
        let createdOn: String
    }

    struct AppListContext: Codable {
        let apps: [AppRow]
    }

    @Sendable
    func apps(_ req: Request) async throws -> View {
        let models = try await AppModel.query(on: req.db).sort(\.$name).all()
        var rows: [AppRow] = []
        for model in models {
            let count = try await CrashReportModel.query(on: req.db)
                .filter(\.$app.$id == model.id!)
                .count()
            rows.append(
                AppRow(
                    id: model.id?.uuidString ?? "",
                    name: model.name,
                    bundleID: model.bundleID,
                    reportCount: count,
                    createdOn: dayString(model.createdOn)
                )
            )
        }
        return try await req.view.render("apps", AppListContext(apps: rows))
    }

    /// DebrisConfig.plist download (Bunting bootstrap pattern): everything the
    /// client package needs, generated from the registration record.
    @Sendable
    func configPlist(_ req: Request) async throws -> Response {
        guard
            let id = req.parameters.get("id", as: UUID.self),
            let app = try await AppModel.find(id, on: req.db)
        else {
            throw Abort(.notFound)
        }
        let endpoint = Environment.get("PUBLIC_BASE_URL") ?? "http://localhost:8080"

        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>endpoint_url</key>
            <string>\(endpoint)/api/v1/reports</string>
            <key>api_key</key>
            <string>\(app.apiKey)</string>
            <key>collects</key>
            <array>
                <string>crashes</string>
                <string>hangs</string>
            </array>
        </dict>
        </plist>
        """

        let response = Response(status: .ok, body: .init(string: plist))
        response.headers.replaceOrAdd(name: .contentType, value: "application/x-plist")
        response.headers.replaceOrAdd(
            name: .contentDisposition, value: #"attachment; filename="DebrisConfig.plist""#
        )
        return response
    }

    // MARK: - Helpers

    private func groupRows(_ summaries: [StatsQueries.GroupSummary], on db: Database) async throws -> [GroupRow] {
        var rows: [GroupRow] = []
        for summary in summaries {
            let sample = try await CrashReportModel.find(summary.sampleID, on: db)
            rows.append(
                GroupRow(
                    signature: summary.signature,
                    shortSignature: String(summary.signature.prefix(12)),
                    kind: summary.kind,
                    count: summary.count,
                    versions: summary.versions,
                    firstSeen: dayString(summary.firstSeen),
                    lastSeen: dayString(summary.lastSeen),
                    title: sample.map(summary(for:)) ?? summary.signature
                )
            )
        }
        return rows
    }

    private func summary(for model: CrashReportModel) -> String {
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
        default:
            return model.kind
        }
    }

    private func topFrame(_ model: CrashReportModel) -> String? {
        guard
            let tree = CallStackTree(jsonValue: model.callStackTreeValue),
            let frame = tree.attributedCallStack?.flattenedFrames.first,
            let name = frame.binaryName
        else { return nil }
        return name
    }

    private func signalName(_ signal: Int) -> String {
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

    private func crashRow(_ model: CrashReportModel) -> CrashRow {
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

    private func dayString(_ date: Date) -> String {
        date.formatted(Date.ISO8601FormatStyle(dateSeparator: .dash).year().month().day())
    }

    /// Zero-pads day buckets so the 30-day chart shows gaps as gaps.
    private func paddedDays(_ counts: [StatsQueries.DayCount], days: Int) -> [SVGChart.Bar] {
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
}

/// Constant-time string comparison for the dashboard password.
func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
    let lhsBytes = Array(lhs.utf8)
    let rhsBytes = Array(rhs.utf8)
    guard lhsBytes.count == rhsBytes.count else { return false }
    var difference: UInt8 = 0
    for (l, r) in zip(lhsBytes, rhsBytes) {
        difference |= l ^ r
    }
    return difference == 0
}
