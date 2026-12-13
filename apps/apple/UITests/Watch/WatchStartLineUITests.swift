import XCTest

/// The start line on the watch's sailing countdown. The demo pings fixed ends (a 200 m
/// line, boat end 6° favored to the demo wind from north) and the demo boat sails square
/// at it, reaching it 3 s after the gun, or 5 s before with `-demoOCS`.
final class WatchStartLineUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    func testPingBothEndsShowsDistanceTimeAndBias() {
        let app = launchDemoApp(extraArguments: ["-settings.countdown.sailing", "1", "-demoCountdownSeconds", "240"])
        let sailing = app.buttons["sport.sailing"]
        XCTAssertTrue(sailing.waitForExistence(timeout: 15))
        sailing.tap()
        XCTAssertTrue(element("countdown.time", in: app).waitForExistence(timeout: 10))

        // Page 2 of the countdown: the line.
        goToPage(2, app)
        pingBothEnds(app)
        let distance = element("startLine.distance", in: app)
        XCTAssertTrue(distance.waitForExistence(timeout: 10))
        waitFor(distance, label: "[0-9]+ m to line", timeout: 10)
        waitFor(element("startLine.timeToLine", in: app), label: "Time to line [0-9]:[0-9]{2}", timeout: 10)
        // Square at the line at constant speed: 3 s late, give or take a tick.
        waitFor(element("startLine.burn", in: app), label: "Late 0:0[2-4]", timeout: 10)
        XCTAssertEqual(element("startLine.bias", in: app).label, "Boat end favored by 6 degrees")
        XCTAssertTrue(element("startLine.notForNavigation", in: app).exists)
        attachScreenshot("1 start line")

