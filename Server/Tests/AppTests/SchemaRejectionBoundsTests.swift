import DebrisModels
import Fluent
import XCTVapor

@testable import App

/// The public ingest key must not be able to grow `schema_rejections`
/// without bound by cycling through schemaVersion integers.
final class SchemaRejectionBoundsTests: XCTestCase {
    func testOnlyPlausibleVersionsAreCounted() async throws {
        let harness = try await DashboardHarness.make()
        do {
            let app = AppModel(name: "Demo", bundleID: "com.example.demo")
            try await app.create(on: harness.app.db)
            let current = CrashReportSchema.current
            for version in [-1, 0, current + 6, 1_000_000, Int.max, 1, current + 5] {
                await SchemaRejections.record(on: harness.app.db, appID: app.id, schemaVersion: version)
            }
            let versions = try await SchemaRejections.perApp(on: harness.app.db)
                .map(\.schemaVersion).sorted()
            XCTAssertEqual(versions, [1, current + 5])
        } catch {
            try? await harness.shutdown()
            throw error
        }
        try await harness.shutdown()
    }

    /// End to end through the public endpoint: a junk version is still a
    /// 422 for the client, it just isn't stored.
    func testJunkVersionThroughIngestIs422ButNotStored() async throws {
        let harness = try await DashboardHarness.make()
        do {
            let app = AppModel(name: "Demo", bundleID: "com.example.demo")
            try await app.create(on: harness.app.db)
            for version in [9_999, 123_456] {
                try await harness.app.test(.POST, "/api/v1/reports", beforeRequest: { req in
                    req.headers.replaceOrAdd(name: "X-API-Key", value: app.apiKey)
                    req.headers.contentType = .json
                    req.body = ByteBuffer(string: #"{"schemaVersion":\#(version),"reports":[]}"#)
                }, afterResponse: { res async in
                    XCTAssertEqual(res.status, .unprocessableEntity)
                })
            }
            let rows = try await SchemaRejections.perApp(on: harness.app.db)
            XCTAssertEqual(rows.count, 0)
        } catch {
            try? await harness.shutdown()
            throw error
        }
        try await harness.shutdown()
    }
}
