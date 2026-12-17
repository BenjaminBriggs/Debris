import DebrisModels
import Fluent
import FluentPostgresDriver
import SQLKit
import Vapor

/// `POST /api/v1/metrics` — daily performance/stability metric ingestion
/// (roadmap #2). The contract mirrors `/api/v1/reports`: `X-API-Key` auth,
/// schema-version probe first, idempotent multi-row insert keyed on the
/// client-generated `reportID`, `202 {accepted, duplicates}`.
struct MetricsController: RouteCollection {
    static let maxReportsPerBatch = 50
    static let maxHistogramBuckets = 100
    static let maxMetalFrameRateEntries = 16
    static let maxLayerNameLength = 128
    /// Per-report cap on every count-valued field. MetricKit counts are daily
    /// per-device tallies, so 100M is absurdly generous — but the key ships in
    /// the app bundle, so a hostile client can send arbitrary Int64s. Negative
    /// counts corrupt the crash-free rate and merged histograms; huge ones
    /// overflow SQL-side aggregation.
    static let maxCountValue = 100_000_000

    let gate: IngestGate
    var storedShare = IngestThinning.metricsRate()

    func boot(routes: RoutesBuilder) throws {
        let api = routes.grouped("api", "v1")
        api.grouped(APIKeyAuthenticator(gate: gate)).post("metrics", use: ingest)
    }

    struct IngestResponse: Content {
        let accepted: Int
        let duplicates: Int
    }

    @Sendable
    func ingest(_ req: Request) async throws -> Response {
        try await gate.run { try await store(req) }
    }

