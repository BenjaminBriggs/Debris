import DebrisModels
import Fluent
import FluentPostgresDriver
import SQLKit
import Vapor

struct IngestController: RouteCollection {
    static let maxReportsPerBatch = 50
    static let maxDiagnosticsPerReport = 100
    static let maxBreadcrumbsPerDiagnostic = 100
    static let maxBreadcrumbMessageLength = 500
    static let maxNonFatalMessageLength = 500
    static let maxNonFatalKeyLength = 200
    static let maxNonFatalContextPairs = 20
    static let maxNonFatalContextKeyLength = 64
    static let maxNonFatalContextValueLength = 200

    func boot(routes: RoutesBuilder) throws {
        let api = routes.grouped("api", "v1")
        // Liveness: the process answers. Readiness: the process can serve —
        // a dead DB pool must fail load-balancer checks instead of letting
        // every real request 500.
        api.get("health") { _ in ["status": "ok"] }
        api.get("ready") { req async throws -> [String: String] in
            guard let sql = req.db as? SQLDatabase else {
                throw Abort(.serviceUnavailable, reason: "No SQL database")
            }
            struct One: Decodable {
                let one: Int
            }
            do {
                _ = try await sql.raw("SELECT 1 AS one").first(decoding: One.self)
            } catch {
                throw Abort(.serviceUnavailable, reason: "Database unreachable")
            }
            return ["status": "ready"]
        }
        api.grouped(APIKeyAuthenticator()).post("reports", use: ingest)
    }

    struct IngestResponse: Content {
        let accepted: Int
        let duplicates: Int
    }

