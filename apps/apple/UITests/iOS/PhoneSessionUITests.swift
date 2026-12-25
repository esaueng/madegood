import XCTest

/// Records a demo kayak session on the iPhone: start card, live metrics, pause and resume,
/// lap, stop.
final class PhoneSessionUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    func testDemoSession() {
        let app = launchDemoApp(extraArguments: [
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL",
            "-app.appearance", "light",
        ])

        // Tapping a sport card starts it (no countdown by default).
        let start = app.buttons["sport.kayak"]
        XCTAssertTrue(start.waitForExistence(timeout: 15))
        reveal(start, above: app.tabBars.firstMatch, in: app)
        let settings = app.buttons["sportSettings.open.kayak"]
        XCTAssertGreaterThanOrEqual(settings.frame.width, 44)
        XCTAssertFalse(start.frame.intersects(settings.frame))
        XCTAssertFalse(app.staticTexts["Tap to start"].exists)
        attachScreenshot("1 home")
        start.tap()

        let speed = element("metric.speed", in: app)
        XCTAssertTrue(speed.waitForExistence(timeout: 15))
        XCTAssertEqual(speed.label, "Speed")
        waitForMetricValue(speed, "9.0 kilometers per hour")
        let time = element("metric.time", in: app)
        let distance = element("metric.distance", in: app)
        let heartRate = element("metric.heartRate", in: app)
        let lap = app.buttons["control.lap"]
        let mark = app.buttons["control.mark"]
        for button in [lap, mark, app.buttons["control.pause"]] {
            XCTAssertGreaterThanOrEqual(button.frame.height, 44, button.identifier)
            XCTAssertTrue(button.isHittable)
        }
        XCTAssertFalse(lap.frame.intersects(mark.frame))
        XCTAssertLessThan(speed.frame.maxY, time.frame.minY)
        XCTAssertEqual(time.frame.minY, distance.frame.minY, accuracy: 2)
        XCTAssertEqual(time.frame.minY, heartRate.frame.minY, accuracy: 2)
        XCTAssertLessThan(heartRate.frame.maxY, lap.frame.minY)
        XCTAssertEqual(element("recordingBadge", in: app).label, "Recording")
        // The live route is labeled without a man-overboard mark (simulator QA of #186).
        XCTAssertTrue(app.staticTexts["label.notForNavigation"].waitForExistence(timeout: 5))
        attachScreenshot("2 recording")

        // The Live Activity: leave the app and look at the Dynamic Island and Lock Screen.
        XCUIDevice.shared.press(.home)
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        _ = springboard.wait(for: .runningForeground, timeout: 5)
        sleep(6)  // let an update with live numbers arrive
        attachScreenshot("2b live activity")
        app.activate()
        XCTAssertTrue(speed.waitForExistence(timeout: 10))

