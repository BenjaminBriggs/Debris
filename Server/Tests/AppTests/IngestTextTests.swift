import DebrisModels
import Fluent
import PostgresNIO
import SQLKit
import XCTVapor

@testable import App

/// Text that decodes but that Postgres can't store, or that breaks exports.
/// A NUL used to reach the insert, fail it with a 500, and stall the
/// device's queue: the SDK resends a 5xx batch on every drain. Each case here
/// must be a 422, which makes the SDK split the batch and drop the bad report.
final class IngestTextTests: DashboardTestCase {
    func storedRows() async throws -> (crashes: Int, metrics: Int) {
        let crashes = try await CrashReportModel.query(on: app.db).count()
        let metrics = try await MetricsReportModel.query(on: app.db).count()
        return (crashes, metrics)
    }

    // MARK: - NUL

    func testNULAnywhereIs422AndStoresNothing() async throws {
        var reason = try crashReport()
        reason.diagnostics[0].terminationReason = "Namespace SIGNAL\u{0}, Code 0xb"
        var crumb = try crashReport()
        crumb.diagnostics[0].breadcrumbs = [
            Breadcrumb(sessionOffsetSeconds: 1, message: "tapped\u{0}save")
        ]
        // A binary name lands in jsonb, which rejects \u0000 too.
        var binary = try crashReport()
        let uuid = try XCTUnwrap(binary.diagnostics[0].callStackTree.binaryInfo.keys.first)
        binary.diagnostics[0].callStackTree.binaryInfo[uuid] = .init(name: "Demo\u{0}App")

        for report in [reason, crumb, binary] {
            let status = try await postReports([report])
            XCTAssertEqual(status, .unprocessableEntity)
        }

        var metrics = TestFixtures.metricsReport()
        metrics.metrics.metalFrameRate = [
            .init(framesPerSecond: 60, frameCount: 600, activeDrawingSeconds: 10, layerName: "layer\u{0}")
        ]
        let status = try await postMetrics([metrics])
        XCTAssertEqual(status, .unprocessableEntity)

        let rows = try await storedRows()
        XCTAssertEqual(rows.crashes, 0)
        XCTAssertEqual(rows.metrics, 0)
    }

    func testNULScanReadsJSONEscapes() {
        func scan(_ json: String) -> Bool { IngestGuards.containsNUL(Data(json.utf8)) }
        XCTAssertTrue(scan(#"{"a":"x\u0000y"}"#))
        XCTAssertTrue(scan(#"{"a\u0000":"x"}"#), "keys count too")
        XCTAssertTrue(scan(#"{"a":"\\\u0000"}"#), "an escaped backslash, then NUL")
        XCTAssertFalse(scan(#"{"a":"\\u0000"}"#), "a backslash, then the text u0000")
        XCTAssertFalse(scan(#"{"a":"\u0001"}"#), "other escapes are the token check's job")
        XCTAssertFalse(scan(#"{"a":"x\u000"}"#), "a truncated escape at the end")
        XCTAssertFalse(scan(#"{"a":"plain"}"#))
    }

    func testLiteralBackslashU0000TextIsAccepted() async throws {
        var report = try crashReport()
        report.diagnostics[0].terminationReason = #"path C:\u0000\tmp"#
        let status = try await postReports([report])
        XCTAssertEqual(status, .accepted)
    }

    // MARK: - Control characters

    func testControlCharactersInIdentityFieldsAre422() async throws {
        var version = try crashReport()
        version.appVersion = "1.0\r\n=HYPERLINK(\"x\")"
        var model = try crashReport()
        model.deviceModel = "iPhone\u{1B}[2J"
        for report in [version, model] {
            let status = try await postReports([report])
            XCTAssertEqual(status, .unprocessableEntity)
        }

        var metrics = TestFixtures.metricsReport()
        metrics.buildNumber = "42\n"
        let status = try await postMetrics([metrics])
        XCTAssertEqual(status, .unprocessableEntity)

        let rows = try await storedRows()
        XCTAssertEqual(rows.crashes, 0)
        XCTAssertEqual(rows.metrics, 0)
    }

    func testMultilineFreeTextIsAccepted() async throws {
        var report = try crashReport()
        report.diagnostics[0].terminationReason = "Namespace SPRINGBOARD\nCode 0x8badf00d\r\n\tscene-update"
        report.diagnostics[0].virtualMemoryRegionInfo = "0 is not in any region.\n  REGION TYPE START"
        let status = try await postReports([report])
        XCTAssertEqual(status, .accepted)
    }

    // MARK: - Byte caps

    /// One `Character` can hold any number of combining scalars: this is one
    /// character long and 20 KB wide, and used to pass the 64-character cap.
    func testCombiningMarkBloatIs422() async throws {
        let bloated = "1" + String(repeating: "\u{0301}", count: 10_000)
        XCTAssertEqual(bloated.count, 1)
        XCTAssertFalse(WireLimits.fits(bloated, WireLimits.maxVersionLength))

        var report = try crashReport()
        report.appVersion = bloated
        var crumb = try crashReport()
        crumb.diagnostics[0].breadcrumbs = [Breadcrumb(sessionOffsetSeconds: 1, message: bloated)]
        for oversized in [report, crumb] {
            let status = try await postReports([oversized])
            XCTAssertEqual(status, .unprocessableEntity)
        }
    }

    func testByteCapAdmitsFullWidthText() {
        // 64 four-byte scalars sit exactly on both caps.
        let emoji = String(repeating: "🦊", count: WireLimits.maxVersionLength)
        XCTAssertTrue(WireLimits.fits(emoji, WireLimits.maxVersionLength))
        XCTAssertFalse(WireLimits.fits(emoji + "🦊", WireLimits.maxVersionLength))
    }

    // MARK: - Postgres data exceptions

    func testDataExceptionsBecome422AndOtherErrorsPassThrough() async throws {
        let sql = try XCTUnwrap(app.db as? SQLDatabase)
        do {
            try await IngestGuards.rejectingDataExceptions {
                try await sql.raw("SELECT 1 / 0").run()
            }
            XCTFail("expected a division-by-zero error")
        } catch let abort as Abort {
            XCTAssertEqual(abort.status, .unprocessableEntity)
            XCTAssertTrue(abort.reason.contains("22012"), abort.reason)
        }

        do {
            try await IngestGuards.rejectingDataExceptions {
                try await sql.raw("SELECT * FROM no_such_table").run()
            }
            XCTFail("expected an undefined-table error")
        } catch let error as PSQLError {
            XCTAssertEqual(error.sqlState, "42P01")
        }
    }

    // MARK: - Logging

    /// A Postgres error's message and DETAIL can quote the failing value
    /// (an install token, say). A 5xx logs only the code and SQLSTATE.
    func testPostgresErrorsLogOnlyTheirSQLState() async throws {
        let sql = try XCTUnwrap(app.db as? SQLDatabase)
        let secret = "4F7D2C1E-secret-token"
        do {
            try await sql.raw("SELECT \(bind: secret)::int").run()
            XCTFail("expected an invalid-input error")
        } catch {
            XCTAssertTrue(String(reflecting: error).contains(secret), "sanity: the raw error quotes it")
            let logged = PrivacyErrorMiddleware.loggable(error)
            XCTAssertFalse(logged.contains(secret), logged)
            XCTAssertTrue(logged.contains("22P02"), logged)
        }
    }
}
