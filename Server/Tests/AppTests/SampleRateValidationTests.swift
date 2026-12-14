import DebrisModels
import Fluent
import XCTVapor

@testable import App

/// Every count weighs 1/sampleRate. /metrics never validated the rate, so
/// one `"sampleRate": 0` from the public key divided by zero on every
/// session aggregate (overview, digest, metrics, versions: 500 for 30 days),
/// and /reports took 1e-300, overflowing the crash pages until retention.
final class SampleRateValidationTests: DashboardTestCase {
    static let outOfRange: [Double] = [0, -0.5, 1e-300, 0.0005, 1.5]

    func metricsReport(rate: Double?) -> MetricsReport {
        var report = TestFixtures.metricsReport()
        report.sampleRate = rate
        return report
    }

    func testOutOfRangeRatesAreRejectedOnBothEndpoints() async throws {
        for rate in Self.outOfRange {
            let crash = try await postReports([try crashReport(sampleRate: rate)])
            XCTAssertEqual(crash, .unprocessableEntity, "reports at \(rate)")
            let metrics = try await postMetrics([metricsReport(rate: rate)])
            XCTAssertEqual(metrics, .unprocessableEntity, "metrics at \(rate)")
        }
        let crashRows = try await CrashReportModel.query(on: app.db).count()
        let metricsRows = try await MetricsReportModel.query(on: app.db).count()
        XCTAssertEqual(crashRows, 0)
        XCTAssertEqual(metricsRows, 0)
    }

    /// JSON can't spell NaN, but it can spell a number Double can't hold.
    func testUnrepresentableRateIsRejected() async throws {
        let encoded = try CrashReportCoding.encoder()
            .encode(MetricsSubmission(reports: [metricsReport(rate: 0.5)]))
        let json = String(decoding: encoded, as: UTF8.self)
            .replacingOccurrences(of: #""sampleRate":0.5"#, with: #""sampleRate":1e999"#)
        XCTAssertTrue(json.contains("1e999"))
        let status = try await post("/api/v1/metrics", body: Data(json.utf8))
        XCTAssertTrue([.badRequest, .unprocessableEntity].contains(status), "\(status)")
        let rows = try await MetricsReportModel.query(on: app.db).count()
        XCTAssertEqual(rows, 0)
    }

    func testRangeBoundsAreAccepted() async throws {
        for rate in [SampleRateLimits.range.lowerBound, SampleRateLimits.range.upperBound] {
            let crash = try await postReports([try crashReport(sampleRate: rate)])
            XCTAssertEqual(crash, .accepted)
            let metrics = try await postMetrics([metricsReport(rate: rate)])
            XCTAssertEqual(metrics, .accepted)
        }
    }

    /// The CHECK constraint holds even for writes that skip ingest.
    func testDatabaseRefusesOutOfRangeRates() async throws {
        let report = try crashReport()
        let crash = CrashReportModel(
            report: report, diagnostic: report.diagnostics[0], index: 0, appID: registeredApp.id!)
        crash.sampleRate = 0
        do {
            try await crash.create(on: app.db)
            XCTFail("a zero sample rate must not store")
        } catch {}

        let metrics = MetricsReportModel(report: metricsReport(rate: nil), appID: registeredApp.id!)
        metrics.sampleRate = 1e-300
        do {
            try await metrics.create(on: app.db)
            XCTFail("a 1e-300 sample rate must not store")
        } catch {}
    }

    func testDashboardRendersAfterRejectedAndFloorRateIngest() async throws {
        for rate in Self.outOfRange {
            try await postReports([try crashReport(sampleRate: rate)])
            try await postMetrics([metricsReport(rate: rate)])
        }
        try await postReports([try crashReport(sampleRate: 0.001)])
        try await postMetrics([metricsReport(rate: 0.001)])

        let cookie = try await login()
        let id = registeredApp.id!.uuidString
        for path in [
            "/dashboard", "/dashboard?app=\(id)", "/dashboard/digest",
            "/dashboard/crashes", "/dashboard/groups",
            "/dashboard/apps/\(id)/versions", "/dashboard/apps/\(id)/metrics",
        ] {
            _ = try await page(path, cookie: cookie)
        }
    }
}