        // Recording shows no way to end; pausing shows Resume and Save.
        XCTAssertFalse(app.buttons["control.save"].exists)
        app.buttons["control.pause"].tap()
        let pauseBadge = element("pauseBadge", in: app)
        XCTAssertTrue(pauseBadge.waitForExistence(timeout: 10))
        XCTAssertEqual(pauseBadge.label, "Paused")
        XCTAssertTrue(app.buttons["control.save"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["control.lap"].exists)
        // The pause card's time is moving time, and says so (simulator QA of #186).
        let summary = app.staticTexts["paused.summary"]
        XCTAssertTrue(summary.waitForExistence(timeout: 5))
        XCTAssertTrue(summary.label.hasSuffix(" moving"), summary.label)
        attachScreenshot("3 paused")
        // A second touch can land on Save where Pause used to be.
        app.buttons["control.save"].tap()
        let stay = app.alerts.buttons["Stay Paused"]
        XCTAssertTrue(stay.waitForExistence(timeout: 5))
        XCTAssertFalse(element("session.panel", in: app).exists)
        attachScreenshot("confirm session save")
        stay.tap()
        XCTAssertTrue(pauseBadge.waitForExistence(timeout: 5))
        app.buttons["control.pause"].tap()
        XCTAssertTrue(pauseBadge.waitForNonExistence(timeout: 10))
        XCTAssertTrue(app.buttons["control.save"].waitForNonExistence(timeout: 5))
        app.buttons["control.lap"].tap()
        waitForLabel(app.staticTexts["metric.lap"], "Lap 2")
        attachScreenshot("4 lap")

        app.buttons["control.mark"].tap()
        let sensors = app.buttons["Sensors"]
        reveal(sensors, above: lap, in: app)
        sensors.tap()
        let marks = app.staticTexts["Marks 1"]
        reveal(marks, above: lap, in: app)

        endSession(app)
        // Save opens the new session, map first with its stats in the panel, as the watch
        // shows a summary (design review #1); Back returns to the start screen.
        XCTAssertTrue(app.navigationBars["Kayak"].waitForExistence(timeout: 20))
        let distanceStat = element("session.summary.distance", in: app)
        XCTAssertTrue(distanceStat.waitForExistence(timeout: 20))
        XCTAssertTrue(element("label.notForNavigation", in: app).exists)
        attachScreenshot("5 saved session")
        app.navigationBars["Kayak"].buttons.firstMatch.tap()
        XCTAssertTrue(start.waitForExistence(timeout: 20))
        // It is the newest of Recent.
        XCTAssertTrue(app.buttons.matching(identifier: "recent.session").firstMatch.waitForExistence(timeout: 10))
        attachScreenshot("6 stopped")
    }

    func testLargestTextKeepsSelectedMetricAndControlsReadable() {
        let app = launchDemoApp(extraArguments: [
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
            "-app.appearance", "dark",
            "-settings.firstScreen.sailing", "distance",
            "-settings.speedUnit.sailing", "mph",
            "-settings.distanceUnit.sailing", "mi",
        ])
        let sailing = app.buttons["sport.sailing"]
        XCTAssertTrue(sailing.waitForExistence(timeout: 15))
        scrollTo(sailing, in: app)
        sailing.tap()

        let distance = element("metric.distance", in: app)
        let speed = element("metric.speed", in: app)
        let time = element("metric.time", in: app)
        let course = element("metric.course", in: app)
        XCTAssertTrue(distance.waitForExistence(timeout: 15))
        XCTAssertEqual(distance.label, "Distance")
        XCTAssertTrue((distance.value as? String)?.hasSuffix(" miles") == true)
        waitForMetricValue(speed, "5.6 miles per hour")
        waitForMetricValue(course, "90 degrees true")
        XCTAssertEqual(time.label, "Elapsed time")
        XCTAssertLessThan(distance.frame.maxY, speed.frame.minY)
        XCTAssertLessThan(speed.frame.maxY, time.frame.minY)
        XCTAssertLessThan(time.frame.maxY, course.frame.minY)
        XCTAssertFalse(element("metric.heartRate", in: app).exists)
        let pause = app.buttons["control.pause"]
        let lap = app.buttons["control.lap"]
        XCTAssertLessThanOrEqual(speed.frame.maxY, lap.frame.minY)
        XCTAssertTrue(lap.isHittable)
        XCTAssertTrue(app.buttons["control.mark"].isHittable)
        XCTAssertTrue(pause.isHittable)
        attachScreenshot("large text distance first")

        // Within 50 m of launch the Back to launch card is one line ("Near launch"), and past
        // that its full form pushes the metrics below it down, which undid the scroll before
        // the position check (#415). The demo is there after 20 s: scroll the final layout.
        XCTAssertTrue(element("launch.timeHome", in: app).waitForExistence(timeout: 45))
        reveal(course, above: lap, in: app)
        attachScreenshot("large text supporting metrics")
        let moreMetrics = app.buttons["More metrics"]
        reveal(moreMetrics, above: lap, in: app)
        moreMetrics.tap()
        XCTAssertTrue(element("metric.heartRate", in: app).waitForExistence(timeout: 5))
        XCTAssertTrue(pause.isHittable)

        pause.tap()
        let save = app.buttons["control.save"]
        XCTAssertTrue(save.waitForExistence(timeout: 10))
        XCTAssertTrue(save.isHittable)
        XCTAssertTrue(pause.isHittable)
        attachScreenshot("large text paused")
        XCTAssertFalse(pause.frame.intersects(save.frame))
        XCTAssertGreaterThanOrEqual(save.frame.height, 44)
        XCTAssertGreaterThanOrEqual(pause.frame.height, 44)
        save.tap()
        confirmSessionSave(app)
        leaveSavedSession(app)
        XCTAssertTrue(sailing.waitForExistence(timeout: 20))
    }

