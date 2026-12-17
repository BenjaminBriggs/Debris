import DebrisModels
import Fluent
import SQLKit
import XCTVapor

@testable import App

/// "Never in the database" — the server-side counterpart to the SDK's
/// "never on the wire" negative tests. Ingest re-encodes the typed wire
/// structs into jsonb, so keys outside the schema (location, emails, …)
/// are dropped even when a hostile or buggy client smuggles them in; these
/// tests fail if that property ever regresses (say, by switching to storing
/// the request body verbatim).
final class NegativePersistenceTests: XCTestCase {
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

    /// Recursively inserts `extras` into every dictionary of a JSON tree —
    /// the report, each diagnostic, the call-stack tree, every frame,
    /// breadcrumbs, histogram buckets: everywhere. Dictionary-*valued* wire
    /// fields (binaryInfo, nonFatalContext) are left untouched: their keys
    /// are data, so smuggling there is a decode failure (400 — nothing
    /// stored at all), not a persistence risk.
    private func smuggle(_ object: Any, extras: [String: Any]) -> Any {
        if var dict = object as? [String: Any] {
            for (key, value) in dict where key != "binaryInfo" && key != "nonFatalContext" {
                dict[key] = smuggle(value, extras: extras)
            }
            for (key, value) in extras {
                dict[key] = value
            }
            return dict
        }
        if let array = object as? [Any] {
            return array.map { smuggle($0, extras: extras) }
        }
        return object
    }

    private func smuggledBody(from encoded: Data) throws -> Data {
        let object = try JSONSerialization.jsonObject(with: encoded)
        let poisoned = smuggle(
            object,
            extras: [
                "latitude": 51.5074,
                "userEmail": "victim@example.com",
                "smuggledMarker": "NEVER_STORE_ME",
            ]
        )
        return try JSONSerialization.data(withJSONObject: poisoned)
    }

    private func post(_ body: Data, to path: String) async throws {
        try await app.test(.POST, path, beforeRequest: { req in
            req.headers.replaceOrAdd(name: "X-API-Key", value: registeredApp.apiKey)
            req.headers.contentType = .json
            req.body = ByteBuffer(data: body)
        }, afterResponse: { res async in
            // Unknown keys are ignored at decode; the batch is accepted.
            XCTAssertEqual(res.status, .accepted)
        })
    }

    /// Every column of every row in `table`, as one JSON string per row —
    /// so the assertion covers jsonb payloads and typed columns alike.
    private func rowsAsJSON(table: String) async throws -> [String] {
        struct Row: Codable {
            let row: String
        }
        let sql = try XCTUnwrap(app.db as? SQLDatabase)
        return try await sql.raw("SELECT to_jsonb(t.*)::text AS row FROM \(unsafeRaw: table) t")
            .all(decoding: Row.self).map(\.row)
    }

    /// The recursive key set of a JSON tree.
    private func allKeys(_ object: Any) -> Set<String> {
        var keys: Set<String> = []
        if let dict = object as? [String: Any] {
            for (key, value) in dict {
                keys.insert(key)
                keys.formUnion(allKeys(value))
            }
        } else if let array = object as? [Any] {
            for value in array {
                keys.formUnion(allKeys(value))
            }
        }
        return keys
    }

    private func keys(ofJSON data: Data) throws -> Set<String> {
        allKeys(try JSONSerialization.jsonObject(with: data))
    }

    // MARK: - Smuggled keys never persist

    func testSmuggledKeysNeverReachTheCrashTable() async throws {
        var submission = try TestFixtures.submission()
        submission.reports[0].diagnostics[0].breadcrumbs = [
            Breadcrumb(sessionOffsetSeconds: 1.5, message: "opened checkout")
        ]
        let body = try smuggledBody(from: CrashReportCoding.encoder().encode(submission))
        try await post(body, to: "/api/v1/reports")

        let rows = try await rowsAsJSON(table: "crash_reports")
        XCTAssertEqual(rows.count, 1)
        for row in rows {
            XCTAssertFalse(row.contains("latitude"))
            XCTAssertFalse(row.contains("victim@example.com"))
            XCTAssertFalse(row.contains("NEVER_STORE_ME"))
        }
    }

    func testSmuggledKeysNeverReachTheMetricsTable() async throws {
        let submission = TestFixtures.metricsSubmission(reports: [TestFixtures.metricsReport()])
        let body = try smuggledBody(from: CrashReportCoding.encoder().encode(submission))
        try await post(body, to: "/api/v1/metrics")

        let rows = try await rowsAsJSON(table: "metrics_reports")
        XCTAssertEqual(rows.count, 1)
        for row in rows {
            XCTAssertFalse(row.contains("latitude"))
            XCTAssertFalse(row.contains("victim@example.com"))
            XCTAssertFalse(row.contains("NEVER_STORE_ME"))
        }
    }

