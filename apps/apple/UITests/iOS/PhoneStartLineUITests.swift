import XCTest

/// The start line on the iPhone's sailing countdown, with the demo's fixed ends (see
/// WatchStartLineUITests): ping both ends, read distance, time to the line, time to burn
/// and the favored end, and get the OCS warning when over at the gun.
final class PhoneStartLineUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testOpenStopQuestionExpiresAtTheGun() {
        let app = launchDemoApp(extraArguments: [
            "-settings.countdown.sailing", "1", "-demoCountdownSeconds", "10", "-app.appearance", "light",
        ])
        startSailing(app)
        attachScreenshot("final seconds light")
        app.buttons["countdown.cancel"].tap()
        let question = app.alerts["Stop timer?"]
        XCTAssertTrue(question.waitForExistence(timeout: 5))
        XCTAssertTrue(question.waitForNonExistence(timeout: 20))
        XCTAssertTrue(app.buttons["control.pause"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["countdown.cancel"].exists)
    }

    @MainActor
    func testPingBothEndsShowsDistanceTimeAndBias() {
        let app = launchDemoApp(extraArguments: [
            "-settings.countdown.sailing", "1", "-demoCountdownSeconds", "240", "-app.appearance", "light",
        ])
        startSailing(app)
        pingBothEnds(app)
        let distance = element("startLine.distance", in: app)
        XCTAssertTrue(distance.waitForExistence(timeout: 10))
        waitFor(distance, label: "[0-9]+ m to line", timeout: 10)
        waitFor(element("startLine.timeToLine", in: app), label: "Time to line [0-9]:[0-9]{2}", timeout: 10)
        waitFor(element("startLine.burn", in: app), label: "Late 0:0[2-4]", timeout: 10)
        let bias = element("startLine.bias", in: app)
        scrollTo(bias, in: app)
        XCTAssertEqual(bias.label, "Boat end favored by 6 degrees")
        XCTAssertTrue(element("startLine.notForNavigation", in: app).exists)
        attachScreenshot("1 start line")
        // Sync is unchanged.
        let sync = app.buttons["countdown.sync"]
        scrollTo(sync, in: app)
        sync.tap()
        app.buttons["countdown.cancel"].tap()
        XCTAssertTrue(app.alerts.buttons["Keep Counting"].waitForExistence(timeout: 5))
        attachScreenshot("stop timer confirmation")
        app.alerts.buttons["Keep Counting"].tap()
        XCTAssertTrue(element("countdown.time", in: app).exists)
        app.buttons["countdown.cancel"].tap()
        app.alerts.buttons["Stop"].tap()
        XCTAssertTrue(app.buttons["sport.sailing"].waitForExistence(timeout: 10))
    }

    @MainActor
    func testOverTheLineAtTheGunWarnsOCS() {
        let app = launchDemoApp(extraArguments: [
            "-settings.countdown.sailing", "1", "-demoCountdownSeconds", "40", "-demoOCS", "-app.appearance", "dark",
        ])
        startSailing(app)
        pingBothEnds(app)
        waitFor(element("startLine.burn", in: app), label: "Burn 0:0[4-6]", timeout: 10)
        attachScreenshot("2 start line early")
        let banner = element("ocs.banner", in: app)
        XCTAssertTrue(banner.waitForExistence(timeout: 60))
        attachScreenshot("3 OCS")
        app.buttons["ocs.dismiss"].tap()
        XCTAssertTrue(banner.waitForNonExistence(timeout: 5))
        endSession(app)
    }

    /// A ping that fails just before the gun is reported on the recording screen, where
    /// the countdown panel that showed it is gone.
    @MainActor
    func testPingFailureNearTheGunShowsOnTheRecordingScreen() {
        let app = launchDemoApp(extraArguments: [
            "-settings.countdown.sailing", "1", "-demoCountdownSeconds", "10", "-demoNoPingFix",
        ])
        startSailing(app)
        let pin = app.buttons["startLine.ping.pin"]
        XCTAssertTrue(pin.waitForExistence(timeout: 5))
        pin.tap()
        let banner = element("pingFailed.banner", in: app)
        XCTAssertTrue(banner.waitForExistence(timeout: 30))
        XCTAssertTrue(app.buttons["control.pause"].exists)
        XCTAssertTrue(app.staticTexts["Pin end: no GPS"].exists)
        attachScreenshot("4 ping failed at start")
        app.buttons["pingFailed.dismiss"].tap()
        XCTAssertTrue(banner.waitForNonExistence(timeout: 5))
        endSession(app)
    }

