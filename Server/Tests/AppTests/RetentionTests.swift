import XCTest

@testable import App

/// Pure-function tests for RETENTION_MONTHS parsing — no application or
/// database involved.
final class RetentionTests: XCTestCase {
    func testUnsetUsesDefault() {
        XCTAssertEqual(Retention.months(fromEnvironment: nil), Retention.defaultMonths)
        XCTAssertEqual(Retention.defaultMonths, 6)
        XCTAssertEqual(Retention.daysPerMonth, 30)
    }

    func testExplicitValueParses() {
        XCTAssertEqual(Retention.months(fromEnvironment: "1"), 1)
        XCTAssertEqual(Retention.months(fromEnvironment: "24"), 24)
        XCTAssertEqual(Retention.months(fromEnvironment: " 12 "), 12)
    }

    func testOutOfRangeClamps() {
        // There is no disable value: 0 and negatives clamp up to one month,
        // oversized values clamp down to two years.
        XCTAssertEqual(Retention.months(fromEnvironment: "0"), 1)
        XCTAssertEqual(Retention.months(fromEnvironment: "-7"), 1)
        XCTAssertEqual(Retention.months(fromEnvironment: "25"), 24)
        XCTAssertEqual(Retention.months(fromEnvironment: "1000"), 24)
    }

    func testUnparseableValuesFallBackToDefault() {
        XCTAssertEqual(Retention.months(fromEnvironment: ""), Retention.defaultMonths)
        XCTAssertEqual(Retention.months(fromEnvironment: "six"), Retention.defaultMonths)
        XCTAssertEqual(Retention.months(fromEnvironment: "6.5"), Retention.defaultMonths)
    }
}
