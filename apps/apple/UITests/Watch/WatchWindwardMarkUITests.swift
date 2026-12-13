import XCTest

/// The sailing windward mark page (docs/metrics.md "Windward mark and laylines"): ping a
/// mark, say where the wind is from, read distance and bearing to it, and move or clear it
/// through the wet-hands confirmations. The demo boat sails east without tacking, so the
/// mark falls astern and there is no wind estimate: no layline, with the reason.
final class WatchWindwardMarkUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    func testPingMoveAndClearTheMark() {
        let app = launchDemoApp()
        let sailing = app.buttons["sport.sailing"]
        XCTAssertTrue(sailing.waitForExistence(timeout: 15))
        sailing.tap()
        XCTAssertTrue(app.staticTexts["metric.speed"].waitForExistence(timeout: 15))

        // Pages: controls, metrics, sailing, back to launch, windward mark, map.
        goToPage(5, app)
        XCTAssertTrue(element("mark.title", in: app).waitForExistence(timeout: 10))
        XCTAssertTrue(element("mark.empty", in: app).exists)
        XCTAssertTrue(element("mark.notForNavigation", in: app).exists)
        attachScreenshot("1 no mark")

        // A first ping needs no question; then the wind is asked, and can be skipped.
        let ping = app.buttons["mark.ping"]
        XCTAssertTrue(ping.waitForExistence(timeout: 5))
        ping.tap()
        skipTheWind(app)
        let distance = app.staticTexts["mark.distance"]
        XCTAssertTrue(distance.waitForExistence(timeout: 20))
        XCTAssertTrue(element("mark.notForNavigation", in: app).exists)
        // Astern of an eastbound boat: about 270° true, spoken relative to the course.
        waitFor(app.staticTexts["mark.bearing"], value: "2[5-9][0-9] degrees true.*", timeout: 30)
        waitFor(distance, value: ".*, mark (behind you|1[5-9][0-9] degrees (left|right) of your course).*", timeout: 30)
        let layline = element("mark.layline", in: app)
        XCTAssertTrue(layline.exists)
        XCTAssertTrue((layline.value as? String ?? "").contains("No layline"), "\(String(describing: layline.value))")
        attachScreenshot("2 mark astern")

        // Pinging again asks first; Keep leaves the mark where it was.
        scrollTo(app.buttons["mark.ping"], in: app)
        app.buttons["mark.ping"].tap()
        let keep = app.buttons["mark.moveKeep"]
        XCTAssertTrue(keep.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["mark.moveConfirm"].exists)
        attachScreenshot("3 move the mark")
        keep.tap()
        XCTAssertTrue(distance.waitForExistence(timeout: 5))

        // Clearing asks too; confirming returns to the empty page.
        scrollTo(app.buttons["mark.clear"], in: app)
        app.buttons["mark.clear"].tap()
        let confirm = app.buttons["mark.clearConfirm"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        attachScreenshot("4 clear the mark")
        confirm.tap()
        XCTAssertTrue(element("mark.empty", in: app).waitForExistence(timeout: 10))
        XCTAssertFalse(distance.exists)

        endWatchSession(app)
    }

    /// At the largest text size the bearing and "Not for navigation" stay on the first
    /// screen with the distance, as on back to launch, and the ping button is reachable.
    func testMarkPageAtLargestTextSize() {
        let app = launchDemoApp(extraArguments: [
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
        ])
        let sailing = app.buttons["sport.sailing"]
        XCTAssertTrue(sailing.waitForExistence(timeout: 15))
        scrollTo(sailing, in: app)
        sailing.tap()
        XCTAssertTrue(app.staticTexts["metric.speed"].waitForExistence(timeout: 15))
        goToPage(5, app)
        let ping = app.buttons["mark.ping"]
        XCTAssertTrue(ping.waitForExistence(timeout: 10))
        attachScreenshot("no mark at AX5")
        scrollTo(ping, in: app)
        ping.tap()
        skipTheWind(app)
        let bearing = app.staticTexts["mark.bearing"]
        waitFor(bearing, value: "2[5-9][0-9] degrees true.*", timeout: 30)
        // Back to the top of the page.
        app.swipeDown()
        let label = element("mark.notForNavigation", in: app)
        XCTAssertTrue(label.exists)
        attachScreenshot("mark at AX5")
        let screen = app.windows.firstMatch.frame
        XCTAssertTrue(screen.contains(label.frame), "\(label.frame) off screen \(screen)")
        XCTAssertTrue(screen.contains(bearing.frame), "bearing \(bearing.frame) off screen \(screen)")
        endWatchSession(app)
    }

