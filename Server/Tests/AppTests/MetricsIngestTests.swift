import DebrisModels
import Fluent
import SQLKit
import XCTVapor

@testable import App

final class MetricsIngestTests: XCTestCase {
    var app: Application!
    var registeredApp: AppModel!

    override func setUp() async throws {
        app = try await Application.make(.testing)
        try await configure(app)
        try await app.autoRevert()
        try await app.autoMigrate()

        registeredApp = AppModel(name: "Demo", bundleID: "com.example.demo")
        try await registeredApp.create(on: app.db)
    }

    override func tearDown() async throws {
        try await app.asyncShutdown()
        app = nil
    }

    // MARK: - Helpers

    func post(
        _ submission: MetricsSubmission,
        apiKey: String?,
        file: StaticString = #filePath,
        line: UInt = #line,
        verify: (XCTHTTPResponse) throws -> Void
    ) async throws {
        // Encoding with the shared models is the point: this proves both
        // repos speak one wire contract.
        let body = try CrashReportCoding.encoder().encode(submission)
        try await app.test(.POST, "/api/v1/metrics", beforeRequest: { req in
            if let apiKey {
                req.headers.replaceOrAdd(name: "X-API-Key", value: apiKey)
            }
            req.headers.contentType = .json
            req.body = ByteBuffer(data: body)
        }, afterResponse: { res async throws in
            try verify(res)
        })
    }

    // MARK: - Tests

    func testIngestAcceptsValidSubmission() async throws {
        let report = TestFixtures.metricsReport()
        try await post(TestFixtures.metricsSubmission(reports: [report]), apiKey: registeredApp.apiKey) { res in
            XCTAssertEqual(res.status, .accepted)
            let body = try res.content.decode(MetricsController.IngestResponse.self)
            XCTAssertEqual(body.accepted, 1)
            XCTAssertEqual(body.duplicates, 0)
        }

        let stored = try await MetricsReportModel.query(on: app.db).all()
        XCTAssertEqual(stored.count, 1)
        let model = stored[0]
        XCTAssertEqual(model.clientReportID, report.reportID)
        XCTAssertEqual(model.$app.id, registeredApp.id)
        XCTAssertEqual(model.appVersion, "1.2.0")
        XCTAssertEqual(model.buildNumber, "42")
        XCTAssertEqual(model.osVersion, "27.0")
        XCTAssertEqual(model.platform, "iOS")
        XCTAssertEqual(model.deviceModel, "iPhone17,2")
        XCTAssertEqual(model.isTestFlightApp, false)
        XCTAssertEqual(model.includesMultipleAppVersions, false)
        // The whole payload survives the jsonb round trip.
        XCTAssertEqual(model.payload, report.metrics)

        // It lands as a jsonb object, not a jsonb-wrapped JSON string.
        struct TypeRow: Codable { let t: String }
        let sql = try XCTUnwrap(app.db as? SQLDatabase)
        let row = try await sql.raw("SELECT jsonb_typeof(payload) AS t FROM metrics_reports LIMIT 1")
            .first(decoding: TypeRow.self)
        XCTAssertEqual(row?.t, "object")
    }

    func testReplayedBatchIsAllDuplicates() async throws {
        let submission = TestFixtures.metricsSubmission(reports: [
            TestFixtures.metricsReport(), TestFixtures.metricsReport(),
        ])
        try await post(submission, apiKey: registeredApp.apiKey) { res in
            XCTAssertEqual(res.status, .accepted)
            let body = try res.content.decode(MetricsController.IngestResponse.self)
            XCTAssertEqual(body.accepted, 2)
            XCTAssertEqual(body.duplicates, 0)
        }
        try await post(submission, apiKey: registeredApp.apiKey) { res in
            XCTAssertEqual(res.status, .accepted)
            let body = try res.content.decode(MetricsController.IngestResponse.self)
            XCTAssertEqual(body.accepted, 0)
            XCTAssertEqual(body.duplicates, 2)
        }
        let count = try await MetricsReportModel.query(on: app.db).count()
        XCTAssertEqual(count, 2)
    }

