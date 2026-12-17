import DebrisModels
import Fluent
import SQLKit
import XCTVapor

@testable import App

/// What keeps uploads cheap and bounded on a big app: the sharded quota, the
/// in-flight cap, and the two ways to store less.
final class IngestScaleTests: DashboardTestCase {
    override func tearDown() async throws {
        unsetenv("INGEST_DAILY_ROW_LIMIT")
        try await super.tearDown()
    }

    // MARK: - Quota shards

    func testTheQuotaAddsUpAcrossShards() async throws {
        let sql = try XCTUnwrap(app.db as? any SQLDatabase)
        let appID = registeredApp.id!
        setenv("INGEST_DAILY_ROW_LIMIT", "100", 1)
        for shard in 0..<4 {
            try await IngestQuota.charge(rows: 25, bytes: 10, appID: appID, shard: shard, on: sql)
        }
        try await IngestQuota.charge(rows: 0, bytes: 0, appID: appID, on: sql)
        await XCTAssertTooManyRequests {
            try await IngestQuota.charge(rows: 1, bytes: 1, appID: appID, shard: 9, on: sql)
        }
        await XCTAssertTooManyRequests {
            try await IngestQuota.precheck(rows: 1, bytes: 1, appID: appID, on: sql)
        }
        // Another app has its own budget.
        let other = AppModel(name: "Other", bundleID: "com.example.other")
        try await other.create(on: app.db)
        try await IngestQuota.charge(rows: 100, bytes: 1, appID: other.id!, on: sql)
    }

    func XCTAssertTooManyRequests(
        _ body: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line
    ) async {
        do {
            try await body()
            XCTFail("expected a 429", file: file, line: line)
        } catch {
            XCTAssertEqual((error as? any AbortError)?.status, .tooManyRequests, file: file, line: line)
        }
    }

    // MARK: - In-flight cap

    func testUploadsPastTheCapAreToldToComeBack() async throws {
        let gate = IngestGate(limit: 1)
        let started = expectation(description: "holds the only place")
        let (hold, release) = AsyncStream<Void>.makeStream()
        let first = Task {
            try await gate.run {
                started.fulfill()
                for await _ in hold {}
                return true
            }
        }
        await fulfillment(of: [started], timeout: 5)
        do {
            try await gate.run {}
            XCTFail("the second upload should have been refused")
        } catch let error as Abort {
            XCTAssertEqual(error.status, .serviceUnavailable)
            let wait = try XCTUnwrap(error.headers.first(name: "Retry-After").flatMap(Int.init))
            XCTAssertTrue(IngestGate.retryAfterSeconds.contains(wait))
        }
        release.finish()
        let finished = try await first.value
        XCTAssertTrue(finished)
        // A place freed by success or by failure is free again.
        try? await gate.run { throw Abort(.badRequest) }
        try await gate.run {}
    }

    func testTheCapIsReadLeniently() {
        XCTAssertEqual(IngestGate.limit(nil), 512)
        XCTAssertEqual(IngestGate.limit("0"), 512)
        XCTAssertEqual(IngestGate.limit(" 64 "), 64)
    }

    // MARK: - Thinning metrics

    func testThinningKeepsWholeDevicesAndTheirWeight() {
        var kept = 0
        for _ in 0..<4_000 {
            let token = UUID()
            let first = IngestThinning.verdict(clientRate: nil, token: token, reportID: UUID(), serverRate: 0.1)
            let next = IngestThinning.verdict(clientRate: nil, token: token, reportID: UUID(), serverRate: 0.1)
            XCTAssertEqual(first, next)
            guard case .keep(let rate) = first else { continue }
            XCTAssertEqual(rate, 0.1)
            kept += 1
        }
        // 400 expected; six standard deviations either way.
        XCTAssertTrue((286...514).contains(kept), "\(kept)")
    }

    func testThinningMultipliesThePhonesOwnRateDownToTheFloor() {
        let always = UUID(uuid: (0, 0, 0, 0, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, 1))
        func verdict(_ client: Double?, _ server: Double) -> IngestThinning.Verdict {
            IngestThinning.verdict(clientRate: client, token: always, reportID: UUID(), serverRate: server)
        }
        XCTAssertEqual(verdict(0.5, 0.5), .keep(rate: 0.25))
        XCTAssertEqual(verdict(nil, 1), .keep(rate: nil))
        XCTAssertEqual(verdict(0.001, 0.1), .keep(rate: 0.001))
        XCTAssertEqual(verdict(0.01, 0.01), .keep(rate: 0.001))
        let never = UUID(uuid: (255, 255, 255, 255, 255, 255, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, 1))
        XCTAssertEqual(
            IngestThinning.verdict(clientRate: nil, token: never, reportID: UUID(), serverRate: 0.5), .drop)
        XCTAssertEqual(IngestThinning.metricsRate("0"), 1)
        XCTAssertEqual(IngestThinning.metricsRate("0.25"), 0.25)
        XCTAssertEqual(IngestThinning.metricsRate("lots"), 1)
    }

