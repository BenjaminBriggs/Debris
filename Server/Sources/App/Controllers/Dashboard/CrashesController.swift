import DebrisModels
import Fluent
import FluentSQL
import SQLKit
import Vapor

/// The crashes list (keyset-paginated, filterable) and the crash detail page.
struct CrashesController: RouteCollection, DashboardHelpers {
    func boot(routes: RoutesBuilder) throws {
        routes.get("crashes", use: crashes)
        routes.get("crashes", ":id", use: crashDetail)
    }

    struct CrashListContext: Codable {
        let crashes: [CrashRow]
        /// Full query strings (leading "?") for the pagination links; empty
        /// string means the link is not shown.
        let newerQuery: String
        let olderQuery: String
        let kinds: [String]
        let versions: [String]
        let devices: [String]
        let kindBars: String
        let selectedKind: String
        let selectedVersion: String
        let selectedDevice: String
        let selectedChannel: String
        let searchQuery: String
        let activeTab: String
        let navApps: [NavApp]
        let selectedAppID: String
        let email: String
        let csrfToken: String
    }

    @Sendable
    func crashes(_ req: Request) async throws -> Response {
        // A single-app screen: the explicit ?app=, or the only registered
        // app; with several apps and no scope, pick one — two apps at
        // "1.2.0" must never interleave.
        let navApps = try await navAppList(on: req.db)
        guard let appID = resolvedAppScope(req, navApps: navApps) else {
            return try await appPicker(
                req, activeTab: "crashes", heading: "Crashes", navApps: navApps
            ) { "/dashboard/crashes?app=\($0.id)" }
        }

        // Keyset pagination on (received_on, id): `after` pages toward older
        // rows, `before` back toward newer ones. `after` wins if both appear.
        let after = CrashCursor(try? req.query.get(String.self, at: "after"))
        let before = after == nil
            ? CrashCursor(try? req.query.get(String.self, at: "before")) : nil
        let kind = (try? req.query.get(String.self, at: "kind")) ?? ""
        let version = (try? req.query.get(String.self, at: "version")) ?? ""
        let device = (try? req.query.get(String.self, at: "device")) ?? ""
        let channelParam = (try? req.query.get(String.self, at: "channel")) ?? ""
        let channel = ChannelFilter(rawValue: channelParam) ?? .all
        // Free-text search (?q=) over termination reasons, exception names,
        // non-fatal messages/keys, and stack binary names.
        let search = ((try? req.query.get(String.self, at: "q")) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        var query = CrashReportModel.query(on: req.db)
            .filter(\.$app.$id == appID)
        if search.isEmpty == false {
            let clause = StatsQueries.searchClause(
                pattern: StatsQueries.searchPattern(search))
            query = query.filter(.sql(embed: "\(clause)"))
        }
        if kind.isEmpty == false {
            query = query.filter(\.$kind == kind)
        }
        if version.isEmpty == false {
            query = query.filter(\.$appVersion == version)
        }
        if device.isEmpty == false {
            query = query.filter(\.$deviceModel == device)
        }
        switch channel {
        case .all:
            break
        case .testflight:
            query = query.filter(\.$isTestFlightApp == true)
        case .production:
            query = query.group(.or) { group in
                group.filter(\.$isTestFlightApp == false)
                group.filter(\.$isTestFlightApp == nil)
            }
        }
        // Row-value comparison against the boundary row's sort key so Postgres
        // seeks the (received_on, id) index instead of scanning past an
        // OFFSET. The `before` branch fetches in reverse order (rows nearest
        // the cursor first) and is flipped back for display below.
        if let after {
            query = query
                .filter(.sql(embed: "(received_on, id) < (\(bind: after.receivedOn), \(bind: after.id))"))
                .sort(\.$receivedOn, .descending).sort(\.$id, .descending)
        } else if let before {
            query = query
                .filter(.sql(embed: "(received_on, id) > (\(bind: before.receivedOn), \(bind: before.id))"))
                .sort(\.$receivedOn, .ascending).sort(\.$id, .ascending)
        } else {
            query = query.sort(\.$receivedOn, .descending).sort(\.$id, .descending)
        }
        let fetched = try await query.range(0..<(DashboardController.pageSize + 1)).all()
        let hasMore = fetched.count > DashboardController.pageSize
        var models = Array(fetched.prefix(DashboardController.pageSize))
        if before != nil { models.reverse() }

        // Whether pages exist beyond each edge of this one. A `before` page
        // always has an older side: the cursor row itself is on it.
        let hasOlder = before != nil ? true : hasMore
        let hasNewer = before != nil ? hasMore : after != nil

        // Values originate from client-submitted appVersion; percent-encode so
        // they can't inject extra query parameters into the pagination links.
        var filterQuery = ""
        if kind.isEmpty == false { filterQuery += "&kind=\(urlEncoded(kind))" }
        if version.isEmpty == false { filterQuery += "&version=\(urlEncoded(version))" }
        if device.isEmpty == false { filterQuery += "&device=\(urlEncoded(device))" }
        if channel != .all { filterQuery += "&channel=\(channel.rawValue)" }
        filterQuery += "&app=\(appID.uuidString)"
        if search.isEmpty == false { filterQuery += "&q=\(urlEncoded(search))" }

        func cursorQuery(_ direction: String, _ model: CrashReportModel?) -> String {
            guard let model, let id = model.id else { return "" }
            let cursor = CrashCursor(receivedOn: model.receivedOn, id: id)
            return "?\(direction)=\(cursor.encoded)\(filterQuery)"
        }
        let newerQuery = hasNewer ? cursorQuery("before", models.first) : ""
        let olderQuery = hasOlder ? cursorQuery("after", models.last) : ""

        // Filter options and the by-kind chart follow the app scope, so a
        // scoped page never offers another app's versions.
        let versions = try await StatsQueries.countsByColumn(
            on: req.db, column: "app_version", appID: appID)
        let devices = try await StatsQueries.countsByColumn(
            on: req.db, column: "device_model", appID: appID)
        let byKind = try await StatsQueries.countsByKind(on: req.db, appID: appID)

        let context = CrashListContext(
            crashes: models.map(crashRow),
            newerQuery: newerQuery,
            olderQuery: olderQuery,
            kinds: DiagnosticKind.allCases.map(\.rawValue),
            versions: versions.map(\.label),
            devices: devices.map(\.label),
            kindBars: SVGChart.rows(byKind.map { .init(label: $0.label, count: $0.count) }),
            selectedKind: kind,
            selectedVersion: version,
            selectedDevice: device,
            selectedChannel: channel.rawValue,
            searchQuery: search,
            activeTab: "crashes",
            navApps: navApps,
            selectedAppID: appID.uuidString,
            email: req.dashboardEmail,
            csrfToken: req.csrfToken()
        )
        // Explicitly typed and hand-built Response: the async vs
        // EventLoopFuture render()/encodeResponse() overloads resolve
        // differently across toolchains (see authMessage) — Linux 6.1
        // picks the future variants.
        let rendered: EventLoopFuture<View> = req.view.render("crashes", context)
        let view = try await rendered.get()
        let response = Response(status: .ok, body: .init(buffer: view.data))
        response.headers.contentType = .html
        return response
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
        let symbol: String
    }

    struct BreadcrumbContext: Codable {
        /// Humanized offset from session start ("1h 2m 3s", not "+3712.4s").
        let offset: String
        /// Gap since the previous crumb ("+12s"); empty on the first.
        let delta: String
        /// The last crumb before termination — visually emphasized.
        let isLast: Bool
        let message: String
    }

    /// "1h 2m 3s" pacing for session offsets; sub-10s keeps one decimal so
    /// rapid-fire early crumbs stay distinguishable.
    static func breadcrumbDuration(_ seconds: Double) -> String {
        if seconds < 10 { return String(format: "%.1fs", seconds) }
        let total = Int(seconds.rounded())
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 { return "\(hours)h \(minutes)m \(secs)s" }
        if minutes > 0 { return "\(minutes)m \(secs)s" }
        return "\(secs)s"
    }

    /// Offsets stay session-relative (the wall-clock prohibition is
    /// untouched) — this is pure display formatting plus pacing deltas.
    static func breadcrumbContexts(_ crumbs: [Breadcrumb]) -> [BreadcrumbContext] {
        crumbs.enumerated().map { index, crumb in
            BreadcrumbContext(
                offset: breadcrumbDuration(crumb.sessionOffsetSeconds),
                delta: index == 0
                    ? ""
                    : "+" + breadcrumbDuration(
                        max(crumb.sessionOffsetSeconds - crumbs[index - 1].sessionOffsetSeconds, 0)),
                isLast: index == crumbs.count - 1,
                message: crumb.message
            )
        }
    }

    struct ContextPair: Codable {
        let key: String
        let value: String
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
        let terminationCategory: String
        // Structured exception rows (empty string = not applicable to this
        // kind): previously these surfaced only via the one-line summary or
        // the collapsed raw-JSON block.
        let signal: String
        let exceptionType: String
        let exceptionCode: String
        let objcExceptionName: String
        let objcExceptionClass: String
        let hangDuration: String
        let launchDuration: String
        let platform: String
        let isTestFlightApp: Bool
        let lowPowerModeEnabled: Bool
        let virtualMemoryRegionInfo: String
        let threads: [ThreadContext]
        let breadcrumbs: [BreadcrumbContext]
        /// Developer-set non-fatal context pairs, key-sorted; empty for
        /// MetricKit kinds.
        let eventContext: [ContextPair]
        /// "Name (UUID)" for each of this crash's binaries with no uploaded
        /// symbol map — names WHICH build artifacts are missing instead of a
        /// generic "upload symbol maps" hint.
        let missingSymbols: [String]
        let buildLabel: String
        let rawJSON: String
        let activeTab: String
        let navApps: [NavApp]
        let selectedAppID: String
        let email: String
        let csrfToken: String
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

        // Cached symbolication: computed once per crash, invalidated by any
        // symbol upload (or the TTL). See Self.symbolicatedStacks.
        let stacks = try await req.application.symbolicationCache.stacks(for: id) {
            try await Self.symbolicatedStacks(for: model, on: req.db)
        }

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
            terminationCategory: model.terminationCategory ?? "",
            signal: model.signal.map { "\(signalName($0)) (\($0))" } ?? "",
            exceptionType: raw.exceptionType.map(String.init) ?? "",
            exceptionCode: raw.exceptionCode.map { String(format: "0x%llX", $0) } ?? "",
            objcExceptionName: raw.objcExceptionName ?? "",
            objcExceptionClass: raw.objcExceptionClassName ?? "",
            hangDuration: raw.hangDurationSeconds.map { String(format: "%.1fs", $0) } ?? "",
            launchDuration: raw.launchDurationSeconds.map { String(format: "%.1fs", $0) } ?? "",
            platform: model.platform ?? "",
            isTestFlightApp: model.isTestFlightApp ?? false,
            lowPowerModeEnabled: model.lowPowerModeEnabled ?? false,
            virtualMemoryRegionInfo: raw.virtualMemoryRegionInfo ?? "",
            threads: stacks.threads,
            breadcrumbs: Self.breadcrumbContexts(model.breadcrumbs ?? []),
            eventContext: (raw.nonFatalContext ?? [:])
                .sorted { $0.key < $1.key }
                .map { ContextPair(key: $0.key, value: $0.value) },
            missingSymbols: stacks.missingSymbols,
            buildLabel: "\(model.appVersion) (\(model.buildNumber))",
            rawJSON: rawJSON,
            activeTab: "crashes",
            navApps: try await navAppList(on: req.db),
            selectedAppID: model.$app.id.uuidString,
            email: req.dashboardEmail,
            csrfToken: req.csrfToken()
        )
        return try await req.view.render("crash-detail", context)
    }