    @Sendable
    func ingest(_ req: Request) async throws -> Response {
        guard let app = req.authenticatedApp else {
            throw Abort(.unauthorized)
        }

        var body = req.body.data ?? ByteBuffer()
        let data = body.readData(length: body.readableBytes) ?? Data()

        // Probe the schema version before the full decode. Old wire formats
        // (e.g. v1's raw MetricKit callStackTree) do not decode as the current
        // CrashReportSubmission, so checking the version afterwards would turn
        // every outdated-client submission into a generic 400. The probe keeps
        // the contract: any recognizable-but-unsupported version is a 422.
        struct SchemaVersionProbe: Decodable {
            let schemaVersion: Int
        }
        let probe: SchemaVersionProbe
        do {
            probe = try CrashReportCoding.decoder().decode(SchemaVersionProbe.self, from: data)
        } catch {
            throw Abort(
                .badRequest,
                reason: "Body is not a valid CrashReportSubmission"
            )
        }
        guard probe.schemaVersion == CrashReportSchema.current else {
            // The SDK deletes reports on 422, so count the rejection first —
            // it is the only trace an outdated fleet leaves (see the
            // dashboard's wire-schema warning on the Apps page).
            await SchemaRejections.record(
                on: req.db, appID: app.id, schemaVersion: probe.schemaVersion)
            throw Abort(
                .unprocessableEntity,
                reason: "Unsupported schemaVersion \(probe.schemaVersion)"
            )
        }

        let submission: CrashReportSubmission
        do {
            submission = try CrashReportCoding.decoder().decode(CrashReportSubmission.self, from: data)
        } catch {
            throw Abort(
                .badRequest,
                reason: "Body is not a valid CrashReportSubmission"
            )
        }
        guard submission.reports.isEmpty == false else {
            throw Abort(
                .unprocessableEntity,
                reason: "Empty batch"
            )
        }
        guard submission.reports.count <= Self.maxReportsPerBatch else {
            throw Abort(
                .unprocessableEntity,
                reason: "Batch exceeds \(Self.maxReportsPerBatch) reports"
            )
        }
        guard IngestGuards.containsNUL(data) == false else {
            throw Abort(
                .unprocessableEntity,
                reason: "Strings must not contain U+0000"
            )
        }
        guard submission.reports.allSatisfy({ $0.diagnostics.count <= Self.maxDiagnosticsPerReport }) else {
            throw Abort(
                .unprocessableEntity,
                reason: "Report exceeds \(Self.maxDiagnosticsPerReport) diagnostics"
            )
        }
        guard submission.reports.allSatisfy(Self.breadcrumbsWithinLimits) else {
            throw Abort(
                .unprocessableEntity,
                reason: "Diagnostic exceeds \(Self.maxBreadcrumbsPerDiagnostic) breadcrumbs "
                    + "or \(Self.maxBreadcrumbMessageLength) chars per message"
            )
        }
        guard submission.reports.allSatisfy(Self.nonFatalsWithinLimits) else {
            throw Abort(
                .unprocessableEntity,
                reason: "Non-fatal diagnostics need a message ≤ \(Self.maxNonFatalMessageLength) "
                    + "chars (key ≤ \(Self.maxNonFatalKeyLength), context ≤ "
                    + "\(Self.maxNonFatalContextPairs) pairs)"
            )
        }
        // Shared with the SDK, which trims every tree to these limits before
        // queueing: only a hostile or broken client sends one over them.
        guard submission.reports.allSatisfy({ report in
            report.diagnostics.allSatisfy { $0.callStackTree.exceedsLimits == false }
        }) else {
            throw Abort(
                .unprocessableEntity,
                reason: "Call stack exceeds \(CallStackTree.Limits.maxThreads) threads, "
                    + "\(CallStackTree.Limits.maxFrames) frames, depth \(CallStackTree.Limits.maxDepth) "
                    + "or \(CallStackTree.Limits.maxBinaries) binaries"
            )
        }
        guard submission.reports.allSatisfy(WireLimits.tokensClean) else {
            throw Abort(
                .unprocessableEntity,
                reason: "A version, OS, device, platform or exception string contains a control character"
            )
        }
        guard submission.reports.allSatisfy(WireLimits.withinLimits) else {
            throw Abort(
                .unprocessableEntity,
                reason: "A version, OS, device, platform or exception string exceeds its length limit"
            )
        }
        // Counts weight by 1/sampleRate: 0 divides by zero and a tiny rate
        // overflows the aggregates on every dashboard page.
        guard submission.reports.allSatisfy({ Self.sampleRateValid($0.sampleRate) }) else {
            throw Abort(
                .unprocessableEntity,
                reason: "sampleRate must be in \(SampleRateLimits.range)"
            )
        }
        // The key only permits submitting reports for its own bundle ID.
        guard submission.reports.allSatisfy({ $0.appBundleID == app.bundleID }) else {
            throw Abort(
                .forbidden,
                reason: "Bundle ID does not match API key"
            )
        }

        let rows = try submission.reports.flatMap { report in
            try report.diagnostics.enumerated().map { index, diagnostic in
                try Self.prepare(CrashReportModel(
                    report: report,
                    diagnostic: diagnostic,
                    index: index,
                    appID: app.id
                ))
            }
        }
        guard let sql = req.db as? SQLDatabase else {
            throw Abort(.internalServerError)
        }

        // Retries are free: only rows not already stored count against the
        // budget, and an exhausted budget is refused here, before any insert.
        let fresh = try await Self.unstored(rows, appID: app.id, on: sql)
        try await IngestQuota.precheck(
            rows: fresh.count, bytes: fresh.reduce(0) { $0 + $1.bytes }, appID: app.id, on: sql)

        // Transactional multi-row inserts. `ON CONFLICT DO NOTHING` keeps a
        // racing retry idempotent without aborting the transaction the way a
        // caught constraint violation would; RETURNING id says which rows
        // were actually new, so duplicates = total − accepted. Chunked because
        // the Postgres wire protocol caps one statement at 65,535 bind
        // parameters — a full batch can carry more rows than that allows.
        let accepted = try await IngestGuards.rejectingDataExceptions { try await req.db.transaction { database in
            guard let sql = database as? SQLDatabase else {
                throw Abort(.internalServerError)
            }
            var inserted = Set<UUID>()
            for start in stride(from: 0, to: fresh.count, by: Self.insertChunkRows) {
                let chunk = fresh[start..<min(start + Self.insertChunkRows, fresh.count)]
                var insert = sql.insert(into: "crash_reports").columns(Self.insertColumns)
                for row in chunk {
                    insert = insert.values(row.values)
                }
                let ids = try await insert
                    .ignoringConflicts(with: ["app_id", "client_report_id", "diagnostic_index"])
                    .returning("id")
                    .all()
                    .map { try $0.decode(column: "id", as: UUID.self) }
                inserted.formUnion(ids)
            }
            try await Self.flipRegressions(sql: sql, appID: app.id, models: rows.map(\.model))
            // Settled last, so the per-app quota row lock is held only for
            // the commit; over budget rolls the whole batch back with a 429
            // the SDK treats as transient.
            try await IngestQuota.charge(
                rows: inserted.count,
                bytes: fresh.filter { inserted.contains($0.id) }.reduce(0) { $0 + $1.bytes },
                appID: app.id, on: sql
            )
            return inserted.count
        } }
        let duplicates = rows.count - accepted

        let response = Response(status: .accepted)
        try response.content.encode(
            IngestResponse(
                accepted: accepted,
                duplicates: duplicates
            )
        )
        return response
    }

