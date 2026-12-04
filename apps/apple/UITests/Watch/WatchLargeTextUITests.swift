import XCTest

/// The session pages at the largest accessibility text size. Regression checks from the
/// design review: the hero number shrank to the rows' size and lost its title, so the page
/// had no hierarchy.
final class WatchLargeTextUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    func testHeroStaysLargerThanRowsAtLargestTextSize() {
        let app = launchDemoApp(extraArguments: [
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
        ])
        let kayak = app.buttons["sport.kayak"]
        XCTAssertTrue(kayak.waitForExistence(timeout: 15))
        scrollTo(kayak, in: app)
        kayak.tap()
        let hero = app.staticTexts["metric.speed"]
        XCTAssertTrue(hero.waitForExistence(timeout: 15))
        sleep(1)
        attachScreenshot("metrics at AX5")

        // Pages: controls, metrics, strokes, map. Metrics opens first.
        let screen = app.windows.firstMatch.frame
        XCTAssertTrue(screen.contains(hero.frame), "hero \(hero.frame) off screen \(screen)")
        let distance = app.staticTexts["field.Distance"]
        XCTAssertTrue(distance.waitForExistence(timeout: 5))
        assertLarger(hero, than: distance)
        // The first row is on screen with the hero; the rest may scroll below.
        XCTAssertTrue(screen.contains(distance.frame), "first row \(distance.frame) off screen \(screen)")
        let avg = app.staticTexts["field.Avg"]
        XCTAssertTrue(avg.exists, "Avg is on the page, scrolled or not")
        assertLarger(hero, than: avg)
        // The lowest row can be scrolled into view (the page scrolls rather than clipping).
        let heartRate = app.staticTexts["field.HR"]
        XCTAssertTrue(heartRate.waitForExistence(timeout: 5))
        scrollTo(heartRate, in: app)
        XCTAssertTrue(screen.contains(heartRate.frame), "HR \(heartRate.frame) not reachable in \(screen)")
        attachScreenshot("metrics at AX5, scrolled")

        // The strokes page keeps its hero too.
        goToPage(3, app)
        let rate = element("metric.strokeRate", in: app)
        XCTAssertTrue(rate.waitForExistence(timeout: 10))
        let strokes = app.staticTexts["field.Strokes"]
        XCTAssertTrue(strokes.waitForExistence(timeout: 5))
        sleep(1)
        attachScreenshot("strokes at AX5")
        assertLarger(rate, than: strokes)

        endWatchSession(app)
    }

    /// Text frames are their line height, so a taller frame is a larger font.
    private func assertLarger(
        _ hero: XCUIElement, than row: XCUIElement, file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertGreaterThan(
            hero.frame.height, row.frame.height * 1.1,
            "hero \(hero.identifier) \(hero.frame) is not larger than \(row.identifier) \(row.frame)",
            file: file, line: line)
    }
}