    /// The phone hears "accepted" either way: told anything else it would
    /// send the report again.
    func testAThinnedReportIsAcceptedAndNotStored() async throws {
        setenv("INGEST_METRICS_SAMPLE_RATE", "0.5", 1)
        defer { unsetenv("INGEST_METRICS_SAMPLE_RATE") }
        let thinning = try await Application.make(.testing)
        do {
            try await configure(thinning)
            let keep = UUID(uuid: (0, 0, 0, 0, 0, 1, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, 1))
            let drop = UUID(uuid: (255, 0, 0, 0, 0, 1, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, 1))
            let body = try CrashReportCoding.encoder().encode(TestFixtures.metricsSubmission(reports: [
                TestFixtures.metricsReport(installToken: keep),
                TestFixtures.metricsReport(installToken: drop),
            ]))
            try await thinning.test(.POST, "/api/v1/metrics", beforeRequest: { req in
                req.headers.replaceOrAdd(name: "X-API-Key", value: registeredApp.apiKey)
                req.headers.contentType = .json
                req.body = ByteBuffer(data: body)
            }, afterResponse: { res async throws in
                XCTAssertEqual(res.status, .accepted)
                let answer = try res.content.decode(MetricsController.IngestResponse.self)
                XCTAssertEqual(answer.accepted, 2)
                XCTAssertEqual(answer.duplicates, 0)
            })
        } catch {
            try? await thinning.asyncShutdown()
            throw error
        }
        try await thinning.asyncShutdown()
        let stored = try await MetricsReportModel.query(on: app.db).all()
        XCTAssertEqual(stored.map(\.sampleRate), [0.5])
    }

    // MARK: - Call stacks

    func testAGroupKeepsItsFirstStacksOfTheDay() throws {
        let limiter = StackLimiter(limit: 2)
        func stored(
            version: String = "1.0", day: Int = 0, fails: Bool = false
        ) throws -> CrashReportModel {
            let report = try crashReport(appVersion: version)
            let model = CrashReportModel(
                report: report, diagnostic: report.diagnostics[0], index: 0, appID: registeredApp.id!)
            model.receivedOn = TestFixtures.utcDay(daysAgo: day)
            limiter.apply(to: model)
            if fails == false { limiter.count([model]) }
            return model
        }
        // An upload that was never stored doesn't use one up.
        XCTAssertFalse(try stored(day: 1, fails: true).stackOmitted)
        let first = [try stored(day: 1), try stored(day: 1), try stored(day: 1)]
        XCTAssertEqual(first.map(\.stackOmitted), [false, false, true])
        XCTAssertTrue(first[2].callStackTree.threads.isEmpty)
        // The group was worked out before the stack came off.
        XCTAssertEqual(first[2].signature, first[0].signature)
        // A new version, and a new day, start again.
        XCTAssertFalse(try stored(version: "1.1", day: 1).stackOmitted)
        XCTAssertFalse(try stored().stackOmitted)
        XCTAssertEqual(StackLimiter.limit("0"), 0)
        XCTAssertEqual(StackLimiter.limit("20"), 20)
    }

    func testPagesPreferAReportThatKeptItsStack() async throws {
        let whole = try await insertCrash(daysAgo: 1)
        let bare = try await insertCrash()
        bare.stackOmitted = true
        bare.callStackTree = TestFixtures.emptyTree
        try await bare.save(on: app.db)

        let cookie = try await login()
        let id = registeredApp.id!.uuidString
        let group = try await page("/dashboard/groups/\(whole.signature!)?app=\(id)", cookie: cookie)
        XCTAssertTrue(group.contains("/dashboard/crashes/\(whole.id!.uuidString)\">Open it"))
        XCTAssertFalse(group.contains("unknown frame"))
        let detail = try await page("/dashboard/crashes/\(bare.id!.uuidString)", cookie: cookie)
        XCTAssertTrue(detail.contains("stored without its call stack"))
    }

    // MARK: - Admin surfaces

    func testMetricsSamplingIsSetApartFromCrashes() async throws {
        let cookie = try await login()
        let token = try await csrfToken(cookie: cookie)
        func set(_ fields: String) async throws -> HTTPStatus {
            var status = HTTPStatus.internalServerError
            try await app.test(
                .POST, "/dashboard/apps/\(registeredApp.id!.uuidString)/sample-rate",
                beforeRequest: { req in
                    req.headers.replaceOrAdd(name: .cookie, value: cookie)
                    req.headers.contentType = .urlEncodedForm
                    req.body = ByteBuffer(string: "csrfToken=\(token)&\(fields)")
                }, afterResponse: { res async in status = res.status })
            return status
        }
        var status = try await set("samplePercent=100&metricsPercent=10")
        XCTAssertEqual(status, .seeOther)
        var stored = try await XCTUnwrapAsync(await AppModel.find(registeredApp.id, on: app.db))
        XCTAssertEqual(stored.sampleRate, 1)
        XCTAssertEqual(stored.metricsSampleRate, 0.1)
        let plist = AppRegistration.configPlist(for: stored)
        XCTAssertTrue(plist.contains("<key>metrics_sample_rate</key>"))
        XCTAssertTrue(plist.contains("<real>0.1</real>"))
        XCTAssertFalse(plist.contains("<key>sample_rate</key>"))

        status = try await set("samplePercent=100&metricsPercent=0")
        XCTAssertEqual(status, .badRequest)
        status = try await set("samplePercent=50&metricsPercent=")
        XCTAssertEqual(status, .seeOther)
        stored = try await XCTUnwrapAsync(await AppModel.find(registeredApp.id, on: app.db))
        XCTAssertNil(stored.metricsSampleRate)
        XCTAssertFalse(AppRegistration.configPlist(for: stored).contains("metrics_sample_rate"))
    }

    func testOpsPageShowsTheSummaries() async throws {
        let cookie = try await login()
        let before = try await page("/dashboard/ops", cookie: cookie)
        XCTAssertTrue(before.contains("Nothing added up yet"))
        try await SummaryRefresher.refresh(on: app.db, logger: app.logger)
        let after = try await page("/dashboard/ops", cookie: cookie)
        XCTAssertTrue(after.contains("When a page is opened"))
        XCTAssertTrue(after.contains("Kept 14 days, then only their daily totals"))
    }
}