    /// The laylines need the user's wind. A good ping asks with nothing preselected, so Set
    /// Wind waits for a choice; the Mark page's wind button asks again from the last choice.
    /// Skipping leaves no wind, after a new ping too (Sol re-check of #306, 219ff48, 4: it
    /// used to keep the old one), and with a setting the button says so: Clear Wind.
    func testSetTheWindAfterAPing() {
        let app = launchDemoApp()
        let sailing = app.buttons["sport.sailing"]
        XCTAssertTrue(sailing.waitForExistence(timeout: 15))
        sailing.tap()
        XCTAssertTrue(app.staticTexts["metric.speed"].waitForExistence(timeout: 15))
        goToPage(5, app)
        let ping = app.buttons["mark.ping"]
        XCTAssertTrue(ping.waitForExistence(timeout: 10))
        ping.tap()

        let value = element("wind.value", in: app)
        XCTAssertTrue(value.waitForExistence(timeout: 20))
        XCTAssertEqual(value.value as? String, "Not set")
        XCTAssertFalse(app.buttons["wind.set"].isEnabled)
        XCTAssertTrue(app.buttons["wind.skip"].exists)
        attachScreenshot("1 wind not set")
        app.buttons["wind.next"].tap()
        app.buttons["wind.next"].tap()
        XCTAssertEqual(value.value as? String, "north-northeast, 23 degrees true")
        attachScreenshot("2 wind north-northeast")
        app.buttons["wind.set"].tap()

        // Back on the page: the button names the wind, and the layline says why there is
        // none (the demo boat never tacks, so there is no estimate).
        let wind = app.buttons["mark.setWind"]
        XCTAssertTrue(wind.waitForExistence(timeout: 10))
        scrollTo(wind, in: app)
        XCTAssertEqual(wind.value as? String, "north-northeast, 23 degrees true")
        // The reading takes the setting with the next fix.
        waitFor(element("mark.layline", in: app), value: ".*Laylines need a few tacks.*", timeout: 10)
        attachScreenshot("3 wind set")

        // Asked again: it opens on the last choice, and clearing leaves no wind.
        wind.tap()
        XCTAssertTrue(value.waitForExistence(timeout: 10))
        XCTAssertEqual(value.value as? String, "north-northeast, 23 degrees true")
        app.buttons["wind.previous"].tap()
        XCTAssertEqual(value.value as? String, "north, 0 degrees true")
        let clear = app.buttons["wind.skip"]
        XCTAssertEqual(clear.label, "Clear Wind")
        XCTAssertTrue(clear.isHittable && app.windows.firstMatch.frame.contains(clear.frame))
        XCTAssertFalse(clear.frame.intersects(app.buttons["wind.set"].frame))
        attachScreenshot("set or clear wind")
        app.buttons["wind.skip"].tap()
        XCTAssertTrue(wind.waitForExistence(timeout: 10))
        scrollTo(wind, in: app)
        XCTAssertEqual(wind.label, "Set wind")
        waitFor(element("mark.layline", in: app), value: ".*Set the wind to show laylines.*", timeout: 10)

        // Set north, then ping again: the question offers north, and Skip leaves no wind.
        wind.tap()
        XCTAssertTrue(value.waitForExistence(timeout: 10))
        app.buttons["wind.next"].tap()
        XCTAssertEqual(value.value as? String, "north, 0 degrees true")
        app.buttons["wind.set"].tap()
        XCTAssertTrue(wind.waitForExistence(timeout: 10))
        XCTAssertEqual(wind.value as? String, "north, 0 degrees true")
        scrollTo(app.buttons["mark.ping"], in: app)
        app.buttons["mark.ping"].tap()
        let move = app.buttons["mark.moveConfirm"]
        XCTAssertTrue(move.waitForExistence(timeout: 5))
        move.tap()
        XCTAssertTrue(value.waitForExistence(timeout: 20))
        XCTAssertEqual(value.value as? String, "north, 0 degrees true")
        app.buttons["wind.skip"].tap()
        XCTAssertTrue(wind.waitForExistence(timeout: 10))
        scrollTo(wind, in: app)
        XCTAssertEqual(wind.label, "Set wind")
        waitFor(element("mark.layline", in: app), value: ".*Set the wind to show laylines.*", timeout: 10)
        endWatchSession(app)
    }

