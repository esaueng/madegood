import XCTest

/// Back to launch on the iPhone's own recording (#248). The demo heads east, so launch is
/// due west.
final class PhoneBackToLaunchUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    func testBackToLaunchCard() {
        let app = launchDemoApp(extraArguments: ["-app.appearance", "light"])
        let start = app.buttons["sport.kayak"]
        XCTAssertTrue(start.waitForExistence(timeout: 15))
        // The pinned tab bar can cover the card while SwiftUI still calls it hittable.
        for _ in 0..<6 where start.frame.maxY > app.tabBars.firstMatch.frame.minY - 12 {
            let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.51))
            let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
            from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.15)
        }
        start.tap()
        XCTAssertTrue(element("metric.speed", in: app).waitForExistence(timeout: 15))

        // Straight after the headline metrics, above More metrics (BTL-10).
        let card = element("live.launch", in: app)
        XCTAssertTrue(card.waitForExistence(timeout: 15))
        let more = app.buttons["More metrics"].firstMatch
        if more.exists { XCTAssertLessThan(card.frame.minY, more.frame.minY, "card below More metrics") }
        scrollFullyIntoView(card, in: app, column: 0.1)
        let distance = element("launch.distance", in: app)
        XCTAssertTrue(distance.waitForExistence(timeout: 15))
        // The bearing always says "true", and the arrow mode is spoken with it (BTL-1).
        waitForValue(element("launch.bearing", in: app), "270 degrees true, arrow relative to your course")
        XCTAssertTrue(element("launch.notForNavigation", in: app).exists)
        // Launch is behind a boat heading east; units are spoken in full.
        waitForValue(distance, ".*, launch (astern|1[5-9][0-9] degrees to (port|starboard))", matches: true)
        XCTAssertTrue(
            ["meters", "kilometers"].contains { (distance.value as? String)?.contains($0) == true },
            "distance: \(String(describing: distance.value))")
        waitForValue(element("launch.timeHome", in: app), "minute", contains: true)
        attachScreenshot("back to launch")
        endSession(app)
        leaveSavedSession(app)
    }

    private func waitForValue(
        _ element: XCUIElement, _ value: String, contains: Bool = false, matches: Bool = false,
        timeout: TimeInterval = 30
    ) {
        let format = matches ? "value MATCHES %@" : contains ? "value CONTAINS %@" : "value == %@"
        let predicate = NSPredicate(format: format, value)
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        XCTAssertEqual(
            XCTWaiter().wait(for: [expectation], timeout: timeout), .completed,
            "\(element) never had value \(value); last: \(String(describing: element.value))")
    }
}
