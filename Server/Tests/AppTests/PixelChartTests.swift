import XCTest

@testable import App

/// The pixel charts' arithmetic: the waffle's hundred cells and the debris
/// field's unit per pixel. (Sparklines are covered in TrendTests.)
final class PixelChartTests: XCTestCase {
    func cellCount(_ svg: String) -> Int {
        svg.components(separatedBy: "<rect ").count - 1
    }

    func testWaffleAlwaysDrawsAHundredCells() {
        let svg = SVGChart.waffle([
            .init(label: "18", count: 3), .init(label: "17", count: 3), .init(label: "16", count: 3),
        ])
        XCTAssertEqual(cellCount(svg), 100)
        // Largest remainder: 33.3 each, and the one spare cell goes to the
        // first, so the legend still sums to 100.
        XCTAssertTrue(svg.contains(#"<span class="pct">34%</span>"#))
        XCTAssertEqual(svg.components(separatedBy: #"<span class="pct">33%</span>"#).count - 1, 2)
    }

    func testWaffleFoldsTheTailIntoOther() {
        let bars = (1...6).map { SVGChart.Bar(label: "v\($0)", count: 10) }
        let svg = SVGChart.waffle(bars)
        XCTAssertEqual(cellCount(svg), 100)
        XCTAssertTrue(svg.contains(#"<span class="name">Other</span><span class="pct">33%</span>"#))
        XCTAssertFalse(svg.contains("v5"))
    }

    func testWaffleNeverPrintsZeroForASliceWithReports() {
        let svg = SVGChart.waffle([.init(label: "big", count: 999), .init(label: "tiny", count: 1)])
        XCTAssertEqual(cellCount(svg), 100)
        XCTAssertTrue(svg.contains(#"<span class="name">tiny</span><span class="pct">&lt;1%</span>"#))
        XCTAssertFalse(svg.contains(">0%<"))
    }

    func testWaffleWithNoReportsIsTheEmptyState() {
        XCTAssertEqual(SVGChart.waffle([.init(label: "x", count: 0)]), #"<p class="empty">No data yet</p>"#)
    }

    func testFragmentUnitIsTheSmallestRoundNumberThatFits() {
        XCTAssertEqual(SVGChart.fragmentUnit(peak: 8, maxRows: 8), 1)
        XCTAssertEqual(SVGChart.fragmentUnit(peak: 9, maxRows: 8), 2)
        XCTAssertEqual(SVGChart.fragmentUnit(peak: 41, maxRows: 8), 10)
        XCTAssertEqual(SVGChart.fragmentUnit(peak: 1000, maxRows: 8), 150)
    }

    /// Today's top piece is the loose one, slipped half a pixel; a day with
    /// no reports is a flat mark, not a gap.
    func testFragmentsMarkTodayAndZeroDays() {
        let svg = SVGChart.fragments([
            .init(label: "Dec 13", count: 2), .init(label: "Dec 14", count: 0), .init(label: "Dec 15", count: 1),
        ])
        XCTAssertEqual(svg.components(separatedBy: #"class="frag loose""#).count - 1, 1)
        XCTAssertTrue(svg.contains(#"class="frag-zero""#))
        XCTAssertTrue(svg.contains("<title>today so far: 1</title>"))
        XCTAssertTrue(svg.contains(#"<i></i>1 report"#))
    }
}
