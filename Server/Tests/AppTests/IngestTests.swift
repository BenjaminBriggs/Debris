import DebrisModels
import Fluent
import SQLKit
import XCTVapor

@testable import App

final class IngestTests: XCTestCase {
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

    func fixtureSubmission(
        reportID: UUID = UUID(), breadcrumbs: [Breadcrumb]? = nil
    ) throws -> CrashReportSubmission {
        var submission = try TestFixtures.submission()
        submission.reports[0].reportID = reportID
        submission.reports[0].diagnostics[0].breadcrumbs = breadcrumbs
        return submission
    }

    func post(
        _ submission: CrashReportSubmission,
        apiKey: String?,
        file: StaticString = #filePath,
        line: UInt = #line,
        verify: (XCTHTTPResponse) throws -> Void
    ) async throws {
        // Encoding with the shared models is the point: this proves both
        // repos speak one wire contract.
        let body = try CrashReportCoding.encoder().encode(submission)
        try await app.test(.POST, "/api/v1/reports", beforeRequest: { req in
            if let apiKey {
                req.headers.replaceOrAdd(name: "X-API-Key", value: apiKey)
            }
            req.headers.contentType = .json
            req.body = ByteBuffer(data: body)
        }, afterResponse: { res async throws in
            try verify(res)
        })
    }

    // MARK: - Non-fatals

    func nonFatalReport(message: String, key: String?) -> CrashReport {
        CrashReport(
            appBundleID: "com.example.demo", appVersion: "1.2.0", buildNumber: "42",
            osVersion: "27.0", deviceModel: "iPhone15,3",
            windowStart: Date(timeIntervalSince1970: 1_752_000_000),
            windowEnd: Date(timeIntervalSince1970: 1_752_086_400),
            diagnostics: [Diagnostic(
                kind: .nonFatal, nonFatalMessage: message, nonFatalKey: key,
                callStackTree: TestFixtures.emptyTree
            )]
        )
    }

    func testNonFatalIngestGroupsByKeyThenMessage() async throws {
        try await post(CrashReportSubmission(reports: [
            nonFatalReport(message: "one", key: "payment"),
            nonFatalReport(message: "two", key: "payment"),
            nonFatalReport(message: "one", key: nil),
        ]), apiKey: registeredApp.apiKey) { res in
            XCTAssertEqual(res.status, .accepted)
        }
        let stored = try await CrashReportModel.query(on: app.db).all()
        XCTAssertEqual(stored.count, 3)
        // The keyed pair shares a group despite different messages; the
        // message-only report groups apart.
        let keyed = stored.filter { $0.diagnosticRaw.nonFatalKey == "payment" }
            .compactMap(\.signature)
        XCTAssertEqual(keyed.count, 2)
        XCTAssertEqual(Set(keyed).count, 1)
        let unkeyed = stored.first { $0.diagnosticRaw.nonFatalKey == nil }?.signature
        XCTAssertNotNil(unkeyed)
        XCTAssertNotEqual(unkeyed, keyed.first)
    }

    func testNonFatalValidationRejectsMissingOrOversizedFields() async throws {
        // No message: no identity, rejected.
        try await post(
            CrashReportSubmission(reports: [nonFatalReport(message: "", key: nil)]),
            apiKey: registeredApp.apiKey
        ) { res in
            XCTAssertEqual(res.status, .unprocessableEntity)
        }
        // Oversized message and key.
        try await post(
            CrashReportSubmission(reports: [
                nonFatalReport(message: String(repeating: "a", count: 501), key: nil)
            ]),
            apiKey: registeredApp.apiKey
        ) { res in
            XCTAssertEqual(res.status, .unprocessableEntity)
        }
        try await post(
            CrashReportSubmission(reports: [
                nonFatalReport(message: "ok", key: String(repeating: "k", count: 201))
            ]),
            apiKey: registeredApp.apiKey
        ) { res in
            XCTAssertEqual(res.status, .unprocessableEntity)
        }
        let count = try await CrashReportModel.query(on: app.db).count()
        XCTAssertEqual(count, 0)
    }

    // MARK: - Tests

