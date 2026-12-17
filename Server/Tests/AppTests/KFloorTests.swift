import DebrisModels
import XCTVapor

@testable import App

/// What the display floor covers, exactly as THREAT-MODEL states it: the
/// group page's aggregate breakdown bars floor on distinct users; the
/// per-report occurrence rows are deliberately visible to members.
final class KFloorTests: DashboardTestCase {
    static let flooredBar = #"<span class="bar-count">&lt;5</span>"#

    func groupPage(cookie: String) async throws -> String {
        let signature = try XCTUnwrap(CrashSignature.compute(for: try crashReport().diagnostics[0]))
        return try await page(
            "/dashboard/groups/\(signature)?app=\(registeredApp.id!.uuidString)", cookie: cookie)
    }

    /// One person crashing six times is still one person: the bars used to
    /// floor on report counts and showed an exact "6".
    func testOneUserCrashingRepeatedlyStaysFloored() async throws {
        let token = UUID()
        for _ in 0..<6 {
            try await insertCrash(installToken: token)
        }
        let html = try await groupPage(cookie: try await login())
        XCTAssertTrue(html.contains(Self.flooredBar))
        XCTAssertFalse(html.contains(#"<span class="bar-count">6</span>"#))
    }

    /// The floor counts devices, not the sample-weighted estimate: one
    /// device sampled at 0.1 estimates as 10 users, which used to clear the
    /// floor of 5 and show its bar exactly.
    func testOneSampledUserStaysFlooredOnTheGroupPage() async throws {
        let token = UUID()
        for _ in 0..<6 {
            try await insertCrash(installToken: token, sampleRate: 0.1)
        }
        let html = try await groupPage(cookie: try await login())
        XCTAssertTrue(html.contains(Self.flooredBar))
        XCTAssertFalse(html.contains(#"<span class="bar-count">60</span>"#))
    }

    func testOneSampledUserStaysFlooredInTheGroupList() async throws {
        let token = UUID()
        for _ in 0..<3 {
            try await insertCrash(installToken: token, sampleRate: 0.1)
        }
        let signature = try XCTUnwrap(CrashSignature.compute(for: try crashReport().diagnostics[0]))
        try await Summaries.rebuildEverything(on: app.db)
        let users = try await StatsQueries.usersPerGroup(on: app.db, signatures: [signature])
        XCTAssertEqual(users[signature], .init(estimated: 10, distinct: 1))

        let html = try await page(
            "/dashboard/groups?app=\(registeredApp.id!.uuidString)", cookie: try await login())
        XCTAssertTrue(html.contains(#"<td class="num">&lt;5</td>"#), html)
        XCTAssertFalse(html.contains(#"<td class="num">10</td>"#))
    }

    /// Above the floor the figure shown is still the weighted estimate.
    func testFiveSampledUsersShowTheEstimate() async throws {
        for _ in 0..<5 {
            try await insertCrash(installToken: UUID(), sampleRate: 0.5)
        }
        let html = try await page(
            "/dashboard/groups?app=\(registeredApp.id!.uuidString)", cookie: try await login())
        XCTAssertTrue(html.contains(#"<td class="num">10</td>"#))
    }

    func testFiveUsersShowTheExactReportCount() async throws {
        for _ in 0..<5 {
            let token = UUID()
            try await insertCrash(installToken: token)
            try await insertCrash(installToken: token)
        }
        let html = try await groupPage(cookie: try await login())
        XCTAssertTrue(html.contains(#"<span class="bar-count">10</span>"#))
        XCTAssertFalse(html.contains(Self.flooredBar))
    }

    /// Token-less reports carry no user count, so they can't lift a bucket
    /// over the floor.
    func testTokenlessReportsStayFloored() async throws {
        for _ in 0..<6 {
            try await insertCrash(installToken: nil)
        }
        let html = try await groupPage(cookie: try await login())
        XCTAssertTrue(html.contains(Self.flooredBar))
    }

    /// A floored bucket's position must not reveal its count: ranked by
    /// reports, one person crashing ten times on 2.0.0 sat between 12 and 5,
    /// so the "<5" read as "between 5 and 12 crashes". Floored buckets sort
    /// last, by label, on the page and under the query's LIMIT.
    func testFlooredBucketsSortLastWhateverTheirReportCount() async throws {
        for _ in 0..<6 {
            let token = UUID()
            try await insertCrash(appVersion: "1.0.0", installToken: token)
            try await insertCrash(appVersion: "1.0.0", installToken: token)
        }
        let loner = UUID()
        for _ in 0..<10 {
            try await insertCrash(appVersion: "2.0.0", installToken: loner)
        }
        for _ in 0..<5 {
            try await insertCrash(appVersion: "3.0.0", installToken: UUID())
        }

        let html = try await groupPage(cookie: try await login())
        func position(_ version: String) throws -> String.Index {
            try XCTUnwrap(html.range(of: #"<span class="bar-name">\#(version)</span>"#)).lowerBound
        }
        XCTAssertLessThan(try position("1.0.0"), try position("3.0.0"))
        XCTAssertLessThan(try position("3.0.0"), try position("2.0.0"))

        let signature = try XCTUnwrap(CrashSignature.compute(for: try crashReport().diagnostics[0]))
        let topTwo = try await StatsQueries.groupBreakdown(
            on: app.db, column: "app_version", signature: signature,
            appID: registeredApp.id!, limit: 2
        )
        XCTAssertEqual(topTwo.map(\.label), ["1.0.0", "3.0.0"])
    }

    /// By design: members are developers debugging, so each occurrence's
    /// version, OS and device stay readable even in a one-user group.
    func testOccurrenceRowsStayVisibleUnderTheFloor() async throws {
        try await insertCrash(appVersion: "3.2.1", installToken: UUID())
        let html = try await groupPage(cookie: try await login())
        XCTAssertTrue(html.contains(Self.flooredBar))
        XCTAssertTrue(html.contains("<td>3.2.1</td>"))
        XCTAssertTrue(html.contains("<td>iPhone15,3</td>"))
    }
}
