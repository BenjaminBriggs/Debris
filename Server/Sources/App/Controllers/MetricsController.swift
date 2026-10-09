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

    func boot(routes: RoutesBuilder) throws {
        let api = routes.grouped("api", "v1")
        api.grouped(APIKeyAuthenticator()).post("metrics", use: ingest)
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

        let models = submission.reports.map { MetricsReportModel(report: $0, appID: app.id) }

        // Transactional multi-row insert with ON CONFLICT DO NOTHING —
        // identical idempotency contract to /api/v1/reports; chunked by the
        // 65,535-bind Postgres statement limit (see IngestController).
        let accepted = try await req.db.transaction { database in
            guard let sql = database as? SQLDatabase else {
                throw Abort(.internalServerError)
            }
            var newRows = 0
            for start in stride(from: 0, to: models.count, by: Self.insertChunkRows) {
                let chunk = models[start..<min(start + Self.insertChunkRows, models.count)]
                var insert = sql.insert(into: "metrics_reports").columns(Self.insertColumns)
                for model in chunk {
                    insert = insert.values(try Self.insertRow(for: model))
                }
                let inserted = try await insert
                    .ignoringConflicts(with: ["app_id", "client_report_id"])
                    .returning("id")
                    .all()
                newRows += inserted.count
            }
            // Same per-app daily budget as /reports; duplicates stay free.
            try await IngestQuota.charge(rows: newRows, appID: app.id, on: sql)
            return newRows
        }
        let duplicates = models.count - accepted

        let response = Response(status: .accepted)
        try response.content.encode(
            IngestResponse(
                accepted: accepted,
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
            && entries.allSatisfy { $0.layerName.count <= maxLayerNameLength }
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

    private static func insertRow(for model: MetricsReportModel) throws -> [any SQLExpression] {
        func optional(_ value: (any Encodable & Sendable)?) -> any SQLExpression {
            value.map { SQLBind($0) } ?? SQLLiteral.null
        }
        let payload = String(decoding: try JSONEncoder().encode(model.payload), as: UTF8.self)

        return [
            SQLBind(UUID()),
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
    }
}
