import XCTest

/// The sailing sport page on the watch. With `-demoTacks` the demo boat beats upwind
/// (wind from north, a tack every 31 s), so the wind estimate appears about a minute in.
final class WatchSailingUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    func testSailingPageShowsWindVMGAndTacks() {
        let app = launchDemoApp(extraArguments: ["-demoTacks"])
        let sailing = app.buttons["sport.sailing"]
        XCTAssertTrue(sailing.waitForExistence(timeout: 15))
        sailing.tap()
        XCTAssertTrue(app.staticTexts["metric.speed"].waitForExistence(timeout: 15))

        // Pages: controls, metrics, sailing, back to launch, windward mark, map.
        goToPage(3, app)
        XCTAssertTrue(element("page.sailing", in: app).waitForExistence(timeout: 10))
        attachScreenshot("1 sailing before an estimate")
        // Regression check from the design review: before an estimate the page says when
        // the wind comes, rather than showing a lone dash for VMG.
        let empty = element("sailing.empty", in: app)
        XCTAssertTrue(empty.waitForExistence(timeout: 5))
        XCTAssertTrue(empty.label.contains("Sail both tacks to estimate wind."), "empty state: \(empty.label)")
        XCTAssertFalse(app.staticTexts["metric.vmg"].exists)
        // Only the axis is known live: both ends, and one maneuver count.
        let wind = app.staticTexts["field.Wind axis"]
        waitFor(wind, label: "(00[0-5]|35[5-9])°/(17[5-9]|18[0-5])°", timeout: 120, app: app)
        let maneuvers = app.staticTexts["field.Tacks/gybes"]
        waitFor(maneuvers, label: "[1-9][0-9]*", timeout: 30, app: app)
        XCTAssertEqual(app.staticTexts["metric.vmg"].label, "VMG")
        XCTAssertFalse(empty.exists)
        XCTAssertFalse(app.staticTexts["field.Tacks"].exists)
        attachScreenshot("2 sailing with wind")

        goToPage(6, app)
        XCTAssertTrue(app.otherElements["page.map"].waitForExistence(timeout: 10))
        // Returning through the scrolling mark and launch pages can take more than
        // one drag per page. Verify the metrics stop before the final swipe.
        goToPage(2, app)
        XCTAssertTrue(app.staticTexts["metric.speed"].waitForExistence(timeout: 5))
        goToPage(1, app)
        app.buttons["control.end"].tap()
        let confirm = app.buttons["control.endConfirm"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 10))
        confirm.tap()
        let done = app.buttons["summary.done"]
        XCTAssertTrue(done.waitForExistence(timeout: 20))
        let tacks = app.staticTexts["field.Tacks/gybes"]
        scrollTo(tacks, in: app)
        XCTAssertNotEqual(tacks.label, "0")
        attachScreenshot("3 summary")
        scrollTo(done, in: app)
        done.tap()
    }

    /// Waits for the label to match; on a timeout, attaches a screenshot and the element
    /// tree first (QA-01: `field.Wind axis` once went missing and did not reproduce).
    private func waitFor(
        _ element: XCUIElement, label pattern: String, timeout: TimeInterval, app: XCUIApplication,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label MATCHES %@", pattern), object: element)
        let result = XCTWaiter().wait(for: [expectation], timeout: timeout)
        // `element.identifier` would resolve a missing element and stop the test before the
        // attachments are saved; the query description does not.
        if result != .completed { attachDiagnostics("\(element.description) timeout", app: app) }
        XCTAssertEqual(
            result, .completed,
            "\(element) never matched \(pattern); last label: \(element.exists ? element.label : "missing")",
            file: file, line: line)
    }
}