    /// Absolute frame addresses expose the per-boot shared-cache slide (a
    /// cross-app, cross-token linker). The wire no longer has the field;
    /// a client that still sends it — pre-release SDKs did — stores none.
    func testAbsoluteFrameAddressesNeverPersist() async throws {
        let submission = try TestFixtures.submission()
        let object = try JSONSerialization.jsonObject(
            with: CrashReportCoding.encoder().encode(submission))
        func addAddresses(_ value: Any) -> Any {
            if var dict = value as? [String: Any] {
                for (key, child) in dict where key != "binaryInfo" {
                    dict[key] = addAddresses(child)
                }
                if dict["offsetIntoBinaryTextSegment"] != nil {
                    dict["address"] = 6_442_450_944
                }
                return dict
            }
            if let array = value as? [Any] { return array.map(addAddresses) }
            return value
        }
        let body = try JSONSerialization.data(withJSONObject: addAddresses(object))
        XCTAssertTrue(String(decoding: body, as: UTF8.self).contains("\"address\""))
        try await post(body, to: "/api/v1/reports")

        let rows = try await rowsAsJSON(table: "crash_reports")
        XCTAssertEqual(rows.count, 1)
        XCTAssertFalse(rows[0].contains("\"address\""))
        XCTAssertFalse(rows[0].contains("6442450944"))
    }

    // MARK: - Stored key sets are exactly the wire schema

    func testStoredDiagnosticKeySetIsExactlyTheWireSchema() async throws {
        var submission = try TestFixtures.submission()
        submission.reports[0].diagnostics[0].breadcrumbs = [
            Breadcrumb(sessionOffsetSeconds: 1.5, message: "opened checkout")
        ]
        // Smuggle anyway: the stored key set must match the *typed* wire
        // form, not the poisoned request body.
        let wire = try CrashReportCoding.encoder().encode(submission.reports[0].diagnostics[0])
        let body = try smuggledBody(from: CrashReportCoding.encoder().encode(submission))
        try await post(body, to: "/api/v1/reports")

        struct RawRow: Codable {
            let raw: String
        }
        let sql = try XCTUnwrap(app.db as? SQLDatabase)
        let stored = try await sql.raw(
            "SELECT diagnostic_raw::text AS raw FROM crash_reports"
        ).first(decoding: RawRow.self)
        let storedKeys = try keys(ofJSON: Data(XCTUnwrap(stored).raw.utf8))
        XCTAssertEqual(storedKeys, try keys(ofJSON: wire))
    }

    func testStoredMetricsPayloadKeySetIsExactlyTheWireSchema() async throws {
        let report = TestFixtures.metricsReport()
        let submission = TestFixtures.metricsSubmission(reports: [report])
        let wire = try CrashReportCoding.encoder().encode(report.metrics)
        let body = try smuggledBody(from: CrashReportCoding.encoder().encode(submission))
        try await post(body, to: "/api/v1/metrics")

        struct RawRow: Codable {
            let raw: String
        }
        let sql = try XCTUnwrap(app.db as? SQLDatabase)
        let stored = try await sql.raw(
            "SELECT payload::text AS raw FROM metrics_reports"
        ).first(decoding: RawRow.self)
        let storedKeys = try keys(ofJSON: Data(XCTUnwrap(stored).raw.utf8))
        XCTAssertEqual(storedKeys, try keys(ofJSON: wire))
    }

    // MARK: - Column inventory is pinned

    /// Fails when a column is added without updating the documented field
    /// inventory (Debris.docc/DataInventory.md) — the columns ARE the
    /// server-side data inventory, so additions must be deliberate.
    func testInsertColumnsMatchTheDocumentedFieldInventory() {
        XCTAssertEqual(IngestController.insertColumns, [
            "id", "client_report_id", "diagnostic_index", "app_id", "kind",
            "app_version", "build_number", "os_version", "device_model",
            "signal", "exception_type", "exception_code", "termination_reason",
            "hang_duration_s", "signature", "window_start", "window_end", "received_on",
            "diagnostic_raw", "breadcrumbs",
            "termination_category", "is_testflight_app", "platform", "low_power_mode",
            "install_token", "sample_rate", "stack_omitted",
        ])
        XCTAssertEqual(MetricsController.insertColumns, [
            "id", "client_report_id", "app_id", "received_on",
            "window_start", "window_end", "app_version", "build_number",
            "os_version", "platform", "device_model", "is_testflight_app",
            "includes_multiple_app_versions", "payload", "install_token", "sample_rate",
        ])
    }
}