    private func store(_ req: Request) async throws -> Response {
        guard let app = req.authenticatedApp else {
            throw Abort(.unauthorized)
        }

        var body = req.body.data ?? ByteBuffer()
        let data = body.readData(length: body.readableBytes) ?? Data()

        // Probe-first pattern (see IngestController): a
        // recognizable-but-unsupported schema version answers 422 even when
        // the rest of the body cannot decode under the current types.
        struct SchemaVersionProbe: Decodable {
            let schemaVersion: Int
        }
        let probe: SchemaVersionProbe
        do {
            probe = try CrashReportCoding.decoder().decode(SchemaVersionProbe.self, from: data)
        } catch {
            throw Abort(
                .badRequest,
                reason: "Body is not a valid MetricsSubmission"
            )
        }
        guard probe.schemaVersion == CrashReportSchema.current else {
            // Counted so the dashboard can attribute the traffic decay of an
            // outdated fleet (see IngestController for the full rationale).
            await SchemaRejections.record(
                on: req.db, appID: app.id, schemaVersion: probe.schemaVersion)
            throw Abort(
                .unprocessableEntity,
                reason: "Unsupported schemaVersion \(probe.schemaVersion)"
            )
        }

        let submission: MetricsSubmission
        do {
            submission = try CrashReportCoding.decoder().decode(MetricsSubmission.self, from: data)
        } catch {
            throw Abort(
                .badRequest,
                reason: "Body is not a valid MetricsSubmission"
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
        guard submission.reports.allSatisfy(Self.histogramsWithinLimits) else {
            throw Abort(
                .unprocessableEntity,
                reason: "Histogram exceeds \(Self.maxHistogramBuckets) buckets"
            )
        }
        guard submission.reports.allSatisfy(Self.metalFrameRateWithinLimits) else {
            throw Abort(
                .unprocessableEntity,
                reason: "metalFrameRate exceeds \(Self.maxMetalFrameRateEntries) entries "
                    + "or \(Self.maxLayerNameLength) chars per layer name"
            )
        }
        guard submission.reports.allSatisfy(Self.countsWithinLimits) else {
            throw Abort(
                .unprocessableEntity,
                reason: "Count outside 0...\(Self.maxCountValue)"
            )
        }
        guard submission.reports.allSatisfy(WireLimits.tokensClean) else {
            throw Abort(
                .unprocessableEntity,
                reason: "A version, OS, device or platform string contains a control character"
            )
        }
        guard submission.reports.allSatisfy(WireLimits.withinLimits) else {
            throw Abort(
                .unprocessableEntity,
                reason: "A version, OS, device or platform string exceeds its length limit"
            )
        }
        // Same weighting as /reports: an unvalidated 0 here made every
        // session aggregate divide by zero and 500 the overview for 30 days.
        guard submission.reports.allSatisfy({ IngestController.sampleRateValid($0.sampleRate) }) else {
            throw Abort(
                .unprocessableEntity,
                reason: "sampleRate must be in \(SampleRateLimits.range)"
            )
        }
        // The key only permits submitting reports for its own bundle ID. A nil
        // bundle ID (nil metric environment) is accepted and attributed to the
        // key's app — the key already identifies it.
        guard submission.reports.allSatisfy({ $0.appBundleID == nil || $0.appBundleID == app.bundleID }) else {
            throw Abort(
                .forbidden,
                reason: "Bundle ID does not match API key"
            )
        }

        let kept = submission.reports.compactMap { report -> MetricsReport? in
            guard case .keep(let rate) = IngestThinning.verdict(
                clientRate: report.sampleRate, token: report.installToken,
                reportID: report.reportID, serverRate: storedShare
            ) else { return nil }
            var report = report
            report.sampleRate = rate
            return report
        }
        let rows = try kept.map {
            try Self.prepare(MetricsReportModel(report: $0, appID: app.id))
        }
        guard let sql = req.db as? SQLDatabase else {
            throw Abort(.internalServerError)
        }

        // Same budget and two-step charge as /reports (see IngestQuota):
        // stored rows are retries and free; an exhausted budget is refused
        // before the insert.
        struct Stored: Decodable {
            let clientReportID: UUID

            enum CodingKeys: String, CodingKey {
                case clientReportID = "client_report_id"
            }
        }
        let stored = Set(try await sql.raw(
            """
            SELECT client_report_id FROM metrics_reports
            WHERE app_id = \(bind: app.id)
              AND client_report_id = ANY(\(bind: rows.map(\.model.clientReportID)))
            """
        ).all(decoding: Stored.self).map(\.clientReportID))
        let fresh = rows.filter { stored.contains($0.model.clientReportID) == false }
        try await IngestQuota.precheck(
            rows: fresh.count, bytes: fresh.reduce(0) { $0 + $1.bytes }, appID: app.id, on: sql)

        // Transactional multi-row insert with ON CONFLICT DO NOTHING —
        // identical idempotency contract to /api/v1/reports; chunked by the
        // 65,535-bind Postgres statement limit (see IngestController).
        let accepted = try await IngestGuards.rejectingDataExceptions { try await req.db.transaction { database in
            guard let sql = database as? SQLDatabase else {
                throw Abort(.internalServerError)
            }
            var inserted = Set<UUID>()
            for start in stride(from: 0, to: fresh.count, by: Self.insertChunkRows) {
                let chunk = fresh[start..<min(start + Self.insertChunkRows, fresh.count)]
                var insert = sql.insert(into: "metrics_reports").columns(Self.insertColumns)
                for row in chunk {
                    insert = insert.values(row.values)
                }
                let ids = try await insert
                    .ignoringConflicts(with: ["app_id", "client_report_id"])
                    .returning("id")
                    .all()
                    .map { try $0.decode(column: "id", as: UUID.self) }
                inserted.formUnion(ids)
            }
            try await IngestQuota.charge(
                rows: inserted.count,
                bytes: fresh.filter { inserted.contains($0.id) }.reduce(0) { $0 + $1.bytes },
                appID: app.id, on: sql
            )
            return inserted.count
        } }
        let duplicates = rows.count - accepted
        let thinned = submission.reports.count - rows.count

        let response = Response(status: .accepted)
        try response.content.encode(
            IngestResponse(
                accepted: accepted + thinned,
                duplicates: duplicates
            )
        )
        return response
    }

    // MARK: - Validation

    private static func histogramsWithinLimits(_ report: MetricsReport) -> Bool {
        let histograms = [
            report.metrics.hangTime,
            report.metrics.applicationResumeTime,
            report.metrics.timeToFirstDraw,
            report.metrics.optimizedTimeToFirstDraw,
            report.metrics.extendedLaunch,
        ]
        return histograms.allSatisfy { ($0?.buckets.count ?? 0) <= maxHistogramBuckets }
    }

    private static func metalFrameRateWithinLimits(_ report: MetricsReport) -> Bool {
        guard let entries = report.metrics.metalFrameRate else { return true }
        // layerName is developer-set (like breadcrumbs), so its length is
        // capped here rather than trusted.
        return entries.count <= maxMetalFrameRateEntries
            && entries.allSatisfy { WireLimits.fits($0.layerName, maxLayerNameLength) }
    }

    /// Every count-valued field must sit in `0...maxCountValue`; the wire type
    /// is Int64-wide and nothing upstream constrains it. Instruction and byte
    /// counts legitimately exceed the cap (a day of CPU runs trillions of
    /// instructions), so they are only required to be non-negative.
    private static func countsWithinLimits(_ report: MetricsReport) -> Bool {
        let range = 0...maxCountValue
        let metrics = report.metrics

        let histograms = [
            metrics.hangTime,
            metrics.applicationResumeTime,
            metrics.timeToFirstDraw,
            metrics.optimizedTimeToFirstDraw,
            metrics.extendedLaunch,
        ]
        let bucketsOK = histograms.allSatisfy { histogram in
            (histogram?.buckets ?? []).allSatisfy { range.contains($0.count) }
        }
        guard bucketsOK else { return false }

        if let fg = metrics.foregroundTermination {
            let counts = [
                fg.normalTerminationCount, fg.memoryLimitTerminationCount,
                fg.badAccessTerminationCount, fg.abnormalTerminationCount,
                fg.illegalInstructionTerminationCount, fg.watchdogTerminationCount,
            ]
            guard counts.allSatisfy(range.contains) else { return false }
        }
        if let bg = metrics.backgroundTermination {
            let counts = [
                bg.normalTerminationCount, bg.memoryLimitTerminationCount,
                bg.highCPUTerminationCount, bg.systemPressureTerminationCount,
                bg.badAccessTerminationCount, bg.abnormalTerminationCount,
                bg.illegalInstructionTerminationCount, bg.watchdogTerminationCount,
                bg.fileLockTerminationCount, bg.taskTimeoutTerminationCount,
            ]
            guard counts.allSatisfy(range.contains) else { return false }
        }
        if let average = metrics.suspendedMemoryBytes,
            range.contains(average.count) == false
        {
            return false
        }
        if let entries = metrics.metalFrameRate,
            entries.allSatisfy({ range.contains($0.frameCount) }) == false
        {
            return false
        }
        if let instructions = metrics.cpuInstructionsCount, instructions < 0 {
            return false
        }
        if let peak = metrics.peakMemoryBytes, peak < 0 {
            return false
        }
        return true
    }

    // MARK: - Raw insert

    static let insertColumns = [
        "id", "client_report_id", "app_id", "received_on",
        "window_start", "window_end", "app_version", "build_number",
        "os_version", "platform", "device_model", "is_testflight_app",
        "includes_multiple_app_versions", "payload", "install_token", "sample_rate",
    ]

    /// Rows per INSERT statement (see IngestController.insertChunkRows for the
    /// 65,535-bind rationale; a 50-report metrics batch never hits it, but the
    /// invariant should not depend on the batch cap).
    static let insertChunkRows = 65_535 / insertColumns.count

    /// One row ready to insert, with the payload bytes the quota charges.
    struct PreparedRow {
        let id: UUID
        let model: MetricsReportModel
        let values: [any SQLExpression]
        let bytes: Int
    }

    private static func prepare(_ model: MetricsReportModel) throws -> PreparedRow {
        func optional(_ value: (any Encodable & Sendable)?) -> any SQLExpression {
            value.map { SQLBind($0) } ?? SQLLiteral.null
        }
        let id = UUID()
        let payload = String(decoding: try JSONEncoder().encode(model.payload), as: UTF8.self)

        let values: [any SQLExpression] = [
            SQLBind(id),
            SQLBind(model.clientReportID),
            SQLBind(model.$app.id),
            SQLBind(model.receivedOn),
            SQLBind(model.windowStart),
            SQLBind(model.windowEnd),
            optional(model.appVersion),
            optional(model.buildNumber),
            optional(model.osVersion),
            optional(model.platform),
            optional(model.deviceModel),
            optional(model.isTestFlightApp),
            optional(model.includesMultipleAppVersions),
            SQLJSONB(json: payload),
            optional(model.installToken),
            optional(model.sampleRate),
        ]
        return PreparedRow(id: id, model: model, values: values, bytes: payload.utf8.count)
    }
}
