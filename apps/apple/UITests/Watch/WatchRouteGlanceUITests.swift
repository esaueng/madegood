import XCTest

/// The route the iPhone is following, on the watch (#381), from the glances the demo sends
/// as the phone would (`-demoRouteGlance`, Debug builds, no phone): the next waypoint with
/// bearing, distance, cross-track error and ETA, then off course with the side to steer and
/// its haptic, then the arrival at WP2 with its haptic. "Not for navigation" throughout.
final class WatchRouteGlanceUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    func testGlanceFromTheStartScreenWithAlarms() {
        let app = launchDemoApp(extraArguments: ["-demoRouteGlance"])
        let card = element("route.card", in: app)
        XCTAssertTrue(card.waitForExistence(timeout: 15))
        XCTAssertTrue(card.label.contains("Demo follow"), card.label)
        card.tap()

        let waypoint = app.staticTexts["route.waypoint"]
        XCTAssertTrue(waypoint.waitForExistence(timeout: 10))
        XCTAssertTrue(element("route.bearing", in: app).exists)
        XCTAssertTrue(element("route.distance", in: app).exists)
        XCTAssertTrue(element("route.crossTrack", in: app).exists)
        XCTAssertTrue(element("route.eta", in: app).exists)
        XCTAssertTrue(element("route.notForNavigation", in: app).exists)
        attachScreenshot("1 next waypoint")

        // Off course to the north of an eastbound leg: steer starboard, one haptic.
        let alarm = element("route.alarm", in: app)
        XCTAssertTrue(alarm.waitForExistence(timeout: 15))
        XCTAssertTrue(alarm.label.hasPrefix("Off course"), alarm.label)
        XCTAssertTrue(alarm.label.hasSuffix("steer stbd"), alarm.label)
        XCTAssertTrue(element("route.crossTrack", in: app).label.contains("stbd"))
        XCTAssertTrue(element("route.notForNavigation", in: app).exists)
        waitForLabel(element("route.hapticsPlayed", in: app), "1", timeout: 5)
        attachScreenshot("2 off course")

        // Arrived at WP2: on to WP3, a second haptic, no alarm on screen.
        waitForLabel(waypoint, "To WP3", timeout: 15)
        XCTAssertTrue(element("route.bearing", in: app).label.contains("000°T"))
        XCTAssertFalse(alarm.exists)
        waitForLabel(element("route.hapticsPlayed", in: app), "2", timeout: 5)
        XCTAssertTrue(element("route.notForNavigation", in: app).exists)
        attachScreenshot("3 next leg")
    }

    /// During a session the glance is a page of its own, after the sport's pages.
    func testGlanceIsASessionPage() {
        let app = launchDemoApp(extraArguments: ["-demoRouteGlance"])
        XCTAssertTrue(element("route.card", in: app).waitForExistence(timeout: 15))
        let sailing = app.buttons["sport.sailing"]
        scrollTo(sailing, in: app)
        sailing.tap()
        XCTAssertTrue(app.staticTexts["metric.speed"].waitForExistence(timeout: 15))
        // Pages: controls, metrics, sailing, back to launch, windward mark, route, map.
        goToPage(6, app)
        XCTAssertTrue(app.staticTexts["route.waypoint"].waitForExistence(timeout: 10))
        XCTAssertTrue(element("route.notForNavigation", in: app).exists)
        attachScreenshot("route page")
        endWatchSession(app)
    }
}