    func testIngestAcceptsValidSubmission() async throws {
        let submission = try fixtureSubmission()
        try await post(submission, apiKey: registeredApp.apiKey) { res in
            XCTAssertEqual(res.status, .accepted)
            let body = try res.content.decode(IngestController.IngestResponse.self)
            XCTAssertEqual(body.accepted, 1)
            XCTAssertEqual(body.duplicates, 0)
        }

        let stored = try await CrashReportModel.query(on: app.db).all()
        XCTAssertEqual(stored.count, 1)
        let model = stored[0]
        XCTAssertEqual(model.clientReportID, submission.reports[0].reportID)
        XCTAssertEqual(model.kind, "crash")
        XCTAssertEqual(model.signal, 11)
        XCTAssertNotNil(model.signature)
        // Wire v2 environment columns.
        XCTAssertEqual(model.terminationCategory, "badAccess")
        XCTAssertEqual(model.platform, "iOS")
        XCTAssertEqual(model.isTestFlightApp, true)
        XCTAssertEqual(model.lowPowerModeEnabled, false)
        // jsonb round trip is lossless, including the >2^53 frame address.
        XCTAssertEqual(model.callStackTree, submission.reports[0].diagnostics[0].callStackTree)
        XCTAssertEqual(model.diagnosticRaw, submission.reports[0].diagnostics[0])
    }

    func testSchemaVersion1Is422() async throws {
        var submission = try fixtureSubmission()
        submission.schemaVersion = 1
        try await post(submission, apiKey: registeredApp.apiKey) { res in
            XCTAssertEqual(res.status, .unprocessableEntity)
        }
        let count = try await CrashReportModel.query(on: app.db).count()
        XCTAssertEqual(count, 0)
    }