    /// The rows not yet stored for this app — what a batch would newly add.
    static func unstored(_ rows: [PreparedRow], appID: UUID, on sql: SQLDatabase) async throws -> [PreparedRow] {
        guard rows.isEmpty == false else { return [] }
        struct Key: Decodable, Hashable {
            let clientReportID: UUID
            let diagnosticIndex: Int

            enum CodingKeys: String, CodingKey {
                case clientReportID = "client_report_id"
                case diagnosticIndex = "diagnostic_index"
            }
        }
        let reportIDs = Array(Set(rows.map(\.model.clientReportID)))
        let stored = Set(try await sql.raw(
            """
            SELECT client_report_id, diagnostic_index FROM crash_reports
            WHERE app_id = \(bind: appID) AND client_report_id = ANY(\(bind: reportIDs))
            """
        ).all(decoding: Key.self))
        return rows.filter {
            stored.contains(Key(clientReportID: $0.model.clientReportID, diagnosticIndex: $0.model.diagnosticIndex)) == false
        }
    }

    // MARK: - Regression detection

    /// Flips `resolved` group states back to `regressed` when the batch
    /// contains a report whose version is strictly newer than the version the
    /// group was resolved in. Runs inside the ingest transaction, before the
    /// quota charge takes its row lock, and adds at most two queries per
    /// batch: one batched lookup, one batched update.
    /// Duplicate reports participate harmlessly — a retried batch either finds
    /// the state already regressed or the version not newer.
    static func flipRegressions(
        sql: SQLDatabase, appID: UUID?, models: [CrashReportModel]
    ) async throws {
        guard let appID else { return }
        let signatures = Set(models.compactMap(\.signature))
        guard signatures.isEmpty == false else { return }

        struct ResolvedRow: Codable {
            let signature: String
            let resolvedInAppVersion: String?

            enum CodingKeys: String, CodingKey {
                case signature
                case resolvedInAppVersion = "resolved_in_app_version"
            }
        }
        let resolved = try await sql.raw(
            """
            SELECT signature, resolved_in_app_version
            FROM group_states
            WHERE app_id = \(bind: appID) AND state = 'resolved'
              AND signature IN (\(binds: Array(signatures)))
            """
        ).all(decoding: ResolvedRow.self)

        var flipped: [String] = []
        for row in resolved {
            // Resolved without a version means resolved for good: no later
            // version can flip it back to regressed.
            guard let resolvedIn = row.resolvedInAppVersion else { continue }
            let incoming = models
                .filter { $0.signature == row.signature }
                .map(\.appVersion)
            
            guard let maxIncoming = incoming.max(by: {
                AppVersion.compare($0, $1) == .orderedAscending
            }) else { continue }
            
            if AppVersion.isNewer(maxIncoming, than: resolvedIn) {
                flipped.append(row.signature)
            }
        }
        guard flipped.isEmpty == false else { return }

        try await sql.raw(
            """
            UPDATE group_states
            SET state = 'regressed', updated_on = CURRENT_DATE
            WHERE app_id = \(bind: appID) AND state = 'resolved'
              AND signature IN (\(binds: flipped))
            """
        ).run()
    }

    // MARK: - Validation

    private static func breadcrumbsWithinLimits(_ report: CrashReport) -> Bool {
        report.diagnostics.allSatisfy { diagnostic in
            guard let crumbs = diagnostic.breadcrumbs else { return true }
            return crumbs.count <= maxBreadcrumbsPerDiagnostic
                && crumbs.allSatisfy { WireLimits.fits($0.message, maxBreadcrumbMessageLength) }
        }
    }

