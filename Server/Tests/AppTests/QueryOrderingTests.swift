import DebrisModels
import Fluent
import SQLKit
import XCTVapor

@testable import App

/// Orderings and pagination that used to be unstable or text-collated.
final class QueryOrderingTests: DashboardTestCase {
    func insert(signature: String, version: String = "1.0.0", daysAgo: Int = 0) async throws {
        let model = try await insertCrash(daysAgo: daysAgo, appVersion: version)
        model.signature = signature
        try await model.save(on: app.db)
    }

    /// `ORDER BY count DESC` alone let Postgres return an arbitrary subset
    /// per OFFSET among equal counts, so groups were duplicated or skipped
    /// across pages.
    func testGroupPagesNeverRepeatOrSkipTiedGroups() async throws {
        let signatures = (0..<120).map { String(format: "sig-%03d", $0) }
        for signature in signatures.shuffled() {
            try await insert(signature: signature)
        }
        var seen: [String] = []
        for page in 0..<3 {
            try await Summaries.rebuildEverything(on: app.db)
            seen += try await StatsQueries.groups(
                on: app.db, limit: 50, offset: page * 50, appID: registeredApp.id!
            ).map(\.signature)
        }
        XCTAssertEqual(seen, signatures)
    }

    func testGroupDetailKeysetPaginationWalksEveryOccurrence() async throws {
        // 60 same-day occurrences: received_on ties everywhere, so only the
        // id tiebreak keeps the pages disjoint.
        var ids = Set<UUID>()
        for _ in 0..<60 {
            ids.insert(try await insertCrash().id!)
        }
        let signature = try XCTUnwrap(CrashSignature.compute(for: try crashReport().diagnostics[0]))
        let cookie = try await login()
        let base = "/dashboard/groups/\(signature)"

        func occurrenceIDs(_ html: String) -> [UUID] {
            html.matches(of: /class="primary"><a href="\/dashboard\/crashes\/([0-9A-F-]{36})"/)
                .compactMap { UUID(uuidString: String($0.output.1)) }
        }
        func link(_ label: String, in html: String) -> String? {
            html.matches(of: /href="(\/dashboard\/groups\/[^"]+)">([^<]+)</)
                .first { $0.output.2.contains(label) }
                .map { String($0.output.1).replacingOccurrences(of: "&amp;", with: "&") }
        }

        let first = try await page(base, cookie: cookie)
        let firstIDs = occurrenceIDs(first)
        XCTAssertEqual(firstIDs.count, DashboardController.pageSize)
        XCTAssertNil(link("Newer", in: first))
        let olderPath = try XCTUnwrap(link("Older", in: first))

        let second = try await page(olderPath, cookie: cookie)
        let secondIDs = occurrenceIDs(second)
        XCTAssertEqual(secondIDs.count, 60 - DashboardController.pageSize)
        XCTAssertNil(link("Older", in: second))
        XCTAssertEqual(Set(firstIDs).union(secondIDs), ids)
        XCTAssertTrue(Set(firstIDs).isDisjoint(with: secondIDs))

