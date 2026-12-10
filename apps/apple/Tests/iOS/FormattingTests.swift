import XCTest

@testable import MadeGood

final class FormattingTests: XCTestCase {
    /// Regression (QA-02): History totals split "24.2" / "km" across lines at the largest
    /// text size. Only the space after each separator may break.
    func testMetricLineBreaksOnlyBetweenMetrics() {
        let line = Formatting.metricLine(["3 sessions", "24.2 km", Formatting.duration(6_360)])
        XCTAssertEqual(line, "3\u{00A0}sessions\u{00A0}· 24.2\u{00A0}km\u{00A0}· 1\u{00A0}h\u{00A0}46\u{00A0}min")
        XCTAssertEqual(line.replacingOccurrences(of: "\u{00A0}", with: " "), "3 sessions · 24.2 km · 1 h 46 min")
        XCTAssertEqual(Formatting.metricLine(["1 session"]), "1\u{00A0}session")
        XCTAssertEqual(Formatting.metricLine([]), "")
        // A word phrase keeps its breakable space so it can wrap at the largest text size.
        XCTAssertEqual(
            Formatting.metricLine(["1 session", "1 awaiting metrics"]),
            "1\u{00A0}session\u{00A0}· 1\u{00A0}awaiting metrics")
    }

    /// Review of #307: a logbook filter of `Double.greatestFiniteMagnitude` minutes became an
    /// infinite moving time, and `Int(_:)` in the formatters trapped on it.
    func testDurationsSurviveNonFiniteAndHugeValues() {
        for value in [TimeInterval.infinity, -.infinity, .nan] {
            XCTAssertEqual(Formatting.duration(value), "–")
            XCTAssertEqual(Formatting.elapsed(value), "–")
        }
        let huge = Formatting.duration(.greatestFiniteMagnitude)
        XCTAssertEqual(huge, Formatting.duration(Formatting.maximumSeconds))
        XCTAssertEqual(Formatting.elapsed(.greatestFiniteMagnitude), Formatting.elapsed(Formatting.maximumSeconds))
        XCTAssertEqual(Formatting.duration(-5), "0 s")
        XCTAssertEqual(Formatting.duration(3_900), "1 h 5 min")
        XCTAssertEqual(Formatting.elapsed(3_725.9), "1:02:05")
    }
}