    func testSchemaRejectionsAreCountedPerAppAndVersion() async throws {
        // The SDK deletes reports on 422, so this counter is the only trace
        // an outdated fleet leaves. Two rejections of v1, one of v3.
        var submission = try fixtureSubmission()
        submission.schemaVersion = 1
        try await post(submission, apiKey: registeredApp.apiKey) { res in
            XCTAssertEqual(res.status, .unprocessableEntity)
        }
        try await post(submission, apiKey: registeredApp.apiKey) { res in
            XCTAssertEqual(res.status, .unprocessableEntity)
        }
        submission.schemaVersion = 3
        try await post(submission, apiKey: registeredApp.apiKey) { res in
            XCTAssertEqual(res.status, .unprocessableEntity)
        }

        let rows = try await SchemaRejections.perApp(on: app.db)
            .sorted { $0.schemaVersion < $1.schemaVersion }
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0].appID, registeredApp.id)
        XCTAssertEqual(rows[0].schemaVersion, 1)
        XCTAssertEqual(rows[0].count, 2)
        XCTAssertEqual(rows[1].schemaVersion, 3)
        XCTAssertEqual(rows[1].count, 1)
    }

    func testDailyQuotaRejectsOverBudgetBatchesAndKeepsRetriesFree() async throws {
        setenv("INGEST_DAILY_ROW_LIMIT", "2", 1)
        defer { unsetenv("INGEST_DAILY_ROW_LIMIT") }

        let first = try fixtureSubmission()
        try await post(first, apiKey: registeredApp.apiKey) { res in
            XCTAssertEqual(res.status, .accepted)
        }
        try await post(try fixtureSubmission(), apiKey: registeredApp.apiKey) { res in
            XCTAssertEqual(res.status, .accepted)
        }
        // Third new row crosses the budget: 429 with Retry-After, batch
        // rolled back whole.
        try await post(try fixtureSubmission(), apiKey: registeredApp.apiKey) { res in
            XCTAssertEqual(res.status, .tooManyRequests)
            XCTAssertNotNil(res.headers.first(name: "Retry-After").flatMap(Int.init))
        }
        let count = try await CrashReportModel.query(on: app.db).count()
        XCTAssertEqual(count, 2)

        // An idempotent retry of an accepted batch charges nothing and still
        // succeeds at the limit.
        try await post(first, apiKey: registeredApp.apiKey) { res in
            XCTAssertEqual(res.status, .accepted)
            let body = try res.content.decode(IngestController.IngestResponse.self)
            XCTAssertEqual(body.accepted, 0)
            XCTAssertEqual(body.duplicates, 1)
        }
    }

    func testSchemaRejectionNotCountedWithoutValidKey() async throws {
        // Unauthenticated requests never reach the probe: no counter row, so
        // the table cannot be grown by anonymous garbage.
        var submission = try fixtureSubmission()
        submission.schemaVersion = 1
        try await post(submission, apiKey: "dbr_wrong") { res in
            XCTAssertEqual(res.status, .unauthorized)
        }
        let rows = try await SchemaRejections.perApp(on: app.db)
        XCTAssertEqual(rows.count, 0)
    }

    func testGenuineV1WireBodyIs422NotGeneric400() async throws {
        // A real v1 SDK's batch is not just v2 with the number changed: its
        // callStackTree is MetricKit's raw JSON ("callStacks", not "threads"),
        // so it cannot decode as the current CrashReportSubmission. The schema
        // version must still be answered with a 422, not a generic 400.
        let v1Body = """
            {
              "schemaVersion": 1,
              "reports": [
                {
                  "reportID": "\(UUID().uuidString)",
                  "appBundleID": "com.example.demo",
                  "appVersion": "1.2.0",
                  "buildNumber": "42",
                  "osVersion": "iPhone OS 18.5 (22F76)",
                  "deviceModel": "iPhone15,3",
                  "windowStart": "2025-07-08T00:00:00Z",
                  "windowEnd": "2025-07-09T00:00:00Z",
                  "diagnostics": [
                    {
                      "kind": "crash",
                      "signal": 11,
                      "callStackTree": {
                        "callStacks": [
                          {
                            "threadAttributed": true,
                            "callStackRootFrames": [
                              {
                                "binaryUUID": "\(UUID().uuidString)",
                                "offsetIntoBinaryTextSegment": 123,
                                "binaryName": "Demo",
                                "address": 74565
                              }
                            ]
                          }
                        ],
                        "callStackPerThread": true
                      }
                    }
                  ]
                }
              ]
            }
            """
        try await app.test(.POST, "/api/v1/reports", beforeRequest: { req in
            req.headers.replaceOrAdd(name: "X-API-Key", value: registeredApp.apiKey)
            req.headers.contentType = .json
            req.body = ByteBuffer(string: v1Body)
        }, afterResponse: { res async throws in
            XCTAssertEqual(res.status, .unprocessableEntity)
            XCTAssertContains(res.body.string, "Unsupported schemaVersion 1")
        })
        let count = try await CrashReportModel.query(on: app.db).count()
        XCTAssertEqual(count, 0)
    }

    func testExceptionCodeAboveInt64MaxRoundTripsThroughBitPattern() async throws {
        // The fixture's exceptionCode (0xC000000000000001) exceeds Int64.max;
        // the column stores its bit pattern, the accessor restores the value,
        // and the jsonb payload keeps the true numeric.
        let submission = try fixtureSubmission()
        XCTAssertEqual(submission.reports[0].diagnostics[0].exceptionCode, 13_835_058_055_282_163_713)
        try await post(submission, apiKey: registeredApp.apiKey) { res in
            XCTAssertEqual(res.status, .accepted)
        }
        let model = try await CrashReportModel.query(on: app.db).first()!
        XCTAssertEqual(model.exceptionCode, Int64(bitPattern: 13_835_058_055_282_163_713))
        XCTAssertEqual(model.exceptionCodeValue, 13_835_058_055_282_163_713)
        XCTAssertEqual(model.diagnosticRaw.exceptionCode, 13_835_058_055_282_163_713)
    }

    func testHugeFrameValuesSurviveJSONB() async throws {
        // Offsets/addresses past 2^53 (and near Int64.max) must survive the
        // jsonb round trip exactly — jsonb numerics are arbitrary-precision.
        var submission = try fixtureSubmission()
        let huge: UInt64 = 0x7FFF_FFFF_FFFF_FFF1
        var tree = submission.reports[0].diagnostics[0].callStackTree
        tree.threads[0].rootFrames[0].address = huge
        tree.threads[0].rootFrames[0].offsetIntoBinaryTextSegment = huge
        submission.reports[0].diagnostics[0].callStackTree = tree

        try await post(submission, apiKey: registeredApp.apiKey) { res in
            XCTAssertEqual(res.status, .accepted)
        }
        let model = try await CrashReportModel.query(on: app.db).first()!
        XCTAssertEqual(model.callStackTree.threads[0].rootFrames[0].address, huge)
        XCTAssertEqual(model.callStackTree.threads[0].rootFrames[0].offsetIntoBinaryTextSegment, huge)
        XCTAssertEqual(model.callStackTree, tree)
        // The background thread's 2^53 + 1 fixture values survive too.
        XCTAssertEqual(model.callStackTree.threads[1].rootFrames[0].address, 9_007_199_254_740_993)
    }

    func testMemoryExceptionIngests() async throws {
        var submission = try fixtureSubmission()
        let tree = submission.reports[0].diagnostics[0].callStackTree
        submission.reports[0].diagnostics = [Diagnostic(kind: .memoryException, callStackTree: tree)]
        try await post(submission, apiKey: registeredApp.apiKey) { res in
            XCTAssertEqual(res.status, .accepted)
            let body = try res.content.decode(IngestController.IngestResponse.self)
            XCTAssertEqual(body.accepted, 1)
        }
        let model = try await CrashReportModel.query(on: app.db).first()!
        XCTAssertEqual(model.kind, DiagnosticKind.memoryException.rawValue)
        // OOMs group like crashes: kind + stack yield a signature.
        XCTAssertNotNil(model.signature)
    }

    func testAddWireV2MigrationWipesPreexistingRows() async throws {
        // Revert just AddWireV2 to reach the pre-v2 schema, insert a legacy
        // row whose jsonb cannot decode under the v2 types, then run the
        // migration: the row must be gone and the new columns present.
        try await AddWireV2().revert(on: app.db)
        let sql = try XCTUnwrap(app.db as? SQLDatabase)
        try await sql.raw(
            """
            INSERT INTO crash_reports
                (id, client_report_id, diagnostic_index, app_id, kind, app_version,
                 build_number, os_version, device_model, window_start, window_end,
                 received_on, call_stack_tree, diagnostic_raw)
            VALUES (\(bind: UUID()), \(bind: UUID()), 0, \(bind: registeredApp.id!),
                    'crash', '1.0.0', '1', 'iPhone OS 18.5 (22F76)', 'iPhone15,3',
                    CURRENT_DATE, CURRENT_DATE, CURRENT_DATE,
                    '{"callStacks":[]}'::jsonb, '{"kind":"crash"}'::jsonb)
            """
        ).run()

        struct CountRow: Codable { let count: Int }
        let before = try await sql.raw("SELECT count(*)::int AS count FROM crash_reports")
            .first(decoding: CountRow.self)
        XCTAssertEqual(before?.count, 1)

        try await AddWireV2().prepare(on: app.db)

        let after = try await sql.raw("SELECT count(*)::int AS count FROM crash_reports")
            .first(decoding: CountRow.self)
        XCTAssertEqual(after?.count, 0)
        // The v2 columns are back, so ingest works against the migrated schema.
        try await post(try fixtureSubmission(), apiKey: registeredApp.apiKey) { res in
            XCTAssertEqual(res.status, .accepted)
        }
    }

    func testDuplicateSubmissionIsIdempotent() async throws {
        let submission = try fixtureSubmission()
        try await post(submission, apiKey: registeredApp.apiKey) { res in
            XCTAssertEqual(res.status, .accepted)
        }
        try await post(submission, apiKey: registeredApp.apiKey) { res in
            XCTAssertEqual(res.status, .accepted)
            let body = try res.content.decode(IngestController.IngestResponse.self)
            XCTAssertEqual(body.accepted, 0)
            XCTAssertEqual(body.duplicates, 1)
        }
        let count = try await CrashReportModel.query(on: app.db).count()
        XCTAssertEqual(count, 1)
    }

    func testMissingAPIKeyIs401() async throws {
        try await post(try fixtureSubmission(), apiKey: nil) { res in
            XCTAssertEqual(res.status, .unauthorized)
        }
    }

    func testUnknownAPIKeyIs401() async throws {
        try await post(try fixtureSubmission(), apiKey: "dbr_wrong") { res in
            XCTAssertEqual(res.status, .unauthorized)
        }
    }

    func testBundleIDMismatchIs403() async throws {
        var submission = try fixtureSubmission()
        submission.reports[0].appBundleID = "com.example.other"
        try await post(submission, apiKey: registeredApp.apiKey) { res in
            XCTAssertEqual(res.status, .forbidden)
        }
        let count = try await CrashReportModel.query(on: app.db).count()
        XCTAssertEqual(count, 0)
    }

    func testUndecodableBodyIs400() async throws {
        try await app.test(.POST, "/api/v1/reports", beforeRequest: { req in
            req.headers.replaceOrAdd(name: "X-API-Key", value: registeredApp.apiKey)
            req.headers.contentType = .json
            req.body = ByteBuffer(string: "not json")
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .badRequest)
        })
    }

    func testUnsupportedSchemaVersionIs422() async throws {
        var submission = try fixtureSubmission()
        submission.schemaVersion = 99
        try await post(submission, apiKey: registeredApp.apiKey) { res in
            XCTAssertEqual(res.status, .unprocessableEntity)
        }
    }

    func testEmptyBatchIs422() async throws {
        let submission = CrashReportSubmission(reports: [])
        try await post(submission, apiKey: registeredApp.apiKey) { res in
            XCTAssertEqual(res.status, .unprocessableEntity)
        }
    }

    func testOversizedBatchIs422() async throws {
        let report = try fixtureSubmission().reports[0]
        var reports: [CrashReport] = []
        for _ in 0...(IngestController.maxReportsPerBatch) {
            var copy = report
            copy.reportID = UUID()
            reports.append(copy)
        }
        try await post(CrashReportSubmission(reports: reports), apiKey: registeredApp.apiKey) { res in
            XCTAssertEqual(res.status, .unprocessableEntity)
        }
    }

    func testBatchOverBindLimitIsChunkedAndIdempotent() async throws {
        // 50 reports x 100 diagnostics = 5,000 rows. Even at this minimal
        // diagnostic's ~14 bound parameters per row that is 70,000+ binds —
        // more than the 65,535 one Postgres statement can carry. A
        // one-statement insert used to trap in PostgresNIO's UInt16 bind count
        // and kill the process; the insert must be chunked instead.
        XCTAssertGreaterThan(5_000, IngestController.insertChunkRows)

        let diagnostic = Diagnostic(kind: .crash, signal: 11, callStackTree: TestFixtures.emptyTree)
        let reports = (0..<IngestController.maxReportsPerBatch).map { _ in
            CrashReport(
                reportID: UUID(),
                appBundleID: "com.example.demo",
                appVersion: "1.2.0",
                buildNumber: "42",
                osVersion: "iPhone OS 18.5 (22F76)",
                deviceModel: "iPhone15,3",
                platformArchitecture: "arm64",
                windowStart: Date(timeIntervalSince1970: 1_752_000_000),
                windowEnd: Date(timeIntervalSince1970: 1_752_086_400),
                diagnostics: Array(repeating: diagnostic, count: IngestController.maxDiagnosticsPerReport)
            )
        }
        let submission = CrashReportSubmission(reports: reports)

        try await post(submission, apiKey: registeredApp.apiKey) { res in
            XCTAssertEqual(res.status, .accepted)
            let body = try res.content.decode(IngestController.IngestResponse.self)
            XCTAssertEqual(body.accepted, 5_000)
            XCTAssertEqual(body.duplicates, 0)
        }
        // A retried batch stays idempotent across chunk boundaries.
        try await post(submission, apiKey: registeredApp.apiKey) { res in
            XCTAssertEqual(res.status, .accepted)
            let body = try res.content.decode(IngestController.IngestResponse.self)
            XCTAssertEqual(body.accepted, 0)
            XCTAssertEqual(body.duplicates, 5_000)
        }
        let count = try await CrashReportModel.query(on: app.db).count()
        XCTAssertEqual(count, 5_000)
    }

    func testHealthEndpoint() async throws {
        try await app.test(.GET, "/api/v1/health") { res async in
            XCTAssertEqual(res.status, .ok)
        }
    }

    func testTooManyDiagnosticsIs422() async throws {
        var report = try fixtureSubmission().reports[0]
        report.diagnostics = Array(
            repeating: report.diagnostics[0], count: IngestController.maxDiagnosticsPerReport + 1
        )
        try await post(CrashReportSubmission(reports: [report]), apiKey: registeredApp.apiKey) { res in
            XCTAssertEqual(res.status, .unprocessableEntity)
        }
        let count = try await CrashReportModel.query(on: app.db).count()
        XCTAssertEqual(count, 0)
    }

    func testMixedNewAndDuplicateBatchCounts() async throws {
        let existing = try fixtureSubmission()
        try await post(existing, apiKey: registeredApp.apiKey) { res in
            let body = try res.content.decode(IngestController.IngestResponse.self)
            XCTAssertEqual(body.accepted, 1)
            XCTAssertEqual(body.duplicates, 0)
        }

        // A batch of one already-stored report and one new report: the rewrite's
        // ON CONFLICT path must count exactly one of each.
        let fresh = try fixtureSubmission().reports[0]
        let mixed = CrashReportSubmission(reports: [existing.reports[0], fresh])
        try await post(mixed, apiKey: registeredApp.apiKey) { res in
            XCTAssertEqual(res.status, .accepted)
            let body = try res.content.decode(IngestController.IngestResponse.self)
            XCTAssertEqual(body.accepted, 1)
            XCTAssertEqual(body.duplicates, 1)
        }
        let count = try await CrashReportModel.query(on: app.db).count()
        XCTAssertEqual(count, 2)
    }

    func testBreadcrumbsAreStored() async throws {
        let crumbs = [
            Breadcrumb(sessionOffsetSeconds: 1.5, message: "opened checkout"),
            Breadcrumb(sessionOffsetSeconds: 3.0, message: "tapped pay"),
        ]
        try await post(try fixtureSubmission(breadcrumbs: crumbs), apiKey: registeredApp.apiKey) { res in
            XCTAssertEqual(res.status, .accepted)
        }
        let model = try await CrashReportModel.query(on: app.db).first()!
        XCTAssertEqual(model.breadcrumbs, crumbs)
        // The trail also survives inside the verbatim diagnostic payload.
        XCTAssertEqual(model.diagnosticRaw.breadcrumbs, crumbs)

        // It must land as a jsonb array, not a jsonb-wrapped JSON string.
        struct TypeRow: Codable { let t: String }
        let sql = try XCTUnwrap(app.db as? SQLDatabase)
        let row = try await sql.raw("SELECT jsonb_typeof(breadcrumbs) AS t FROM crash_reports LIMIT 1")
            .first(decoding: TypeRow.self)
        XCTAssertEqual(row?.t, "array")
    }

    func testTooManyBreadcrumbsIs422() async throws {
        let crumbs = (0...IngestController.maxBreadcrumbsPerDiagnostic).map {
            Breadcrumb(sessionOffsetSeconds: Double($0), message: "e")
        }
        try await post(try fixtureSubmission(breadcrumbs: crumbs), apiKey: registeredApp.apiKey) { res in
            XCTAssertEqual(res.status, .unprocessableEntity)
        }
        let count = try await CrashReportModel.query(on: app.db).count()
        XCTAssertEqual(count, 0)
    }

    func testOverlongBreadcrumbMessageIs422() async throws {
        let crumbs = [
            Breadcrumb(
                sessionOffsetSeconds: 0,
                message: String(repeating: "x", count: IngestController.maxBreadcrumbMessageLength + 1)
            )
        ]
        try await post(try fixtureSubmission(breadcrumbs: crumbs), apiKey: registeredApp.apiKey) { res in
            XCTAssertEqual(res.status, .unprocessableEntity)
        }
    }

    func makePurgeableModel(daysAgo: Int) throws -> CrashReportModel {
        let report = try fixtureSubmission().reports[0]
        let model = CrashReportModel(
            report: report, diagnostic: report.diagnostics[0], index: 0, appID: registeredApp.id!
        )
        model.receivedOn = Calendar(identifier: .gregorian)
            .date(byAdding: .day, value: -daysAgo, to: Date())!
        return model
    }

    func testPurgeDeletesReportsPastCutoff() async throws {
        // No --older-than-days and no RETENTION_MONTHS: the command uses the
        // default 6 months = 180 days.
        let old = try makePurgeableModel(daysAgo: 200)
        let recent = try makePurgeableModel(daysAgo: 1)
        try await old.create(on: app.db)
        try await recent.create(on: app.db)

        var input = CommandInput(arguments: ["purge"])
        let signature = try PurgeCommand.Signature(from: &input)
        var context = CommandContext(console: app.console, input: input)
        context.application = app
        try await PurgeCommand().run(using: context, signature: signature)

        let remaining = try await CrashReportModel.query(on: app.db).all()
        XCTAssertEqual(remaining.count, 1)
        XCTAssertEqual(remaining.first?.id, recent.id)
    }

    func testPurgeRefusesNonPositiveOlderThanDaysOverride() async throws {
        // A zero or negative override puts the cutoff at or after today and
        // would delete every report. The command must refuse, not clamp.
        let recent = try makePurgeableModel(daysAgo: 1)
        let old = try makePurgeableModel(daysAgo: 400)
        try await recent.create(on: app.db)
        try await old.create(on: app.db)

        // ConsoleKit takes option values as the next argument; a leading "-"
        // needs its "\"-escape.
        for value in ["0", "\\-180"] {
            var input = CommandInput(arguments: ["purge", "--older-than-days", value])
            let signature = try PurgeCommand.Signature(from: &input)
            var context = CommandContext(console: app.console, input: input)
            context.application = app
            try await PurgeCommand().run(using: context, signature: signature)

            let count = try await CrashReportModel.query(on: app.db).count()
            XCTAssertEqual(count, 2, "--older-than-days \(value) must purge nothing")
        }

        // A positive override still works: 100 days keeps the recent report
        // and deletes the 400-day-old one.
        var input = CommandInput(arguments: ["purge", "--older-than-days", "100"])
        let signature = try PurgeCommand.Signature(from: &input)
        var context = CommandContext(console: app.console, input: input)
        context.application = app
        try await PurgeCommand().run(using: context, signature: signature)

        let remaining = try await CrashReportModel.query(on: app.db).all()
        XCTAssertEqual(remaining.count, 1)
        XCTAssertEqual(remaining.first?.id, recent.id)
    }

    func testSingleStatementPurgeCutoffMathAndDeletedCount() async throws {
        // received_on is day-coarse; the cutoff is now − N days, so a report
        // from exactly N days ago falls on the deleted side of the boundary.
        // 180 days = the default 6-month window (Retention.daysPerMonth = 30).
        let days = Retention.defaultMonths * Retention.daysPerMonth
        for daysAgo in [400, days, days - 1, 0] {
            try await makePurgeableModel(daysAgo: daysAgo).create(on: app.db)
        }

        let deleted = try await Retention.purgeReports(olderThanDays: days, on: app.db)
        XCTAssertEqual(deleted, 2)

        let remaining = try await CrashReportModel.query(on: app.db).all()
        XCTAssertEqual(remaining.count, 2)

        // Idempotent: a second run finds nothing past the cutoff.
        let secondPass = try await Retention.purgeReports(olderThanDays: days, on: app.db)
        XCTAssertEqual(secondPass, 0)
    }

    func testCrashWindowsAreDayCoarsedServerSide() async throws {
        // A hostile client sends wall-clock-precision windows; the DATE
        // columns truncate them, so nothing sub-day ever persists.
        var submission = try fixtureSubmission()
        let wallClock = Date(timeIntervalSince1970: 1_752_049_530)  // mid-afternoon UTC
        submission.reports[0].windowStart = wallClock
        submission.reports[0].windowEnd = wallClock.addingTimeInterval(86_400)
        try await post(submission, apiKey: registeredApp.apiKey) { res in
            XCTAssertEqual(res.status, .accepted)
        }

        let model = try await CrashReportModel.query(on: app.db).first()!
        for stored in [model.windowStart, model.windowEnd] {
            XCTAssertEqual(
                stored.timeIntervalSince1970.truncatingRemainder(dividingBy: 86_400), 0,
                "window persisted wall-clock precision: \(stored)"
            )
        }
    }

    func testPurgeBatchesDrainTheWholeBacklog() async throws {
        let days = Retention.defaultMonths * Retention.daysPerMonth
        for _ in 0..<5 {
            try await makePurgeableModel(daysAgo: 400).create(on: app.db)
        }
        try await makePurgeableModel(daysAgo: 0).create(on: app.db)

        // batchRows 2 forces three delete rounds; the total stays exact and
        // in-window rows survive.
        let deleted = try await Retention.purgeReports(
            olderThanDays: days, batchRows: 2, on: app.db)
        XCTAssertEqual(deleted, 5)
        let remaining = try await CrashReportModel.query(on: app.db).count()
        XCTAssertEqual(remaining, 1)
    }

    func testIngestNeverStoresClientAddress() async throws {
        // Privacy check at the schema level: no column could hold an IP.
        let submission = try fixtureSubmission()
        try await post(submission, apiKey: registeredApp.apiKey) { res in
            XCTAssertEqual(res.status, .accepted)
        }
        let model = try await CrashReportModel.query(on: app.db).first()!
        let mirror = Mirror(reflecting: model)
        let propertyNames = mirror.children.compactMap(\.label)
        XCTAssertFalse(propertyNames.contains { $0.lowercased().contains("address") || $0.lowercased().contains("ip") })
    }
}