    /// At the largest text size the countdown's Cancel, Sync and Start and the Pin and Boat
    /// buttons stack instead of breaking one letter per line (design review #2).
    @MainActor
    func testLargestTextStacksCountdownAndPingButtons() {
        let app = launchDemoApp(extraArguments: [
            "-settings.countdown.sailing", "1", "-demoCountdownSeconds", "240", "-app.appearance", "light",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
        ])
        startSailing(app)
        let window = app.windows.firstMatch.frame
        let timer = element("countdown.time", in: app)
        waitForRest(timer, in: app)
        XCTAssertTrue(window.contains(timer.frame))
        let timerY = timer.frame.midY
        XCTAssertGreaterThan(timer.frame.height, 80)
        let mob = element("control.mob", in: app)
        XCTAssertTrue(mob.isHittable && window.contains(mob.frame))
        let mobY = mob.frame.midY
        XCTAssertFalse(element("countdown.pinnedTime", in: app).exists)
        XCTAssertFalse(app.tabBars.firstMatch.exists && app.tabBars.firstMatch.isHittable)
        XCTAssertFalse(app.staticTexts["Recording starts at zero"].exists)
        attachScreenshot("largest text initial timer")
        let buttons = ["countdown.cancel", "countdown.sync", "countdown.startNow", "startLine.ping.pin", "startLine.ping.boat"]
            .map { app.buttons[$0] }
        for button in buttons {
            scrollTo(button, in: app)
            XCTAssertTrue(button.isHittable, "\(button)")
            // Stacked: each is most of the width and no taller than a couple of lines.
            XCTAssertGreaterThan(button.frame.width, window.width * 0.6, "\(button) \(button.frame)")
            XCTAssertLessThan(button.frame.height, 160, "\(button) \(button.frame)")
        }
        // The same large clock stays visible while either end is being pinged.
        app.swipeUp(velocity: .slow)
        XCTAssertEqual(timer.frame.midY, timerY, accuracy: 2)
        XCTAssertFalse(element("countdown.pinnedTime", in: app).exists)
        XCTAssertLessThanOrEqual(timer.frame.maxY, app.buttons["startLine.ping.pin"].frame.minY)
        XCTAssertTrue(mob.isHittable)
        XCTAssertLessThanOrEqual(app.buttons["startLine.ping.boat"].frame.maxY, mob.frame.minY)
        XCTAssertEqual(mob.frame.midY, mobY, accuracy: 2)
        XCTAssertGreaterThanOrEqual(app.buttons["countdown.cancel"].frame.minY, timer.frame.maxY)
        attachScreenshot("largest text countdown")
        app.buttons["startLine.ping.pin"].tap()
        let pin = app.buttons["startLine.ping.pin"]
        let set = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == 'Set'"), object: pin)
        XCTAssertEqual(XCTWaiter.wait(for: [set], timeout: 15), .completed)
        XCTAssertTrue(app.staticTexts["Ping the boat"].waitForExistence(timeout: 3))
        attachScreenshot("largest text pin set")
        app.swipeDown()
        XCTAssertEqual(timer.frame.midY, timerY, accuracy: 2)
        XCTAssertFalse(element("countdown.pinnedTime", in: app).exists)
        let cancel = app.buttons["countdown.cancel"]
        scrollTo(cancel, in: app)
        cancel.tap()
        app.alerts.buttons["Stop"].tap()
    }

    /// At the default size the countdown buttons and the ping buttons share a row, and the
    /// ping buttons are at least 44 pt tall.
    @MainActor
    func testDefaultSizeKeepsButtonsInRows() {
        let app = launchDemoApp(extraArguments: [
            "-settings.countdown.sailing", "1", "-demoCountdownSeconds", "240", "-app.appearance", "light",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL",
        ])
        startSailing(app)
        let cancel = app.buttons["countdown.cancel"]
        let start = app.buttons["countdown.startNow"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 10))
        XCTAssertEqual(cancel.frame.midY, start.frame.midY, accuracy: 2)
        let pin = app.buttons["startLine.ping.pin"]
        let boat = app.buttons["startLine.ping.boat"]
        scrollTo(boat, in: app)
        XCTAssertEqual(pin.frame.midY, boat.frame.midY, accuracy: 2)
        XCTAssertGreaterThanOrEqual(pin.frame.height, 44)
        attachScreenshot("standard countdown controls")
        cancel.tap()
        app.alerts.buttons["Stop"].tap()
    }

    @MainActor
    private func startSailing(_ app: XCUIApplication) {
        let start = app.buttons["sport.sailing"]
        XCTAssertTrue(start.waitForExistence(timeout: 15))
        // A system relaunch can drop the demo arguments. Never start a real workout.
        if start.value as? String != "1 min countdown" {
            launchFresh(app)
            XCTAssertTrue(start.waitForExistence(timeout: 15))
            XCTAssertEqual(start.value as? String, "1 min countdown")
        }
        scrollTo(start, in: app)
        waitForRest(start, in: app)
        start.tap()
        XCTAssertTrue(element("countdown.time", in: app).waitForExistence(timeout: 10))
    }

    private func pingBothEnds(_ app: XCUIApplication) {
        for end in ["pin", "boat"] {
            let button = app.buttons["startLine.ping.\(end)"]
            XCTAssertTrue(button.waitForExistence(timeout: 10))
            scrollTo(button, in: app)
            button.tap()
            let set = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == 'Set'"), object: button)
            XCTAssertEqual(XCTWaiter().wait(for: [set], timeout: 10), .completed, "\(end) never set")
        }
    }

    private func waitFor(_ element: XCUIElement, label pattern: String, timeout: TimeInterval) {
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label MATCHES %@", pattern), object: element)
        XCTAssertEqual(
            XCTWaiter().wait(for: [expectation], timeout: timeout), .completed,
            "\(element) never matched \(pattern); last label: \(element.exists ? element.label : "missing")")
    }
}
