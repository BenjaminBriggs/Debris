import DebrisModels
import Fluent
import SQLKit
import XCTVapor

@testable import App

/// List pages read summary columns, never a typed decode of
/// `diagnostic_raw`: one row the current code can't decode — an unknown
/// `DiagnosticKind` written by a newer build before a rollback, or a
/// pre-release wire shape — used to 500 the crashes list, groups list and
/// digest for everyone.
final class LenientListTests: DashboardTestCase {
    func insertRaw(kind: String, signature: String, diagnosticJSON: String) async throws {
        let sql = try XCTUnwrap(app.db as? SQLDatabase)
        try await sql.raw(
            """
            INSERT INTO crash_reports
                (id, client_report_id, diagnostic_index, app_id, kind, app_version,
                 build_number, os_version, device_model, signature, window_start,
                 window_end, received_on, diagnostic_raw)
            VALUES (\(bind: UUID()), \(bind: UUID()), 0, \(bind: registeredApp.id!),
                    \(bind: kind), '3.0.0', '1', '27.0', 'iPhone15,3', \(bind: signature),
                    CURRENT_DATE, CURRENT_DATE, CURRENT_DATE, \(unsafeRaw: "'\(diagnosticJSON)'::jsonb"))
            """
        ).run()
    }

    func testUndecodableRowsDoNotBreakListPages() async throws {
        try await postReports([try crashReport()])
        try await insertRaw(
            kind: "futureKind", signature: "future-sig",
            diagnosticJSON: #"{"kind":"futureKind","callStackTree":{"callStackPerThread":true,"threads":[],"binaryInfo":{}}}"#)
        try await insertRaw(
            kind: "crash", signature: "legacy-sig",
            diagnosticJSON: #"{"kind":"crash","callStackTree":{"callStacks":[]}}"#)

        // The rows really are undecodable as models.
        do {
            _ = try await CrashReportModel.query(on: app.db).all()
            XCTFail("expected the full-model decode to fail")
        } catch {}

        let cookie = try await login()
        let id = registeredApp.id!.uuidString
        let crashes = try await page("/dashboard/crashes?app=\(id)", cookie: cookie)
        XCTAssertTrue(crashes.contains("futureKind"))
        XCTAssertTrue(crashes.contains("Signal SIGSEGV in DemoApp"))  // healthy rows intact

        let groups = try await page("/dashboard/groups?app=\(id)&state=all", cookie: cookie)
        XCTAssertTrue(groups.contains("futureKind"))
        _ = try await page("/dashboard/digest", cookie: cookie)
        _ = try await page("/dashboard?app=\(id)", cookie: cookie)
        let detail = try await page("/dashboard/groups/future-sig?app=\(id)", cookie: cookie)
        XCTAssertTrue(detail.contains("1 occurrences"))
    }

    /// The SQL top-frame extraction must agree with the Swift definition
    /// (`attributedThread` → first flattened frame → binary name).
    func testSummaryTopBinaryMatchesTheSwiftDefinition() async throws {
        try await postReports([try crashReport()])
        let model = try await XCTUnwrapAsync(await CrashReportModel.query(on: app.db).first())
        let fetched = try await CrashSummary.fetch(ids: [model.id!], on: app.db)
        let fromSQL = try XCTUnwrap(fetched.first)
        let fromModel = CrashSummary(model)
        XCTAssertEqual(fromSQL.topBinary, "DemoApp")
        XCTAssertEqual(fromSQL.topBinary, fromModel.topBinary)
        XCTAssertEqual(fromSQL.kind, fromModel.kind)
        XCTAssertEqual(fromSQL.receivedOn, fromModel.receivedOn)
    }

    func testStackIsStoredOnce() async throws {
        try await postReports([try crashReport()])
        struct Row: Decodable { let present: Bool }
        let sql = try XCTUnwrap(app.db as? SQLDatabase)
        let row = try await sql.raw(
            """
            SELECT EXISTS (
                SELECT 1 FROM information_schema.columns
                WHERE table_name = 'crash_reports' AND column_name = 'call_stack_tree'
            ) AS present
            """
        ).first(decoding: Row.self)
        XCTAssertEqual(row?.present, false)
        let model = try await XCTUnwrapAsync(await CrashReportModel.query(on: app.db).first())
        XCTAssertEqual(model.callStackTree, try TestFixtures.callStackTree())
    }
}
