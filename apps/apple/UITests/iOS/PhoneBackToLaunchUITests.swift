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

        let card = element("live.launch", in: app)
        scrollFullyIntoView(card, in: app, column: 0.1)
        let distance = element("launch.distance", in: app)
        XCTAssertTrue(distance.waitForExistence(timeout: 15))
        waitForLabel(element("launch.bearing", in: app), "Launch · 270°", timeout: 30)
        XCTAssertTrue(element("launch.notForNavigation", in: app).exists)
        waitForLabelPrefix(element("launch.timeHome", in: app), "Home in")
        attachScreenshot("back to launch")
        endSession(app)
        leaveSavedSession(app)
    }
}