        // Back to newer lands on exactly the first page.
        let newerPath = try XCTUnwrap(link("Newer", in: second))
        let back = try await page(newerPath, cookie: cookie)
        XCTAssertEqual(occurrenceIDs(back), firstIDs)
    }

    func testVersionStatsOrderDottedVersionsNotText() async throws {
        for version in ["9.9", "10.0", "9.10"] {
            try await insertCrash(appVersion: version)
        }
        try await Summaries.rebuildEverything(on: app.db)
        let stats = try await StatsQueries.versionStats(on: app.db, appID: registeredApp.id!)
        XCTAssertEqual(stats.map(\.appVersion), ["10.0", "9.10", "9.9"])

        let paged = try await StatsQueries.versionStats(
            on: app.db, appID: registeredApp.id!, limit: 1, offset: 1)
        XCTAssertEqual(paged.map(\.appVersion), ["9.10"])
    }

    /// A signature first seen in 9.9 and 10.0 on the same day is new in the
    /// lower version, not whichever sorts first as text.
    func testNewGroupsAttributeSameDayFirstsToTheLowestVersion() async throws {
        try await insertCrash(appVersion: "10.0")
        try await insertCrash(appVersion: "9.9")
        try await Summaries.rebuildEverything(on: app.db)
        let counts = try await StatsQueries.newGroupCounts(on: app.db, appID: registeredApp.id!)
        XCTAssertEqual(counts.count, 1)
        XCTAssertEqual(counts.first?.appVersion, "9.9")
        XCTAssertEqual(counts.first?.newGroups, 1)
    }

    func testSymbolMapSummariesFilterByAppInSQL() async throws {
        let other = AppModel(name: "Other", bundleID: "com.example.other")
        try await other.create(on: app.db)
        // Raw insert, as SymbolsController stores maps: Fluent's encoder
        // refuses the UInt64 offsets.
        let sql = try XCTUnwrap(app.db as? SQLDatabase)
        for owner in [registeredApp!, other] {
            try await sql.raw(
                """
                INSERT INTO symbol_maps
                    (id, app_id, binary_uuid, binary_name, app_version, build_number, symbols, created_on)
                VALUES (\(bind: UUID()), \(bind: owner.id!), \(bind: UUID().uuidString), 'DemoApp',
                        '1.0', '1', '[[0, "main"]]'::jsonb, CURRENT_DATE)
                """
            ).run()
        }
        let mine = try await StatsQueries.symbolMapSummaries(on: app.db, appID: registeredApp.id!)
        XCTAssertEqual(mine.map(\.appID), [registeredApp.id!])
        let all = try await StatsQueries.symbolMapSummaries(on: app.db)
        XCTAssertEqual(all.count, 2)
    }

    // MARK: - Rate display

    func testRatesTruncateSoOnlyZeroCrashesReads100() {
        XCTAssertEqual(MetricsQueries.crashFreePercent(sessions: 30_000, crashes: 1), "99.99%")
        XCTAssertEqual(MetricsQueries.crashFreePercent(sessions: 1_000, crashes: 5), "99.50%")
        XCTAssertEqual(MetricsQueries.crashFreePercent(sessions: 3, crashes: 1), "66.66%")
        XCTAssertEqual(MetricsQueries.crashFreePercent(sessions: 7, crashes: 0), "100.00%")
        XCTAssertEqual(MetricsQueries.crashFreePercent(sessions: 4, crashes: 4), "0.00%")
        XCTAssertNil(MetricsQueries.crashFreePercent(sessions: 0, crashes: 0))
    }

    /// Weighted sums at the ingest count cap and the 0.001 sample-rate floor
    /// outgrow `crashFree * 10_000`. One report at the cap weighs
    /// 6 fields × 100M × 1000 = 6e11 sessions, so ~1,540 of them used to trap.
    func testRateSurvivesWeightedSumsAtTheCountCap() {
        let perReport = 6 * MetricsController.maxCountValue * 1_000
        let sessions = perReport * 2_000
        XCTAssertGreaterThan(sessions, Int.max / 10_000)
        XCTAssertEqual(
            MetricsQueries.crashFreePercent(sessions: sessions, crashes: sessions / 2), "50.00%")
        XCTAssertEqual(MetricsQueries.crashFreePercent(sessions: sessions, crashes: 0), "100.00%")
        XCTAssertEqual(
            MetricsQueries.crashFreePercent(sessions: Int.max, crashes: 1), "99.99%")
        XCTAssertEqual(
            MetricsQueries.crashFreePercent(sessions: Int.max, crashes: Int.max), "0.00%")
    }

    /// Out-of-range inputs clamp instead of rendering nonsense like "-50.00%".
    func testRateClampsCrashesToTheSessionCount() {
        XCTAssertEqual(MetricsQueries.crashFreePercent(sessions: 10, crashes: 25), "0.00%")
        XCTAssertEqual(MetricsQueries.crashFreePercent(sessions: 10, crashes: -3), "100.00%")
    }

    func testOverviewNeverRoundsACrashUpTo100() async throws {
        try await postMetrics([TestFixtures.metricsReport(
            metrics: TestFixtures.metricsPayload(fgNormal: 29_999, fgMemoryLimit: 0, fgAbnormal: 1)
        )])
        let cookie = try await login()
        let html = try await page("/dashboard?app=\(registeredApp.id!.uuidString)", cookie: cookie)
        XCTAssertTrue(html.contains("99.99%"))
        XCTAssertFalse(html.contains("100.00%"))
    }
}
