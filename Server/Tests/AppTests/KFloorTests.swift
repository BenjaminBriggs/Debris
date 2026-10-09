import DebrisModels
import XCTVapor

@testable import App

/// What the display floor covers, exactly as THREAT-MODEL states it: the
/// group page's aggregate breakdown bars floor on distinct users; the
/// per-report occurrence rows are deliberately visible to members.
final class KFloorTests: DashboardTestCase {
    static let flooredBar = #"<span class="bar-count mono">&lt;5</span>"#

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
        XCTAssertFalse(html.contains(#"<span class="bar-count mono">6</span>"#))
    }

    func testFiveUsersShowTheExactReportCount() async throws {
        for _ in 0..<5 {
            let token = UUID()
            try await insertCrash(installToken: token)
            try await insertCrash(installToken: token)
        }
        let html = try await groupPage(cookie: try await login())
        XCTAssertTrue(html.contains(#"<span class="bar-count mono">10</span>"#))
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

    /// By design: members are developers debugging, so each occurrence's
    /// version, OS and device stay readable even in a one-user group.
    func testOccurrenceRowsStayVisibleUnderTheFloor() async throws {
        try await insertCrash(appVersion: "3.2.1", installToken: UUID())
        let html = try await groupPage(cookie: try await login())
        XCTAssertTrue(html.contains(Self.flooredBar))
        XCTAssertTrue(html.contains(#"<td class="mono">3.2.1</td>"#))
        XCTAssertTrue(html.contains("<td>iPhone15,3</td>"))
    }
}
