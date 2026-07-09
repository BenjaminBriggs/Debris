import DebrisModels
import Fluent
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

    func fixtureSubmission(reportID: UUID = UUID()) throws -> CrashReportSubmission {
        let url = Bundle.module.url(
            forResource: "Fixtures/simulated-crash-diagnostic", withExtension: "json"
        )!
        let payload = try JSONValue(data: Data(contentsOf: url))
        let report = CrashReport(
            reportID: reportID,
            appBundleID: "com.example.demo",
            appVersion: "1.2.0",
            buildNumber: "42",
            osVersion: "iPhone OS 18.5 (22F76)",
            deviceModel: "iPhone15,3",
            platformArchitecture: "arm64",
            windowStart: Date(timeIntervalSince1970: 1_752_000_000),
            windowEnd: Date(timeIntervalSince1970: 1_752_086_400),
            diagnostics: [
                Diagnostic(
                    kind: .crash,
                    terminationReason: "Namespace SIGNAL, Code 0xb",
                    exceptionType: 1,
                    exceptionCode: 0,
                    signal: 11,
                    callStackTree: payload["callStackTree"]!
                )
            ]
        )
        return CrashReportSubmission(reports: [report])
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
        // jsonb round trip is byte-lossless in structure.
        XCTAssertEqual(model.callStackTreeValue, submission.reports[0].diagnostics[0].callStackTree)
        XCTAssertEqual(model.diagnosticRaw, submission.reports[0].diagnostics[0])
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

    func testHealthEndpoint() async throws {
        try await app.test(.GET, "/api/v1/health") { res async in
            XCTAssertEqual(res.status, .ok)
        }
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