    /// A watch session that starts while a session is open on Record takes the tab: the
    /// open session doesn't stay on top of it (review of the Save → detail change).
    func testWatchSessionReplacesAnOpenSession() {
        let app = launchDemoHistory(extraArguments: ["-demoWatchMirror", "-demoWatchOnDetail", "-demoOmitMapKit"])
        let recent = app.buttons.matching(identifier: "recent.session").firstMatch
        XCTAssertTrue(recent.waitForExistence(timeout: 15))
        scrollTo(recent, in: app)
        recent.tap()
        XCTAssertTrue(element("session.panel", in: app).waitForExistence(timeout: 10))
        let watchStatus = element("status.watchWorkout", in: app)
        XCTAssertFalse(watchStatus.exists)
        app.buttons["demo.startWatch"].tap()
        // Without the fix, the open session stays on top and the watch session never shows.
        XCTAssertTrue(watchStatus.waitForExistence(timeout: 30), "the open session hid the watch session")
        XCTAssertTrue(element("session.panel", in: app).waitForNonExistence(timeout: 5), "the open session stayed")
    }

    /// At the largest text size, "Not for navigation" sits on the map above the panel instead
    /// of covering the session's date (design review #6), and the date fits in two lines.
    func testLargestTextSessionDetailKeepsHeaderClear() {
        let app = launchDemoApp(extraArguments: [
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
            "-app.appearance", "light",
        ])
        let kayak = app.buttons["sport.kayak"]
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'sport.'")).firstMatch
            .waitForExistence(timeout: 15))
        scrollTo(kayak, in: app)
        kayak.tap()
        XCTAssertTrue(element("metric.speed", in: app).waitForExistence(timeout: 15))
        sleep(3)  // a few fixes, so the session has a route and a map
        endSession(app)

        let header = element("session.header", in: app)
        XCTAssertTrue(header.waitForExistence(timeout: 30), "Save didn't open the session")
        let label = element("label.notForNavigation", in: app)
        XCTAssertTrue(label.waitForExistence(timeout: 10))
        let handle = element("session.panel.handle", in: app)
        XCTAssertFalse(label.frame.intersects(header.frame), "label \(label.frame) covers header \(header.frame)")
        XCTAssertLessThanOrEqual(label.frame.maxY, handle.frame.minY + 1, "the label isn't above the panel")
        XCTAssertTrue(app.windows.firstMatch.frame.contains(label.frame))
        attachScreenshot("largest text session detail")
    }

    /// SwiftUI can report a scroll view child as hittable while the pinned controls cover it.
    private func reveal(
        _ element: XCUIElement, above control: XCUIElement, in app: XCUIApplication,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        // The reading that ends the loop is the check: a second one could find the layout above
        // the element changed, as when the Back to launch card grows (#415).
        for _ in 0..<7 {
            if element.exists, element.frame.maxY <= control.frame.minY - 12 { return }
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.51))
            let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.15)
        }
        XCTFail("\(element) never cleared the controls", file: file, line: line)
    }
}

extension XCTestCase {
    func waitForMetricValue(_ element: XCUIElement, _ value: String) {
        waitForExactValue(element, value, timeout: 15)
    }

    func waitForExactValue(_ element: XCUIElement, _ value: String, timeout: TimeInterval) {
        let predicate = NSPredicate(format: "value == %@", value)
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        let result = XCTWaiter().wait(for: [expectation], timeout: timeout)
        if result == .timedOut {
            // One slow accessibility query can consume the entire wait. Check the
            // final reading directly instead of fetching it only for the failure message.
            XCTAssertEqual(element.value as? String, value, "Unexpected value for \(element)")
        } else {
            XCTAssertEqual(result, .completed)
        }
    }
}
