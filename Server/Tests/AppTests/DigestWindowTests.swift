import DebrisModels
import XCTVapor

@testable import App

/// The digest compares two equal, complete 7-day weeks. It used to split a
/// 14-day fetch at today−7, putting 8 days in "this week" and 6 in "prior"
/// while its crash-free rates covered 7; then it counted today, a day still
/// filling, as part of this week.
final class DigestWindowTests: DashboardTestCase {
    func testWeeksAreSevenCompleteDaysEach() async throws {
        // This week: today−1 and today−7. Prior week: today−8 and today−14.
        // Today (still filling) and today−15 fall outside both.
        for daysAgo in [0, 1, 7, 8, 14, 15] {
            try await insertCrash(daysAgo: daysAgo)
        }
        let cookie = try await login()
        let html = try await page("/dashboard/digest", cookie: cookie)

        XCTAssertTrue(html.contains("2 this week, 2 the week before"), html)
    }

    func testNewGroupsCountFirstSeenWithinTheSevenDays() async throws {
        // SIGSEGV first seen on today−7 (new); SIGABRT first seen on today−8
        // (prior week), seen again today−1 — not new. SIGBUS first seen
        // today belongs to next week's digest.
        try await insertCrash(daysAgo: 7, signal: 11)
        try await insertCrash(daysAgo: 8, signal: 6)
        try await insertCrash(daysAgo: 1, signal: 6)
        try await insertCrash(daysAgo: 0, signal: 10)
        let cookie = try await login()
        let html = try await page("/dashboard/digest", cookie: cookie)

        XCTAssertTrue(html.contains("1 first seen this week"), html)
    }

    func testWindowLabelsMatchTheDaysCounted() async throws {
        let cookie = try await login()
        let html = try await page("/dashboard/digest", cookie: cookie)

        let format = Date.ISO8601FormatStyle(dateSeparator: .dash).year().month().day()
        func day(_ ago: Int) -> String { TestFixtures.utcDay(daysAgo: ago).formatted(format) }
        XCTAssertTrue(html.contains("\(day(7)) to \(day(1)), compared with \(day(14)) to \(day(8))"), html)
    }
}
