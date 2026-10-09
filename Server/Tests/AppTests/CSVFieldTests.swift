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
}
