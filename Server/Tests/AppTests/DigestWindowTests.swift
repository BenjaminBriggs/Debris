import DebrisModels
import XCTVapor

@testable import App

/// The digest compares two equal 7-day weeks. It used to split a 14-day
/// fetch at today−7, putting 8 days in "this week" and 6 in "prior" while
/// its crash-free rates covered 7.
final class DigestWindowTests: DashboardTestCase {
    func testWeeksAreSevenDaysEachAtTheDay7Boundary() async throws {
        // This week: today and today−6. Prior week: today−7 and today−13.
        // today−14 falls outside both.
        for daysAgo in [0, 6, 7, 13, 14] {
            try await insertCrash(daysAgo: daysAgo)
        }
        let cookie = try await login()
        let html = try await page("/dashboard/digest", cookie: cookie)

        XCTAssertTrue(html.contains("2 this week · 2 prior week"), html)
    }

    func testNewGroupsCountFirstSeenWithinTheSevenDays() async throws {
        // SIGSEGV first seen on today−6 (new); SIGABRT first seen on today−7
        // (prior week), seen again today — not new.
        try await insertCrash(daysAgo: 6, signal: 11)
        try await insertCrash(daysAgo: 7, signal: 6)
        try await insertCrash(daysAgo: 0, signal: 6)
        let cookie = try await login()
        let html = try await page("/dashboard/digest", cookie: cookie)

        XCTAssertTrue(html.contains("1 first seen this week"), html)
    }

    func testWindowLabelsMatchTheDaysCounted() async throws {
        let cookie = try await login()
        let html = try await page("/dashboard/digest", cookie: cookie)

        let format = Date.ISO8601FormatStyle(dateSeparator: .dash).year().month().day()
        func day(_ ago: Int) -> String { TestFixtures.utcDay(daysAgo: ago).formatted(format) }
        XCTAssertTrue(html.contains("Last 7 days (\(day(6)) – \(day(0)))"), html)
        XCTAssertTrue(html.contains("vs the prior 7 (\(day(13)) – \(day(7)))"), html)
    }
}