    func testMixedNewAndDuplicateBatchCounts() async throws {
        let existing = TestFixtures.metricsReport()
        try await post(TestFixtures.metricsSubmission(reports: [existing]), apiKey: registeredApp.apiKey) { res in
            XCTAssertEqual(res.status, .accepted)
        }
        let mixed = TestFixtures.metricsSubmission(reports: [existing, TestFixtures.metricsReport()])
        try await post(mixed, apiKey: registeredApp.apiKey) { res in
            XCTAssertEqual(res.status, .accepted)
            let body = try res.content.decode(MetricsController.IngestResponse.self)
            XCTAssertEqual(body.accepted, 1)
            XCTAssertEqual(body.duplicates, 1)
        }
    }

    func testUnsupportedSchemaVersionIs422() async throws {
        // A plausible next version: implausible ones are 422'd but not
        // counted (SchemaRejectionBoundsTests).
        let next = CrashReportSchema.current + 1
        var submission = TestFixtures.metricsSubmission(reports: [TestFixtures.metricsReport()])
        submission.schemaVersion = next
        try await post(submission, apiKey: registeredApp.apiKey) { res in
            XCTAssertEqual(res.status, .unprocessableEntity)
            XCTAssertContains(res.body.string, "Unsupported schemaVersion \(next)")
        }
        // Metrics rejections feed the same per-app counter as reports.
        let rows = try await SchemaRejections.perApp(on: app.db)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.appID, registeredApp.id)
        XCTAssertEqual(rows.first?.schemaVersion, next)
        XCTAssertEqual(rows.first?.count, 1)
    }

    func testDailyQuotaSharedShapeAppliesToMetrics() async throws {
        setenv("INGEST_DAILY_ROW_LIMIT", "1", 1)
        defer { unsetenv("INGEST_DAILY_ROW_LIMIT") }

        try await post(
            TestFixtures.metricsSubmission(reports: [TestFixtures.metricsReport()]),
            apiKey: registeredApp.apiKey
        ) { res in
            XCTAssertEqual(res.status, .accepted)
        }
        try await post(
            TestFixtures.metricsSubmission(reports: [TestFixtures.metricsReport()]),
            apiKey: registeredApp.apiKey
        ) { res in
            XCTAssertEqual(res.status, .tooManyRequests)
        }
        let count = try await MetricsReportModel.query(on: app.db).count()
        XCTAssertEqual(count, 1)
    }

    func testSchemaVersionProbeBeatsUndecodableBody() async throws {
        // Probe-first: a v1-shaped body that cannot decode as the current
        // MetricsSubmission still answers 422, not a generic 400.
        let body = #"{"schemaVersion": 1, "reports": [{"unrecognizable": true}]}"#
        try await app.test(.POST, "/api/v1/metrics", beforeRequest: { req in
            req.headers.replaceOrAdd(name: "X-API-Key", value: registeredApp.apiKey)
            req.headers.contentType = .json
            req.body = ByteBuffer(string: body)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .unprocessableEntity)
            XCTAssertContains(res.body.string, "Unsupported schemaVersion 1")
        })
    }

    func testUndecodableBodyIs400() async throws {
        try await app.test(.POST, "/api/v1/metrics", beforeRequest: { req in
            req.headers.replaceOrAdd(name: "X-API-Key", value: registeredApp.apiKey)
            req.headers.contentType = .json
            req.body = ByteBuffer(string: "not json")
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .badRequest)
        })
    }

    func testMissingAPIKeyIs401() async throws {
        try await post(
            TestFixtures.metricsSubmission(reports: [TestFixtures.metricsReport()]), apiKey: nil
        ) { res in
            XCTAssertEqual(res.status, .unauthorized)
        }
    }

    func testUnknownAPIKeyIs401() async throws {
        try await post(
            TestFixtures.metricsSubmission(reports: [TestFixtures.metricsReport()]), apiKey: "dbr_wrong"
        ) { res in
            XCTAssertEqual(res.status, .unauthorized)
        }
    }

    func testBundleIDMismatchIs403() async throws {
        let report = TestFixtures.metricsReport(appBundleID: "com.example.other")
        try await post(TestFixtures.metricsSubmission(reports: [report]), apiKey: registeredApp.apiKey) { res in
            XCTAssertEqual(res.status, .forbidden)
        }
        let count = try await MetricsReportModel.query(on: app.db).count()
        XCTAssertEqual(count, 0)
    }

    func testNilBundleIDIsAcceptedAndAttributedToKeysApp() async throws {
        // The metric environment is optional in MetricKit; a nil environment
        // yields a nil bundle ID. The key already identifies the app.
        let report = TestFixtures.metricsReport(appBundleID: nil, appVersion: nil)
        try await post(TestFixtures.metricsSubmission(reports: [report]), apiKey: registeredApp.apiKey) { res in
            XCTAssertEqual(res.status, .accepted)
        }
        let model = try await MetricsReportModel.query(on: app.db).first()!
        XCTAssertEqual(model.$app.id, registeredApp.id)
        XCTAssertNil(model.appVersion)
        XCTAssertNil(model.osVersion)
        XCTAssertNil(model.platform)
    }

    func testEmptyBatchIs422() async throws {
        try await post(TestFixtures.metricsSubmission(reports: []), apiKey: registeredApp.apiKey) { res in
            XCTAssertEqual(res.status, .unprocessableEntity)
        }
    }

    func testOversizedBatchIs422() async throws {
        let reports = (0...MetricsController.maxReportsPerBatch).map { _ in
            TestFixtures.metricsReport()
        }
        try await post(TestFixtures.metricsSubmission(reports: reports), apiKey: registeredApp.apiKey) { res in
            XCTAssertEqual(res.status, .unprocessableEntity)
        }
        let count = try await MetricsReportModel.query(on: app.db).count()
        XCTAssertEqual(count, 0)
    }

    func testOversizedHistogramIs422() async throws {
        var payload = TestFixtures.metricsPayload()
        payload.hangTime = HistogramPayload(
            buckets: (0...MetricsController.maxHistogramBuckets).map {
                .init(lower: Double($0), upper: Double($0 + 1), count: 1)
            }
        )
        let report = TestFixtures.metricsReport(metrics: payload)
        try await post(TestFixtures.metricsSubmission(reports: [report]), apiKey: registeredApp.apiKey) { res in
            XCTAssertEqual(res.status, .unprocessableEntity)
        }
    }

    func testTooManyMetalFrameRateEntriesIs422() async throws {
        var payload = TestFixtures.metricsPayload()
        payload.metalFrameRate = (0...MetricsController.maxMetalFrameRateEntries).map { index in
            MetalFrameRatePayload(
                framesPerSecond: 60, frameCount: 1, activeDrawingSeconds: 1, layerName: "layer\(index)"
            )
        }
        let report = TestFixtures.metricsReport(metrics: payload)
        try await post(TestFixtures.metricsSubmission(reports: [report]), apiKey: registeredApp.apiKey) { res in
            XCTAssertEqual(res.status, .unprocessableEntity)
        }
    }

    func testTerminationCountAboveCapIs422() async throws {
        // 3e9 also exceeds int4 — before the ingest cap and the ::bigint
        // aggregation this row permanently 500ed the metrics page.
        let payload = TestFixtures.metricsPayload(fgNormal: 3_000_000_000)
        let report = TestFixtures.metricsReport(metrics: payload)
        try await post(TestFixtures.metricsSubmission(reports: [report]), apiKey: registeredApp.apiKey) { res in
            XCTAssertEqual(res.status, .unprocessableEntity)
            XCTAssertContains(res.body.string, "Count outside")
        }
        let count = try await MetricsReportModel.query(on: app.db).count()
        XCTAssertEqual(count, 0)
    }

    func testNegativeTerminationCountIs422() async throws {
        // A negative abnormal count would push the crash-free rate above 1.
        let payload = TestFixtures.metricsPayload(fgNormal: 100, fgAbnormal: -50)
        let report = TestFixtures.metricsReport(metrics: payload)
        try await post(TestFixtures.metricsSubmission(reports: [report]), apiKey: registeredApp.apiKey) { res in
            XCTAssertEqual(res.status, .unprocessableEntity)
        }
        let count = try await MetricsReportModel.query(on: app.db).count()
        XCTAssertEqual(count, 0)
    }

    func testNegativeBackgroundTerminationCountIs422() async throws {
        var payload = TestFixtures.metricsPayload()
        payload.backgroundTermination?.memoryLimitTerminationCount = -1
        let report = TestFixtures.metricsReport(metrics: payload)
        try await post(TestFixtures.metricsSubmission(reports: [report]), apiKey: registeredApp.apiKey) { res in
            XCTAssertEqual(res.status, .unprocessableEntity)
        }
    }

    func testNegativeHistogramBucketCountIs422() async throws {
        // Negative bucket counts cancel real devices' buckets in the merge.
        var payload = TestFixtures.metricsPayload()
        payload.hangTime = HistogramPayload(buckets: [.init(lower: 0, upper: 1, count: -3)])
        let report = TestFixtures.metricsReport(metrics: payload)
        try await post(TestFixtures.metricsSubmission(reports: [report]), apiKey: registeredApp.apiKey) { res in
            XCTAssertEqual(res.status, .unprocessableEntity)
        }
    }

    func testNegativeAverageAndFrameCountsAre422() async throws {
        var payload = TestFixtures.metricsPayload()
        payload.suspendedMemoryBytes = AveragePayload(average: 1_000, count: -1)
        try await post(
            TestFixtures.metricsSubmission(reports: [TestFixtures.metricsReport(metrics: payload)]),
            apiKey: registeredApp.apiKey
        ) { res in
            XCTAssertEqual(res.status, .unprocessableEntity)
        }

        var framePayload = TestFixtures.metricsPayload()
        framePayload.metalFrameRate = [
            MetalFrameRatePayload(
                framesPerSecond: 60, frameCount: -1, activeDrawingSeconds: 1, layerName: "game"
            )
        ]
        try await post(
            TestFixtures.metricsSubmission(reports: [TestFixtures.metricsReport(metrics: framePayload)]),
            apiKey: registeredApp.apiKey
        ) { res in
            XCTAssertEqual(res.status, .unprocessableEntity)
        }
    }

    func testCountAtCapIsAccepted() async throws {
        let payload = TestFixtures.metricsPayload(fgNormal: MetricsController.maxCountValue)
        let report = TestFixtures.metricsReport(metrics: payload)
        try await post(TestFixtures.metricsSubmission(reports: [report]), apiKey: registeredApp.apiKey) { res in
            XCTAssertEqual(res.status, .accepted)
        }
    }

    func testOverlongLayerNameIs422() async throws {
        var payload = TestFixtures.metricsPayload()
        payload.metalFrameRate = [
            MetalFrameRatePayload(
                framesPerSecond: 60, frameCount: 1, activeDrawingSeconds: 1,
                layerName: String(repeating: "x", count: MetricsController.maxLayerNameLength + 1)
            )
        ]
        let report = TestFixtures.metricsReport(metrics: payload)
        try await post(TestFixtures.metricsSubmission(reports: [report]), apiKey: registeredApp.apiKey) { res in
            XCTAssertEqual(res.status, .unprocessableEntity)
        }
    }

    // MARK: - Retention

    func testPurgeDeletesOldMetricsReportsPastCutoff() async throws {
        func seed(daysAgo: Int) async throws {
            let model = MetricsReportModel(report: TestFixtures.metricsReport(), appID: registeredApp.id!)
            model.receivedOn = Calendar(identifier: .gregorian)
                .date(byAdding: .day, value: -daysAgo, to: Date())!
            try await model.create(on: app.db)
        }
        // 180 days = the default 6-month window (Retention.daysPerMonth = 30).
        let days = Retention.defaultMonths * Retention.daysPerMonth
        try await seed(daysAgo: 400)
        try await seed(daysAgo: days)
        try await seed(daysAgo: 1)

        let deleted = try await Retention.purgeMetricsReports(olderThanDays: days, on: app.db)
        XCTAssertEqual(deleted, 2)

        let remaining = try await MetricsReportModel.query(on: app.db).count()
        XCTAssertEqual(remaining, 1)

        // Idempotent: a second run finds nothing past the cutoff.
        let secondPass = try await Retention.purgeMetricsReports(olderThanDays: days, on: app.db)
        XCTAssertEqual(secondPass, 0)
    }
}
