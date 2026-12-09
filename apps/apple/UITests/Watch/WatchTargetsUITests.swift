import XCTest

/// Paddling targets on the watch (docs/metrics.md, "Paddling targets"): with a stroke rate
/// range below the demo's 64 SPM, the strokes page shows "High" once the rate has settled
/// and held, at the default and the largest text size, and the speed's "High" is spoken
/// with its value.
final class WatchTargetsUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    func testStrokeRateTarget() {
        for size in [nil, "UICTContentSizeCategoryAccessibilityXXXL"] {
            let app = launchDemoApp(
                extraArguments: [
                    "-settings.targetStrokeRate.kayak", "50,58", "-settings.targetSpeed.kayak", "1.5,2",
                ] + (size.map { ["-UIPreferredContentSizeCategoryName", $0] } ?? []))
            let kayak = app.buttons["sport.kayak"]
            XCTAssertTrue(kayak.waitForExistence(timeout: 15))
            scrollTo(kayak, in: app)
            kayak.tap()
            XCTAssertTrue(app.staticTexts["metric.speed"].waitForExistence(timeout: 15))

            goToPage(3, app)
            // Any type: with the badge beside it the combined element is no longer plain text.
            let rate = element("metric.strokeRate", in: app)
            XCTAssertTrue(rate.waitForExistence(timeout: 10))
            let high = NSPredicate(format: "value ENDSWITH %@", ", Above target")
            XCTAssertEqual(
                XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: high, object: rate)], timeout: 45),
                .completed, "stroke rate never showed its target; last value: \(rate.value ?? "missing")")
            // The speed's target is spoken with its value, one element (review finding 5).
            let speed = app.staticTexts["field.Speed"]
            let spoken = NSPredicate(format: "value == %@", "Above target")
            XCTAssertEqual(
                XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: spoken, object: speed)], timeout: 20),
                .completed, "speed target not spoken; value: \(speed.value ?? "missing")")
            XCTAssertTrue(speed.label.hasSuffix(" km/h"), speed.label)
            attachScreenshot("targets \(size == nil ? "default" : "largest") text")
            app.terminate()
        }
    }
}
