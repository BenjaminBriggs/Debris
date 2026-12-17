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
        routes.get("crashes", ":id", "diagnostic.json", use: crashDiagnosticJSON)
    }

    struct KindOption: Codable {
        let value: String
        let label: String
    }

    struct CrashListContext: Codable {
        let crashes: [CrashRow]
        /// Full query strings (leading "?") for the pagination links; empty
        /// string means the link is not shown.
        let newerQuery: String
        let olderQuery: String
        /// Filter options: raw value submitted, display name shown.
        let kinds: [KindOption]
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
        // app; with several apps and no scope, back to the Overview (the app
        // switcher) — two apps at "1.2.0" must never interleave.
        let navApps = try await navAppList(on: req.dashboardDB)
        guard let appID = resolvedAppScope(req, navApps: navApps) else {
            return req.redirect(to: "/dashboard")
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

        // Summary columns only: one row whose jsonb no longer decodes must
        // not 500 the whole list.
        var conditions: [SQLQueryString] = ["cr.app_id = \(bind: appID)"]
        if search.isEmpty == false {
            // The groups that match, then the reports within them that do:
            // reading every report's text took minutes on a big app.
            let signatures = try await StatsQueries.signatures(
                matching: search, appID: appID, on: req.dashboardDB)
            conditions.append(
                signatures.contains("")
                    ? "(cr.signature IS NULL OR cr.signature = ANY(\(bind: signatures)))"
                    : "cr.signature = ANY(\(bind: signatures))")
            conditions.append(StatsQueries.searchClause(
                pattern: StatsQueries.searchPattern(search), table: "cr"))
        }
        if kind.isEmpty == false {
            conditions.append("cr.kind = \(bind: kind)")
        }
        if version.isEmpty == false {
            conditions.append("cr.app_version = \(bind: version)")
        }
        if device.isEmpty == false {
            conditions.append("cr.device_model = \(bind: device)")
        }
        switch channel {
        case .all:
            break
        case .testflight:
            conditions.append("cr.is_testflight_app = TRUE")
        case .production:
            conditions.append("COALESCE(cr.is_testflight_app, FALSE) = FALSE")
        }
        // Row-value comparison against the boundary row's sort key so Postgres
        // seeks the (app_id, received_on, id) index instead of scanning past
        // an OFFSET.
        let page = try await CrashSummaryPage.fetch(
            where: conditions, after: after, before: before,
            size: DashboardController.pageSize, on: req.dashboardDB
        )

        // Values originate from client-submitted appVersion; percent-encode so
        // they can't inject extra query parameters into the pagination links.
        var filterQuery = ""
        if kind.isEmpty == false { filterQuery += "&kind=\(urlEncoded(kind))" }
        if version.isEmpty == false { filterQuery += "&version=\(urlEncoded(version))" }
        if device.isEmpty == false { filterQuery += "&device=\(urlEncoded(device))" }
        if channel != .all { filterQuery += "&channel=\(channel.rawValue)" }
        filterQuery += "&app=\(appID.uuidString)"
        if search.isEmpty == false { filterQuery += "&q=\(urlEncoded(search))" }
        let (newerQuery, olderQuery) = page.links(filterQuery: filterQuery)

        // Filter options and the by-kind chart follow the app scope, so a
        // scoped page never offers another app's versions.
        let versions = try await StatsQueries.countsByVersion(on: req.dashboardDB, appID: appID)
        let devices = try await StatsQueries.countsByDevice(on: req.dashboardDB, appID: appID)
        let byKind = try await StatsQueries.countsByKind(on: req.dashboardDB, appID: appID)

        let context = CrashListContext(
            crashes: page.rows.map(crashRow),
            newerQuery: newerQuery,
            olderQuery: olderQuery,
            kinds: DiagnosticKind.allCases.map { KindOption(value: $0.rawValue, label: $0.displayName) },
            versions: versions.map(\.label),
            devices: devices.map(\.label),
            kindBars: SVGChart.rows(byKind.map {
                .init(
                    label: DiagnosticKind.displayName(for: $0.label), count: $0.count,
                    barClass: "kind-\($0.label)"
                )
            }),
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
        let kindLabel: String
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
        let stackOmitted: Bool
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
            let model = try await CrashReportModel.find(id, on: req.dashboardDB)
        else {
            throw Abort(.notFound)
        }

        let raw = model.diagnosticRaw
        let rawJSON = String(data: try Self.diagnosticJSON(raw), encoding: .utf8) ?? "{}"

        let stacks = try await Self.symbolicatedStacks(
            for: model, cache: req.application.symbolicationCache, on: req.dashboardDB)

        let context = CrashDetailContext(
            id: model.id?.uuidString ?? "",
            kind: model.kind,
            kindLabel: DiagnosticKind.displayName(for: model.kind),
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
            stackOmitted: model.stackOmitted,
            rawJSON: rawJSON,
            activeTab: "crashes",
            navApps: try await navAppList(on: req.dashboardDB),
            selectedAppID: model.$app.id.uuidString,
            email: req.dashboardEmail,
            csrfToken: req.csrfToken()
        )
        return try await req.view.render("crash-detail", context)
    }

    /// Symbol maps loaded per page. A report is attacker-shaped (the public
    /// ingest key can list every UUID from an app's past builds), and each
    /// map can be tens of MB decoded; the first 16 mapped binaries, in
    /// order of appearance with the attributed thread first, cover the
    /// frames anyone reads.
    static let maxMapsPerPage = 16

    /// The crash's diagnostic as a file: the JSON the page shows, for
    /// `debris-symbols symbolicate` on a developer's machine, which names
    /// frames with file and line from the build's dSYMs without uploading
    /// symbols.
    @Sendable
    func crashDiagnosticJSON(_ req: Request) async throws -> Response {
        guard
            let id = req.parameters.get("id", as: UUID.self),
            let model = try await CrashReportModel.find(id, on: req.dashboardDB)
        else {
            throw Abort(.notFound)
        }
        let response = Response(status: .ok, body: .init(data: try Self.diagnosticJSON(model.diagnosticRaw)))
        response.headers.replaceOrAdd(name: .contentType, value: "application/json; charset=utf-8")
        response.headers.replaceOrAdd(
            name: .contentDisposition, value: "attachment; filename=\"crash-\(id.uuidString).json\"")
        return response
    }

    /// The wire diagnostic, pretty-printed with sorted keys.
    static func diagnosticJSON(_ diagnostic: Diagnostic) throws -> Data {
        let encoder = CrashReportCoding.encoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(diagnostic)
    }

    /// One crash's symbolicated stacks plus the binaries worth flagging as
    /// missing a map ("Name (UUID)", sorted). Maps come through the
    /// per-process `SymbolicationCache`.
    static func symbolicatedStacks(
        for model: CrashReportModel, cache: SymbolicationCache, on db: Database
    ) async throws -> SymbolicatedStacks {
        let tree = model.callStackTree
        let appID = model.$app.id
        var ordered: [String] = []
        var seen = Set<String>()
        for thread in [tree.attributedThread].compactMap({ $0 }) + tree.threads {
            for frame in thread.flattenedFrames {
                if let uuid = frame.binaryUUID.flatMap({ UUID(uuidString: $0)?.uuidString }),
                    seen.insert(uuid).inserted
                {
                    ordered.append(uuid)
                }
            }
        }
        guard ordered.isEmpty == false, let sql = db as? SQLDatabase else {
            return SymbolicatedStacks(threads: formatted(tree, model: model, symbolicator: nil), missingSymbols: [])
        }

        struct UUIDRow: Decodable {
            let binaryUUID: String
            enum CodingKeys: String, CodingKey { case binaryUUID = "binary_uuid" }
        }
        let available = Set(try await sql.raw(
            """
            SELECT binary_uuid FROM symbol_maps
            WHERE app_id = \(bind: appID) AND binary_uuid = ANY(\(bind: ordered))
            """
        ).all(decoding: UUIDRow.self).map(\.binaryUUID))
        let toLoad = Array(ordered.filter(available.contains).prefix(maxMapsPerPage))
        let maps = try await cache.maps(appID: appID, binaryUUIDs: toLoad) { uuids in
            try await Symbolicator.loadMaps(appID: appID, binaryUUIDs: uuids, on: db)
        }
        let threads = formatted(tree, model: model, symbolicator: Symbolicator(maps: maps))

        // Only binaries this app uploads maps for (a name it has uploaded
        // under any build) are worth naming as missing — system frameworks
        // nobody can upload would bury the real gaps.
        struct NameRow: Decodable {
            let binaryName: String
            enum CodingKeys: String, CodingKey { case binaryName = "binary_name" }
        }
        let uploadedNames = Set(try await sql.raw(
            "SELECT DISTINCT binary_name FROM symbol_maps WHERE app_id = \(bind: appID)"
        ).all(decoding: NameRow.self).map(\.binaryName))
        let missing = ordered
            .filter { available.contains($0) == false }
            .compactMap { uuid -> String? in
                guard let name = tree.binaryInfo[uuid]?.name, uploadedNames.contains(name) else {
                    return nil
                }
                return "\(name) (\(uuid))"
            }
            .sorted()
        return SymbolicatedStacks(threads: threads, missingSymbols: missing)
    }

    private static func formatted(
        _ tree: CallStackTree, model: CrashReportModel, symbolicator: Symbolicator?
    ) -> [ThreadContext] {
        CallStackFormatter.threads(
            from: tree,
            allReturnAddresses: model.kind == DiagnosticKind.nonFatal.rawValue,
            symbolicate: { symbolicator?.symbol(binaryUUID: $0, offset: $1) }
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
    }
}
