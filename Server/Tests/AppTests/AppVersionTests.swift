import XCTest

@testable import App

final class AppVersionTests: XCTestCase {
    func testNumericSegmentsCompareNumerically() {
        XCTAssertEqual(AppVersion.compare("1.2.10", "1.2.9"), .orderedDescending)
        XCTAssertEqual(AppVersion.compare("1.10", "1.9"), .orderedDescending)
        XCTAssertEqual(AppVersion.compare("1.2.9", "1.2.10"), .orderedAscending)
        XCTAssertEqual(AppVersion.compare("2.0", "10.0"), .orderedAscending)
    }

    func testPaddingMakesTrailingZeroSegmentsEqual() {
        XCTAssertEqual(AppVersion.compare("1.2", "1.2.0"), .orderedSame)
        XCTAssertEqual(AppVersion.compare("2.0", "2.0"), .orderedSame)
        XCTAssertEqual(AppVersion.compare("2.0.0", "2"), .orderedSame)
    }

    func testLeadingZerosParseNumerically() {
        XCTAssertEqual(AppVersion.compare("007", "7"), .orderedSame)
        XCTAssertEqual(AppVersion.compare("1.007", "1.8"), .orderedAscending)
    }

    func testNonNumericSegmentsFallBackToLexicographic() {
        // "2b" vs "2": non-numeric pair, "2" < "2b".
        XCTAssertEqual(AppVersion.compare("1.2b", "1.2"), .orderedDescending)
        XCTAssertEqual(AppVersion.compare("abc", "abd"), .orderedAscending)
        // Documented quirk: pre-release suffixes sort after release.
        XCTAssertEqual(AppVersion.compare("2.0-beta", "2.0"), .orderedDescending)
    }

    func testIsNewerIsStrict() {
        XCTAssertTrue(AppVersion.isNewer("1.0.1", than: "1.0.0"))
        XCTAssertFalse(AppVersion.isNewer("1.0.0", than: "1.0.0"))
        XCTAssertFalse(AppVersion.isNewer("1.0.0", than: "1.0"))
        XCTAssertFalse(AppVersion.isNewer("1.0.0", than: "1.0.1"))
    }
}
