import DebrisModels
import Fluent
import SQLKit
import XCTVapor

@testable import App

/// The public ingest key could store 250k rows a day at the 5 MB body limit
/// each: nothing capped a tree's threads or frames, the identity strings
/// were unbounded, and the quota counted rows only. Trees are now held to
/// the shared `CallStackTree.Limits`, strings to `WireLimits`, and the quota
/// charges stored bytes too.
final class IngestLimitsTests: DashboardTestCase {
    override func tearDown() async throws {
        unsetenv("INGEST_DAILY_BYTE_LIMIT")
        unsetenv("INGEST_DAILY_ROW_LIMIT")
        try await super.tearDown()
    }

    func report(tree: CallStackTree) throws -> CrashReport {
        var report = try crashReport()
        report.diagnostics[0].callStackTree = tree
        return report
    }

    func chain(depth: Int) -> CallStackTree.Thread {
        var frame: CallStackTree.Frame?
        for offset in (0..<depth).reversed() {
            frame = CallStackTree.Frame(
                binaryUUID: "8EA6FE07-CD91-3D42-BB7A-4E3832AA9E5A",
                offsetIntoBinaryTextSegment: UInt64(offset),
                subFrames: frame.map { [$0] }
            )
        }
        return CallStackTree.Thread(rootFrames: frame.map { [$0] } ?? [])
    }

    func tree(_ threads: [CallStackTree.Thread]) -> CallStackTree {
        CallStackTree(
            callStackPerThread: true, threads: threads,
            binaryInfo: ["8EA6FE07-CD91-3D42-BB7A-4E3832AA9E5A": .init(name: "DemoApp")]
        )
    }

    func storedQuota() async throws -> IngestQuota.Usage? {
        let sql = try XCTUnwrap(app.db as? SQLDatabase)
        return try await sql.raw(
            """
            SELECT sum(rows)::bigint AS rows, sum(bytes)::bigint AS bytes
            FROM ingest_quota_shards WHERE app_id = \(bind: registeredApp.id!) GROUP BY app_id
            """
        ).first(decoding: IngestQuota.Usage.self)
    }

    // MARK: - Tree limits

    func testTreeOverTheThreadOrFrameLimitIs422() async throws {
        let tooManyThreads = tree((0...CallStackTree.Limits.maxThreads).map { _ in chain(depth: 1) })
        let tooManyFrames = tree((0..<101).map { _ in chain(depth: 100) })
        XCTAssertGreaterThan(tooManyFrames.frameCount, CallStackTree.Limits.maxFrames)

        for oversized in [tooManyThreads, tooManyFrames] {
            let status = try await postReports([try report(tree: oversized)])
            XCTAssertEqual(status, .unprocessableEntity)
        }
        // The SDK's trimmed copy of the same trees goes through.
        let status = try await postReports([try report(tree: tooManyFrames.limited())])
        XCTAssertEqual(status, .accepted)
        let rows = try await CrashReportModel.query(on: app.db).count()
        XCTAssertEqual(rows, 1)
    }

    /// Depth is refused while decoding (an over-deep list would build a tree
    /// deep enough to overflow the stack releasing it), so it never reaches
    /// the 422 check.
    func testTreeOverTheDepthLimitIsRefusedAtDecode() async throws {
        let status = try await postReports([
            try report(tree: tree([chain(depth: CallStackTree.Limits.maxDepth + 1)]))
        ])
        XCTAssertEqual(status, .badRequest)
        let rows = try await CrashReportModel.query(on: app.db).count()
        XCTAssertEqual(rows, 0)
    }

    // MARK: - String limits

