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

        // Pages: controls, metrics, strokes, back to launch, map. Metrics opens first.
        let screen = app.windows.firstMatch.frame
        XCTAssertTrue(screen.contains(hero.frame), "hero \(hero.frame) off screen \(screen)")
        let distance = app.staticTexts["field.Distance"]
        XCTAssertTrue(distance.waitForExistence(timeout: 5))
        assertLarger(hero, than: distance)
        // The first row is on screen with the hero; the rest may scroll below.
        XCTAssertTrue(screen.contains(distance.frame), "first row \(distance.frame) off screen \(screen)")
        let avg = app.staticTexts["field.Avg"]
        XCTAssertFalse(avg.exists)
        // The lowest row can be scrolled into view (the page scrolls rather than clipping).
        let heartRate = app.staticTexts["field.HR"]
        XCTAssertTrue(heartRate.waitForExistence(timeout: 5))
        scrollTo(heartRate, in: app)
        XCTAssertTrue(screen.contains(heartRate.frame), "HR \(heartRate.frame) not reachable in \(screen)")
        attachScreenshot("metrics at AX5, scrolled")

        let more = app.buttons["metrics.switch"]
        scrollTo(more, in: app)
        more.tap()
        XCTAssertTrue(avg.waitForExistence(timeout: 5))
        scrollTo(hero, in: app)
        assertLarger(hero, than: avg)
        scrollTo(more, in: app)
        more.tap()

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

    /// A lap at the largest size: the lap gets its own line and the hero keeps its title.
    func testLapKeepsHeroTitleAtLargestTextSize() {
        let app = launchDemoApp(extraArguments: [
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
        ])
        let kayak = app.buttons["sport.kayak"]
        XCTAssertTrue(kayak.waitForExistence(timeout: 15))
        scrollTo(kayak, in: app)
        kayak.tap()
        let hero = app.staticTexts["metric.speed"]
        XCTAssertTrue(hero.waitForExistence(timeout: 15))
        let title = app.staticTexts["metric.title"]
        XCTAssertEqual(title.label, "Speed")

        goToPage(1, app)
        let lap = app.buttons["control.lap"]
        XCTAssertTrue(lap.waitForExistence(timeout: 10))
        lap.tap()
        goToPage(2, app)
        XCTAssertTrue(hero.waitForExistence(timeout: 10))
        let lapLabel = app.staticTexts["metric.lap"]
        XCTAssertTrue(lapLabel.waitForExistence(timeout: 10))
        XCTAssertEqual(lapLabel.label, "Lap 2")
        XCTAssertTrue(title.exists, "the hero lost its title to the lap")
        XCTAssertEqual(title.label, "Speed")
        let screen = app.windows.firstMatch.frame
        for element in [title, lapLabel, hero] {
            XCTAssertTrue(screen.contains(element.frame), "\(element.identifier) \(element.frame) off screen")
        }
        // Its own line: below the title (not beside the timer, where it was cut off), above
        // the hero.
        XCTAssertGreaterThanOrEqual(lapLabel.frame.minY, title.frame.maxY - 1, "lap \(lapLabel.frame) not below the title \(title.frame)")
        XCTAssertLessThan(lapLabel.frame.maxY, hero.frame.minY + 1, "lap below the hero")
        attachScreenshot("lap at AX5")
        endWatchSession(app)
    }

    /// A hero too wide for one line at its smallest size wraps onto a second line rather
    /// than being cut off. On a 40 mm watch a long always-on time ("20 h 59 min") is that
    /// wide; on the 46 mm test watch it fits, so a wider fixed debug value stands in.
    func testWideHeroWrapsAtLargestTextSize() {
        let app = launchDemoApp(extraArguments: [
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
            "-uiTestHeroValue", "120 h 59 min 59 s",
        ])
        let kayak = app.buttons["sport.kayak"]
        XCTAssertTrue(kayak.waitForExistence(timeout: 15))
        scrollTo(kayak, in: app)
        kayak.tap()
        let hero = app.staticTexts["metric.speed"]
        XCTAssertTrue(hero.waitForExistence(timeout: 15))
        XCTAssertEqual(hero.label, "120 h 59 min 59 s")
        let distance = app.staticTexts["field.Distance"]
        XCTAssertTrue(distance.waitForExistence(timeout: 5))
        sleep(1)
        attachScreenshot("wide hero at AX5")
        let screen = app.windows.firstMatch.frame
        XCTAssertTrue(screen.contains(hero.frame), "hero \(hero.frame) runs off \(screen)")
        // Two lines: a single line, even at the largest hero size, is under twice a row.
        XCTAssertGreaterThan(
            hero.frame.height, distance.frame.height * 2,
            "hero \(hero.frame) is one line (row \(distance.frame)), so it was cut off or shrunk")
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