    /// One crash's lazily loaded, symbolicated stacks plus its unmapped
    /// binaries ("Name (UUID)", sorted) — the cacheable unit shared with
    /// the group page's sample stack.
    static func symbolicatedStacks(
        for model: CrashReportModel, on db: Database
    ) async throws -> SymbolicatedStacks {
        let binaryUUIDs = Set(
            model.callStackTree.threads
                .flatMap { $0.flattenedFrames.compactMap(\.binaryUUID) }
        )
        let symbolicator = try await Symbolicator.load(
            appID: model.$app.id, binaryUUIDs: binaryUUIDs, on: db
        )
        let threads = CallStackFormatter.threads(
            from: model.callStackTree,
            symbolicate: symbolicator.symbol(binaryUUID:offset:)
        ).map { thread in
            ThreadContext(
                title: thread.title,
                attributed: thread.attributed,
                frames: thread.frames.map {
                    FrameContext(
                        indent: min($0.depth, 40) * 12,
                        text: $0.text,
                        binaryUUID: $0.binaryUUID,
                        symbol: $0.symbol
                    )
                }
            )
        }
        let missing = binaryUUIDs
            .filter { symbolicator.hasMap(binaryUUID: $0) == false }
            .map { uuid in
                "\(model.callStackTree.binaryInfo[uuid]?.name ?? "unknown binary") (\(uuid))"
            }
            .sorted()
        return SymbolicatedStacks(threads: threads, missingSymbols: missing)
    }
}