        // The timer page still syncs and cancels.
        goToPage(1, app)
        XCTAssertTrue(app.buttons["countdown.sync"].waitForExistence(timeout: 5))
        attachScreenshot("2 countdown")
        // Cancel asks first (WatchConfirmationUITests).
        app.buttons["countdown.cancel"].tap()
        let confirmCancel = app.buttons["countdown.cancelConfirm"]
        XCTAssertTrue(confirmCancel.waitForExistence(timeout: 10))
        confirmCancel.tap()
        XCTAssertTrue(sailing.waitForExistence(timeout: 10))
        // Completed pings survive Stop. A fresh fix near the saved ends restores the line.
        sailing.tap()
        XCTAssertTrue(element("countdown.time", in: app).waitForExistence(timeout: 10))
        goToPage(2, app)
        waitFor(distance, label: "[0-9]+ m to line", timeout: 15)
    }

    @MainActor
    func testOverTheLineAtTheGunWarnsOCS() throws {
        let app = launchDemoApp(extraArguments: [
            "-settings.countdown.sailing", "1", "-demoCountdownSeconds", "40", "-demoOCS", "-settings.distanceAlert.sailing", "0.02",
        ])
        let sailing = app.buttons["sport.sailing"]
        XCTAssertTrue(sailing.waitForExistence(timeout: 15))
        sailing.tap()
        XCTAssertTrue(element("countdown.time", in: app).waitForExistence(timeout: 10))
        goToPage(2, app)
        pingBothEnds(app)
        // Early: positive time to burn.
        waitFor(element("startLine.burn", in: app), label: "Burn 0:0[4-6]", timeout: 10)

        // Recording starts at the gun with the boat over the line.
        let banner = element("ocs.banner", in: app)
        XCTAssertTrue(banner.waitForExistence(timeout: 60))
        let dismiss = app.buttons["ocs.dismiss"]
        waitForRest(dismiss, in: app)
        XCTAssertGreaterThanOrEqual(dismiss.frame.width, 44)
        XCTAssertGreaterThanOrEqual(dismiss.frame.height, 44)
        XCTAssertLessThanOrEqual(element("metric.speed", in: app).frame.maxY, banner.frame.minY)
        attachScreenshot("3 OCS")
        let cue = element("distanceAlert.banner", in: app)
        XCTAssertTrue(cue.waitForExistence(timeout: 30))
        let metricsCue = settledCueFrame(cue, in: app)
        attachScreenshot("start warning with distance cue")
        XCTAssertTrue(banner.exists)
        XCTAssertLessThanOrEqual(banner.frame.maxY, metricsCue.minY)
        XCTAssertTrue(app.windows.firstMatch.frame.contains(metricsCue))
        goToPage(3, app)
        let sailingTitle = element("page.sailing", in: app)
        waitForRest(sailingTitle, in: app)
        XCTAssertLessThanOrEqual(sailingTitle.frame.maxY, banner.frame.minY)
        attachScreenshot("start warning on sailing")
        for (page, name) in [(4, "launch"), (5, "mark")] {
            goToPage(page, app)
            let label = element("\(name).notForNavigation", in: app)
            waitForRest(label, in: app)
            XCTAssertTrue(app.windows.firstMatch.frame.contains(label.frame))
            XCTAssertLessThanOrEqual(label.frame.maxY, banner.frame.minY)
            XCTAssertTrue(app.windows.firstMatch.frame.contains(dismiss.frame), "\(name) clipped the close button")
            if name == "launch" {
                // When the cue expires, time home moves up into its space. Measure all
                // three rows in the same settled snapshot, even on slow simulators.
                let bounds = app.windows.firstMatch.frame
                let (screen, launchCue) = try watchBanner(
                    "distanceAlert.banner", in: app, window: bounds, timeout: .seconds(30))
                let warning = try XCTUnwrap(screen.firstMatch { $0.identifier == "ocs.banner" })
                let home = try XCTUnwrap(screen.firstMatch { $0.identifier == "launch.timeHome" })
                XCTAssertTrue(bounds.contains(launchCue.frame), "Launch clipped the cue: \(launchCue.frame)")
                XCTAssertLessThanOrEqual(warning.frame.maxY, launchCue.frame.minY)
                XCTAssertTrue(bounds.contains(home.frame), "Time home below the cue")
                XCTAssertLessThanOrEqual(launchCue.frame.maxY, home.frame.minY)
            }
            attachScreenshot("start warning on \(name)")
        }
        let ping = app.buttons["mark.ping"]
        XCTAssertTrue(app.windows.firstMatch.frame.contains(ping.frame), "Ping should fit below the warning: \(ping.frame)")
        scrollTo(ping, in: app)
        ping.tap()
        XCTAssertTrue(element("wind.value", in: app).waitForExistence(timeout: 20))
        XCTAssertTrue(banner.exists)
        XCTAssertTrue(dismiss.isHittable)
        attachScreenshot("start warning while choosing wind")
        let skip = app.buttons["wind.skip"]
        let direction = app.buttons["wind.next"]
        let y = direction.frame.midY
        XCTAssertTrue(cue.waitForExistence(timeout: 30))
        XCTAssertGreaterThanOrEqual(cue.frame.minY, skip.frame.maxY)
        XCTAssertEqual(direction.frame.midY, y, accuracy: 2)
        XCTAssertTrue(cue.waitForNonExistence(timeout: 10))
        XCTAssertEqual(direction.frame.midY, y, accuracy: 2)
        let set = app.buttons["wind.set"]
        for button in [set, skip] {
            XCTAssertTrue(app.windows.firstMatch.frame.contains(button.frame))
            XCTAssertGreaterThanOrEqual(button.frame.height, 44)
            XCTAssertGreaterThanOrEqual(button.frame.width, 44)
        }
        XCTAssertFalse(set.frame.intersects(skip.frame))
        XCTAssertTrue(skip.isHittable)
        skip.tap()
        goToPage(6, app)
        let notice = element("map.notForNavigation", in: app)
        waitForRest(notice, in: app)
        XCTAssertLessThanOrEqual(banner.frame.maxY, notice.frame.minY)
        let controls = app.buttons["map.controls"]
        XCTAssertTrue(controls.isHittable)
        XCTAssertFalse(controls.frame.intersects(notice.frame))
        XCTAssertFalse(controls.frame.intersects(dismiss.frame))
        let latest = element("map.latest", in: app)
        XCTAssertTrue(latest.waitForExistence(timeout: 5))
        XCTAssertFalse(latest.frame.isEmpty)
        XCTAssertLessThanOrEqual(latest.frame.maxX, controls.frame.minX)
        let start = element("map.start", in: app)
        XCTAssertTrue(start.waitForExistence(timeout: 5))
        XCTAssertFalse(start.frame.isEmpty)
        XCTAssertFalse(start.frame.intersects(latest.frame))
        XCTAssertGreaterThanOrEqual(start.frame.minY, notice.frame.maxY)
        // This fixture runs due east. The stem should end on the track at the dot's latitude.
        XCTAssertEqual(start.frame.maxY + 7, latest.frame.midY, accuracy: 2)
        attachScreenshot("OCS on map")
        app.buttons["ocs.dismiss"].tap()
        XCTAssertTrue(banner.waitForNonExistence(timeout: 5))
        waitForRest(controls, in: app)
        controls.tap()
        XCTAssertTrue(app.buttons["control.end"].waitForExistence(timeout: 10))
        endWatchSession(app)
    }

    @MainActor
    func testAlwaysOnNamesLaunchDuringStartWarning() {
        checkDimmedLaunch(large: false)
    }

    @MainActor
    func testLargestTextDimmedLaunchEstimate() {
        checkDimmedLaunch(large: true)
    }

    @MainActor
    private func checkDimmedLaunch(large: Bool) {
        let app = launchDemoApp(extraArguments: [
            "-settings.countdown.sailing", "1", "-demoCountdownSeconds", "30", "-demoOCS", "-uiTestAlwaysOn",
        ] + (large ? ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] : []))
        let sailing = app.buttons["sport.sailing"]
        XCTAssertTrue(sailing.waitForExistence(timeout: 15))
        waitForRest(sailing, in: app)
        sailing.tap()
        XCTAssertTrue(element("countdown.time", in: app).waitForExistence(timeout: 10))
        goToPage(2, app)
        pingBothEnds(app)
        let warning = element("ocs.banner", in: app)
        XCTAssertTrue(warning.waitForExistence(timeout: 45))
        goToPage(4, app)
        let title = app.staticTexts["launch.title"]
        waitForRest(title, in: app)
        XCTAssertEqual(title.label, "Back to launch")
        XCTAssertTrue(element("launch.raiseWrist", in: app).waitForExistence(timeout: 30))
        XCTAssertFalse(element("launch.bearing", in: app).exists)
        XCTAssertLessThanOrEqual(title.frame.maxY, element("launch.distance", in: app).frame.minY)
        waitForRest(warning, in: app)
        let home = element("launch.timeHome", in: app)
        XCTAssertTrue(home.waitForExistence(timeout: 10))
        XCTAssertTrue(app.windows.firstMatch.frame.contains(home.frame), "Dimmed estimate clipped: \(home.frame)")
        XCTAssertLessThanOrEqual(warning.frame.maxY, home.frame.minY)
        attachScreenshot(large ? "always on launch largest text" : "always on launch warning")
    }

    @MainActor
    func testDismissingStartWarningKeepsWindControlsStill() {
        let app = launchDemoApp(extraArguments: [
            "-settings.countdown.sailing", "1", "-demoCountdownSeconds", "35", "-demoOCS",
            "-settings.firstScreen.sailing", "map",
        ])
        let sailing = app.buttons["sport.sailing"]
        XCTAssertTrue(sailing.waitForExistence(timeout: 15))
        sailing.tap()
        XCTAssertTrue(element("countdown.time", in: app).waitForExistence(timeout: 10))
        goToPage(2, app)
        pingBothEnds(app)
        let dismiss = app.buttons["ocs.dismiss"]
        XCTAssertTrue(dismiss.waitForExistence(timeout: 50))
        goToPage(5, app)
        let ping = app.buttons["mark.ping"]
        scrollTo(ping, in: app)
        ping.tap()
        let direction = app.buttons["wind.next"]
        waitForRest(direction, in: app)
        let y = direction.frame.midY
        dismiss.tap()
        XCTAssertTrue(dismiss.waitForNonExistence(timeout: 5))
        waitForRest(direction, in: app)
        XCTAssertEqual(direction.frame.midY, y, accuracy: 2)
        direction.tap()
        let set = app.buttons["wind.set"]
        XCTAssertTrue(set.isEnabled && set.isHittable)
        XCTAssertTrue(app.windows.firstMatch.frame.contains(set.frame), "Set Wind must fit after choosing: \(set.frame)")
        attachScreenshot("wind after dismissing start warning")
        set.tap()
        XCTAssertTrue(app.buttons["mark.setWind"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.buttons["mark.setWind"].value as? String, "north, 0 degrees true")
    }

    @MainActor
    func testStartCheckAndFailedRepingShareOneMapBanner() {
        let app = launchDemoApp(extraArguments: [
            "-settings.countdown.sailing", "1", "-demoCountdownSeconds", "30", "-demoOCS",
            "-settings.firstScreen.sailing", "map", "-demoRepingAtGun",
        ])
        let sailing = app.buttons["sport.sailing"]
        XCTAssertTrue(sailing.waitForExistence(timeout: 15))
        sailing.tap()
        XCTAssertTrue(element("countdown.time", in: app).waitForExistence(timeout: 10))
        goToPage(2, app)
        pingBothEnds(app)
        let failed = element("ocs.failedPing", in: app)
        XCTAssertTrue(failed.waitForExistence(timeout: 45))
        XCTAssertFalse(element("pingFailed.banner", in: app).exists)
        let notice = element("map.notForNavigation", in: app)
        let controls = app.buttons["map.controls"]
        XCTAssertTrue(controls.isHittable)
        XCTAssertLessThanOrEqual(failed.frame.maxY, notice.frame.minY)
        XCTAssertFalse(controls.frame.intersects(notice.frame))
        attachScreenshot("start check with failed reping")
        XCTAssertTrue(failed.exists, "Dismiss while the ping notice is still active")
        app.buttons["ocs.dismiss"].tap()
        XCTAssertTrue(element("ocs.banner", in: app).waitForNonExistence(timeout: 5))
        XCTAssertFalse(element("pingFailed.banner", in: app).exists)
        waitForRest(notice, in: app)
        XCTAssertLessThan(notice.frame.minY, app.windows.firstMatch.frame.height * 0.32,
                          "Map should reclaim the warning area after dismissal")
        attachScreenshot("map after warning dismissal")
        waitForRest(controls, in: app)
        controls.tap()
        endWatchSession(app)
    }

    /// A ping that fails just before the gun is reported on the session pages.
    @MainActor
    func testPingFailureNearTheGunShowsOnTheSessionPages() throws {
        try checkFailedPing(alwaysOn: false)
    }

    @MainActor
    func testAlwaysOnFailedPingWithoutStartCheck() throws {
        try checkFailedPing(alwaysOn: true)
    }

    @MainActor
    private func checkFailedPing(alwaysOn: Bool) throws {
        let app = launchDemoApp(extraArguments: [
            "-settings.countdown.sailing", "1", "-demoCountdownSeconds", "18", "-demoNoPingFix",
        ] + (alwaysOn ? ["-uiTestAlwaysOn"] : []))
        let sailing = app.buttons["sport.sailing"]
        XCTAssertTrue(sailing.waitForExistence(timeout: 15))
        let window = app.windows.firstMatch
        let bounds = window.frame
        let origin = window.coordinate(withNormalizedOffset: .zero)
        // The 18-second countdown starts no earlier than this tap. Check that
        // dismissal completes before the notice could expire ten seconds later.
        let earliestExpiry = ContinuousClock.now + .seconds(28)
        sailing.tap()
        XCTAssertTrue(element("countdown.time", in: app).waitForExistence(timeout: 10))
        goToPage(2, app)
        let pin = app.buttons["startLine.ping.pin"]
        XCTAssertTrue(pin.waitForExistence(timeout: 5))
        pin.tap()
        let banner = element("pingFailed.banner", in: app)
        let (screen, notice) = try watchBanner("pingFailed.banner", in: app, window: bounds, timeout: .seconds(40))
        let speed = try XCTUnwrap(screen.firstMatch { $0.identifier == "metric.speed" })
        let distance = try XCTUnwrap(screen.firstMatch { $0.identifier == "field.Distance" })
        let close = try XCTUnwrap(notice.firstMatch { $0.identifier == "pingFailed.dismiss" && $0.elementType == .button })
        XCTAssertLessThanOrEqual(speed.frame.maxY, notice.frame.minY)
        XCTAssertTrue(speed.label.hasSuffix("kn"))
        XCTAssertGreaterThanOrEqual(distance.frame.minY, notice.frame.maxY)
        XCTAssertNotNil(notice.firstMatch { $0.elementType == .staticText && $0.label == "Pin end: no GPS" })
        XCTAssertNil(screen.firstMatch { $0.identifier == "ocs.banner" })
        attachScreenshot(alwaysOn ? "always on ping failure" : "4 ping failed at start")
        XCTAssertFalse(close.frame.isEmpty)
        XCTAssertTrue(bounds.contains(close.frame))
        origin.withOffset(CGVector(dx: close.frame.midX - bounds.minX, dy: close.frame.midY - bounds.minY)).tap()
        XCTAssertTrue(banner.waitForNonExistence(timeout: 5))
        XCTAssertLessThan(ContinuousClock.now, earliestExpiry, "Verify dismissal before automatic expiry")
        endWatchSession(app)
    }

    private func pingBothEnds(_ app: XCUIApplication) {
        for end in ["pin", "boat"] {
            let button = app.buttons["startLine.ping.\(end)"]
            XCTAssertTrue(button.waitForExistence(timeout: 10))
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
