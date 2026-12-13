import DebrisModels
import Fluent
import XCTVapor

@testable import App

/// Report IDs are client-minted, so they're only unique per app: the same
/// ID from another app's key is a new report, never a "duplicate".
final class DedupScopeTests: DashboardTestCase {
    func testCrashReportIDReusedByAnotherAppIsStored() async throws {
        let other = AppModel(name: "Other", bundleID: "com.example.other")
        try await other.create(on: app.db)
        let shared = UUID()

        var mine = try crashReport()
        mine.reportID = shared
        var theirs = try crashReport(bundleID: "com.example.other")
        theirs.reportID = shared
        let first = try await postReports([mine])
        let second = try await postReports([theirs], apiKey: other.apiKey)
        XCTAssertEqual(first, .accepted)
        XCTAssertEqual(second, .accepted)

        let rows = try await CrashReportModel.query(on: app.db)
            .filter(\.$clientReportID == shared).all()
        XCTAssertEqual(Set(rows.map(\.$app.id)), [registeredApp.id!, other.id!])

        // A true retry within one app is still a duplicate.
        try await postReports([mine])
        let retried = try await CrashReportModel.query(on: app.db)
            .filter(\.$clientReportID == shared).count()
        XCTAssertEqual(retried, 2)
    }

    func testMetricsReportIDReusedByAnotherAppIsStored() async throws {
        let other = AppModel(name: "Other", bundleID: "com.example.other")
        try await other.create(on: app.db)
        let shared = UUID()

        try await postMetrics([TestFixtures.metricsReport(reportID: shared)])
        try await postMetrics(
            [TestFixtures.metricsReport(reportID: shared, appBundleID: "com.example.other")],
            apiKey: other.apiKey)
        try await postMetrics([TestFixtures.metricsReport(reportID: shared)])

        let rows = try await MetricsReportModel.query(on: app.db)
            .filter(\.$clientReportID == shared).all()
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(Set(rows.map(\.$app.id)), [registeredApp.id!, other.id!])
    }
}