    func testOverlongIdentityStringsAre422() async throws {
        let long = String(repeating: "9", count: WireLimits.maxVersionLength + 1)
        var version = try crashReport()
        version.appVersion = long
        var reason = try crashReport()
        reason.diagnostics[0].terminationReason =
            String(repeating: "x", count: WireLimits.maxTerminationReasonLength + 1)
        var region = try crashReport()
        region.diagnostics[0].virtualMemoryRegionInfo =
            String(repeating: "x", count: WireLimits.maxRegionInfoLength + 1)
        for oversized in [version, reason, region] {
            let status = try await postReports([oversized])
            XCTAssertEqual(status, .unprocessableEntity)
        }

        var metrics = TestFixtures.metricsReport()
        metrics.osVersion = String(repeating: "x", count: WireLimits.maxOSVersionLength + 1)
        let status = try await postMetrics([metrics])
        XCTAssertEqual(status, .unprocessableEntity)

        let crashRows = try await CrashReportModel.query(on: app.db).count()
        let metricsRows = try await MetricsReportModel.query(on: app.db).count()
        XCTAssertEqual(crashRows, 0)
        XCTAssertEqual(metricsRows, 0)
    }

    // MARK: - Byte quota

    func testByteVolumeIsRejectedOnceTheDailyBudgetIsSpent() async throws {
        setenv("INGEST_DAILY_BYTE_LIMIT", "30000", 1)
        let small = try await postReports([try crashReport()])
        XCTAssertEqual(small, .accepted)

        // Well inside the row budget, far over the byte budget.
        var bulky = try crashReport()
        bulky.diagnostics[0].breadcrumbs = (0..<100).map {
            Breadcrumb(sessionOffsetSeconds: Double($0), message: String(repeating: "b", count: 400))
        }
        var status = HTTPStatus.ok
        try await app.test(.POST, "/api/v1/reports", beforeRequest: { req in
            req.headers.replaceOrAdd(name: "X-API-Key", value: registeredApp.apiKey)
            req.headers.contentType = .json
            req.body = ByteBuffer(data: try CrashReportCoding.encoder()
                .encode(CrashReportSubmission(reports: [bulky])))
        }, afterResponse: { res async in
            status = res.status
            XCTAssertNotNil(res.headers.first(name: "Retry-After").flatMap(Int.init))
        })
        XCTAssertEqual(status, .tooManyRequests)

        let rows = try await CrashReportModel.query(on: app.db).count()
        XCTAssertEqual(rows, 1)
        let quota = try await XCTUnwrapAsync(await storedQuota())
        XCTAssertEqual(quota.rows, 1)
        XCTAssertGreaterThan(quota.bytes, 0)
        XCTAssertLessThan(quota.bytes, 30_000)
    }

    func testOnlyNewRowsAreChargedBytes() async throws {
        let report = try crashReport()
        try await postReports([report])
        let first = try await XCTUnwrapAsync(await storedQuota())
        XCTAssertEqual(first.rows, 1)
        XCTAssertGreaterThan(first.bytes, 1_000)  // the fixture tree's JSON

        // An idempotent retry charges nothing, even with the budget spent.
        setenv("INGEST_DAILY_BYTE_LIMIT", "\(first.bytes)", 1)
        let retry = try await postReports([report])
        XCTAssertEqual(retry, .accepted)
        let after = try await XCTUnwrapAsync(await storedQuota())
        XCTAssertEqual(after.rows, first.rows)
        XCTAssertEqual(after.bytes, first.bytes)

        // Anything new is now over the byte budget.
        let fresh = try await postReports([try crashReport()])
        XCTAssertEqual(fresh, .tooManyRequests)
    }

    func testMetricsPayloadsAreChargedBytes() async throws {
        try await postMetrics([TestFixtures.metricsReport()])
        let quota = try await XCTUnwrapAsync(await storedQuota())
        XCTAssertEqual(quota.rows, 1)
        XCTAssertGreaterThan(quota.bytes, 100)

        setenv("INGEST_DAILY_BYTE_LIMIT", "\(quota.bytes)", 1)
        let status = try await postMetrics([TestFixtures.metricsReport()])
        XCTAssertEqual(status, .tooManyRequests)
    }
}