    /// Non-fatal messages/keys/context are developer-set (like breadcrumbs),
    /// so their sizes are capped here rather than trusted; a non-fatal
    /// without a message has no identity and is rejected.
    private static func nonFatalsWithinLimits(_ report: CrashReport) -> Bool {
        report.diagnostics.allSatisfy { diagnostic in
            guard diagnostic.kind == .nonFatal else { return true }
            guard let message = diagnostic.nonFatalMessage, message.isEmpty == false else {
                return false
            }
            let context = diagnostic.nonFatalContext ?? [:]
            return WireLimits.fits(message, maxNonFatalMessageLength)
                && WireLimits.fits(diagnostic.nonFatalKey, maxNonFatalKeyLength)
                && context.count <= maxNonFatalContextPairs
                && context.allSatisfy {
                    WireLimits.fits($0.key, maxNonFatalContextKeyLength)
                        && WireLimits.fits($0.value, maxNonFatalContextValueLength)
                }
        }
    }

    /// Absent = unsampled. Shared with /metrics; NaN fails `contains`.
    static func sampleRateValid(_ rate: Double?) -> Bool {
        guard let rate else { return true }
        return SampleRateLimits.range.contains(rate)
    }

    // MARK: - Raw insert

    static let insertColumns = [
        "id", "client_report_id", "diagnostic_index", "app_id", "kind",
        "app_version", "build_number", "os_version", "device_model",
        "signal", "exception_type", "exception_code", "termination_reason",
        "hang_duration_s", "signature", "window_start", "window_end", "received_on",
        "diagnostic_raw", "breadcrumbs",
        "termination_category", "is_testflight_app", "platform", "low_power_mode",
        "install_token", "sample_rate",
    ]

    /// Rows per INSERT statement. Each row binds at most one parameter per
    /// column, and one Postgres Bind message carries at most 65,535 parameters
    /// (a UInt16 count on the wire — exceeding it traps inside PostgresNIO).
    static let insertChunkRows = 65_535 / insertColumns.count

    /// One row ready to insert: its bind values, its id (to match RETURNING),
    /// and the bytes it stores — the diagnostic (stack included) and
    /// breadcrumb JSON, which is what the daily byte quota charges.
    struct PreparedRow {
        let id: UUID
        let model: CrashReportModel
        let values: [any SQLExpression]
        let bytes: Int
    }

    static func insertRow(for model: CrashReportModel) throws -> [any SQLExpression] {
        try prepare(model).values
    }

    static func prepare(_ model: CrashReportModel) throws -> PreparedRow {
        let encoder = JSONEncoder()
        func json(_ value: some Encodable) throws -> String {
            String(decoding: try encoder.encode(value), as: UTF8.self)
        }
        func optional(_ value: (any Encodable & Sendable)?) -> any SQLExpression {
            value.map { SQLBind($0) } ?? SQLLiteral.null
        }
        let id = UUID()
        let diagnosticJSON = try json(model.diagnosticRaw)
        let breadcrumbsJSON = try model.breadcrumbs.map { try json($0) }
        let breadcrumbs: any SQLExpression = breadcrumbsJSON.map { SQLJSONB(json: $0) } ?? SQLLiteral.null

        let values: [any SQLExpression] = [
            SQLBind(id),
            SQLBind(model.clientReportID),
            SQLBind(model.diagnosticIndex),
            SQLBind(model.$app.id),
            SQLBind(model.kind),
            SQLBind(model.appVersion),
            SQLBind(model.buildNumber),
            SQLBind(model.osVersion),
            SQLBind(model.deviceModel),
            optional(model.signal),
            optional(model.exceptionType),
            optional(model.exceptionCode),
            optional(model.terminationReason),
            optional(model.hangDurationSeconds),
            optional(model.signature),
            SQLBind(model.windowStart),
            SQLBind(model.windowEnd),
            SQLBind(model.receivedOn),
            SQLJSONB(json: diagnosticJSON),
            breadcrumbs,
            optional(model.terminationCategory),
            optional(model.isTestFlightApp),
            optional(model.platform),
            optional(model.lowPowerModeEnabled),
            optional(model.installToken),
            optional(model.sampleRate),
        ]
        let bytes = diagnosticJSON.utf8.count + (breadcrumbsJSON?.utf8.count ?? 0)
        return PreparedRow(id: id, model: model, values: values, bytes: bytes)
    }
}
