import XCTest

@testable import App

/// Formula injection through CSV exports: app versions and build numbers
/// are attacker-controlled via the public ingest key.
final class CSVFieldTests: XCTestCase {
    func testEveryOWASPTriggerIsNeutralized() {
        for trigger in ["=", "+", "-", "@", "\t", "\r"] {
            let field = ExportsController.csvField("\(trigger)HYPERLINK(\"https://evil\")")
            XCTAssertTrue(
                field.hasPrefix("'") || field.hasPrefix("\"'"),
                "\(trigger.debugDescription) must not lead the cell: \(field.debugDescription)")
        }
    }

    func testTabAndCarriageReturnAreGuardedAndQuoted() {
        XCTAssertEqual(ExportsController.csvField("\t=1+1"), "'\t=1+1")
        // \r also forces RFC 4180 quoting.
        XCTAssertEqual(ExportsController.csvField("\r=1+1"), "\"'\r=1+1\"")
    }

    func testPlainValuesPassThrough() {
        XCTAssertEqual(ExportsController.csvField("1.2.0"), "1.2.0")
        XCTAssertEqual(ExportsController.csvField("a,b"), "\"a,b\"")
    }

    /// "\r\n" is one Swift `Character`, equal to neither "\r" nor "\n".
    /// Both guards used to miss it: the row broke and "=…" started a cell.
    func testCRLFIsGuardedAndQuoted() {
        XCTAssertEqual(ExportsController.csvField("\r\n=1+1"), "\"'\r\n=1+1\"")
        XCTAssertEqual(ExportsController.csvField("1.0\r\n=1+1"), "\"1.0\r\n=1+1\"")
    }

    func testLeadingLineFeedAndFullWidthTriggersAreGuarded() {
        XCTAssertEqual(ExportsController.csvField("\n=1+1"), "\"'\n=1+1\"")
        XCTAssertEqual(ExportsController.csvField("\u{FF1D}1+1"), "'\u{FF1D}1+1")
    }

    /// A trigger hidden behind a combining mark is still the first scalar.
    func testTriggerWithCombiningMarkIsGuarded() {
        XCTAssertEqual(ExportsController.csvField("=\u{0301}1+1"), "'=\u{0301}1+1")
    }

    /// A quote with a combining mark is one grapheme; Foundation's
    /// `replacingOccurrences` didn't double it, so it closed the field early
    /// and what followed the comma became a cell of its own.
    func testQuoteWithCombiningMarkIsDoubled() {
        let field = ExportsController.csvField("x\"\u{0301},=1+1")
        XCTAssertEqual(field, "\"x\"\"\u{0301},=1+1\"")
        let quotes = field.unicodeScalars.filter { $0 == "\"" }.count
        XCTAssertEqual(quotes, 4, "two wrapping quotes and one doubled quote")
    }
}