    /// Sol re-check of #306 (219ff48), 1: the wind question covered the whole session, so
    /// the controls' MOB button was out of reach until it was answered. It is part of the
    /// Mark page now: a swipe reaches MOB, and man overboard closes it.
    func testManOverboardStaysReachableWhileTheWindIsAsked() {
        let app = launchDemoApp()
        startSailingAndPing(app)
        XCTAssertTrue(element("wind.value", in: app).waitForExistence(timeout: 20))
        goToPage(1, app)
        let mob = app.buttons["control.mob"]
        XCTAssertTrue(mob.waitForExistence(timeout: 10))
        mob.tap()
        XCTAssertTrue(app.staticTexts["mob.distance"].waitForExistence(timeout: 10))
        // The MOB page comes first now, so the Mark page is page 6: no question waits there.
        goToPage(6, app)
        XCTAssertTrue(element("mark.title", in: app).waitForExistence(timeout: 10))
        XCTAssertFalse(element("wind.value", in: app).exists)
        attachScreenshot("mark page after man overboard")
        endWatchSession(app, controlsPage: 2)
    }

    /// The same press from anywhere else (the Action button), while the question is on
    /// screen: the man-overboard page takes over and the question is gone.
    func testManOverboardClosesTheWindQuestion() {
        let app = launchDemoApp(extraArguments: ["-uiTestManOverboardWhenAskedForWind"])
        startSailingAndPing(app)
        let value = element("wind.value", in: app)
        XCTAssertTrue(value.waitForExistence(timeout: 20))
        XCTAssertTrue(app.staticTexts["mob.distance"].waitForExistence(timeout: 15))
        attachScreenshot("man overboard over the wind question")
        XCTAssertFalse(value.exists)
        goToPage(6, app)
        XCTAssertTrue(element("mark.title", in: app).waitForExistence(timeout: 10))
        XCTAssertFalse(value.exists)
        endWatchSession(app, controlsPage: 2)
    }

    /// A man-overboard press while a ping is still averaging: the ping finishes after it,
    /// and used to ask for the wind over the man-overboard page. Nothing is asked now.
    func testAPingFinishingDuringManOverboardAsksNothing() {
        let app = launchDemoApp(extraArguments: ["-uiTestManOverboardWhilePinging"])
        startSailingAndPing(app)
        let distance = app.staticTexts["mob.distance"]
        XCTAssertTrue(distance.waitForExistence(timeout: 15))
        // The ping's window and a fix still on its way, then some.
        sleep(8)
        XCTAssertFalse(element("wind.value", in: app).exists)
        XCTAssertTrue(distance.isHittable)
        attachScreenshot("man overboard after the ping finished")
        goToPage(6, app)
        XCTAssertTrue(element("mark.distance", in: app).waitForExistence(timeout: 10))
        XCTAssertFalse(element("wind.value", in: app).exists)
        endWatchSession(app, controlsPage: 2)
    }

    private func startSailingAndPing(_ app: XCUIApplication) {
        let sailing = app.buttons["sport.sailing"]
        XCTAssertTrue(sailing.waitForExistence(timeout: 15))
        sailing.tap()
        XCTAssertTrue(app.staticTexts["metric.speed"].waitForExistence(timeout: 15))
        goToPage(5, app)
        let ping = app.buttons["mark.ping"]
        XCTAssertTrue(ping.waitForExistence(timeout: 10))
        ping.tap()
    }

    private func skipTheWind(_ app: XCUIApplication) {
        let skip = app.buttons["wind.skip"]
        XCTAssertTrue(skip.waitForExistence(timeout: 20))
        skip.tap()
    }

    private func waitFor(_ element: XCUIElement, value pattern: String, timeout: TimeInterval) {
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value MATCHES %@", pattern), object: element)
        XCTAssertEqual(
            XCTWaiter().wait(for: [expectation], timeout: timeout), .completed,
            "\(element.identifier): \(String(describing: element.value))")
    }
}
