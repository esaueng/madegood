import XCTest

/// The watch start screen: sport cards, per-sport settings, the start countdown, the
/// first screen and the distance alert. Settings are reset at each launch.
final class WatchStartUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    /// Sailing with a countdown that opens on distance: card → countdown (Sync rounds to
    /// the minute) → recording starts at zero on the distance screen.
    func testCountdownOpensOnFirstScreen() {
        // A 70 s countdown, so Sync has a whole minute to round to.
        let app = launchDemoApp(extraArguments: [
            "-settings.countdown.sailing", "1", "-demoCountdownSeconds", "70",
            "-settings.firstScreen.sailing", "distance",
        ])
        let sailing = app.buttons["sport.sailing"]
        XCTAssertTrue(sailing.waitForExistence(timeout: 15))
        sailing.tap()

        let time = element("countdown.time", in: app)
        XCTAssertTrue(time.waitForExistence(timeout: 10))
        attachScreenshot("countdown")
        app.buttons["countdown.sync"].tap()
        // 1:08 or so rounds to 1:00 (0:59 if a second passes before the read).
        XCTAssertTrue(["60 seconds to start", "59 seconds to start"].contains(time.label), "after sync: \(time.label)")
        attachScreenshot("countdown synced")
        app.buttons["countdown.startNow"].tap()

        // The session opens on distance, with speed as a field, and its clock from zero.
        let distance = app.staticTexts["metric.distance"]
        XCTAssertTrue(distance.waitForExistence(timeout: 15))
        XCTAssertTrue(app.staticTexts["field.Speed"].exists)
        waitForLabel(app.staticTexts["field.Speed"], "4.9 kn")
        attachScreenshot("first screen distance")
        endWatchSession(app)
        XCTAssertTrue(sailing.waitForExistence(timeout: 10))
        XCTAssertEqual(sailing.value as? String, "1 min countdown")
        attachScreenshot("countdown after sailing")
    }

    func testCountdownAtLargestText() {
        let app = launchDemoApp(extraArguments: [
            "-settings.countdown.sailing", "1", "-demoCountdownSeconds", "240",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
        ])
        let sailing = app.buttons["sport.sailing"]
        XCTAssertTrue(sailing.waitForExistence(timeout: 15))
        sailing.tap()
        XCTAssertTrue(app.buttons["countdown.sync"].waitForExistence(timeout: 10))
        for id in ["countdown.cancel", "countdown.sync", "countdown.startNow"] {
            let button = app.buttons[id]
            XCTAssertTrue(button.isHittable && app.windows.firstMatch.frame.contains(button.frame))
            XCTAssertGreaterThanOrEqual(min(button.frame.height, button.frame.width), 44)
        }
        attachScreenshot("countdown largest text")
    }

    /// Regression check from the design review: the countdown's Cancel, Sync and Start are
    /// tapped with wet fingers at the gun, so each is at least 44 pt tall, on screen, and
    /// below the ring.
    func testCountdownButtonsAreFullSizeTargets() {
        let app = launchDemoApp(extraArguments: ["-settings.countdown.sailing", "1", "-demoCountdownSeconds", "240"])
        let sailing = app.buttons["sport.sailing"]
        XCTAssertTrue(sailing.waitForExistence(timeout: 15))
        XCTAssertEqual(sailing.label, "Start Sailing")
        XCTAssertEqual(sailing.value as? String, "1 min countdown")
        attachScreenshot("sailing countdown card")
        sailing.tap()
        let time = element("countdown.time", in: app)
        XCTAssertTrue(time.waitForExistence(timeout: 10))
        XCTAssertEqual(app.buttons["countdown.cancel"].label, "Stop timer")
        attachScreenshot("countdown buttons")
        let screen = app.windows.firstMatch.frame
        // The digits must also fit inside the circular dial on the 40 mm SE.
        let dial = element("countdown.dial", in: app).frame
        // Check the farthest corner of the digit area against the inside of the 6 pt stroke.
        // Exclude the font's vertical leading from the text frame.
        let digits = time.frame.insetBy(dx: 0, dy: time.frame.height * 0.12)
        let dx = abs(digits.midX - dial.midX) + digits.width / 2
        let dy = abs(digits.midY - dial.midY) + digits.height / 2
        XCTAssertLessThan(hypot(dx, dy), min(dial.width, dial.height) / 2 - 3, "time \(time.frame) in \(dial)")
        for id in ["countdown.cancel", "countdown.sync", "countdown.startNow"] {
            let button = app.buttons[id]
            XCTAssertTrue(button.waitForExistence(timeout: 5), "\(id) missing")
            XCTAssertGreaterThanOrEqual(button.frame.height, 44, "\(id) is \(button.frame)")
            XCTAssertGreaterThanOrEqual(button.frame.width, 44, "\(id) is \(button.frame)")
            XCTAssertTrue(screen.contains(button.frame), "\(id) \(button.frame) off screen \(screen)")
            XCTAssertGreaterThan(button.frame.minY, time.frame.maxY, "\(id) overlaps the time")
        }
        app.buttons["countdown.cancel"].tap()
        let confirmCancel = app.buttons["countdown.cancelConfirm"]
        XCTAssertTrue(confirmCancel.waitForExistence(timeout: 10))
        confirmCancel.tap()
        XCTAssertTrue(sailing.waitForExistence(timeout: 10))
    }

    /// The countdown runs out by itself and recording starts.
    func testCountdownStartsRecording() {
        let app = launchDemoApp(extraArguments: [
            "-settings.countdown.kayak", "1", "-demoCountdownSeconds", "4",
        ])
        let kayak = app.buttons["sport.kayak"]
        XCTAssertTrue(kayak.waitForExistence(timeout: 15))
        scrollTo(kayak, in: app)
        kayak.tap()
        XCTAssertTrue(element("countdown.time", in: app).waitForExistence(timeout: 10))
        // Kayak has no Sync: that is for race starts.
        XCTAssertFalse(app.buttons["countdown.sync"].exists)
        let speed = app.staticTexts["metric.speed"]
        XCTAssertTrue(speed.waitForExistence(timeout: 15))
        waitForLabel(speed, "9.0 km/h")
        endWatchSession(app)
    }

    /// A trailing "g" used to wrap to its own line on the 40 mm SE.
    func testMotorboatingFitsTheStandardSportRow() {
        let app = launchDemoApp(extraArguments: [
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL",
        ])
        let motor = app.buttons["sport.motorboating"]
        XCTAssertTrue(motor.waitForExistence(timeout: 15))
        let sailing = app.buttons["sport.sailing"]
        XCTAssertTrue(sailing.exists)
        attachScreenshot("sport row heights")
        XCTAssertEqual(motor.frame.height, sailing.frame.height, accuracy: 1)
    }

    /// Design review: every new sport said "Tap to start", and the gear sat flush against
    /// the start action. The cards now carry no repeated instruction, a card with a second
    /// line (a countdown) is as tall as one without, and Start and Settings are apart.
    @MainActor
    func testSportCardsDropRepeatedInstructionAndKeepHeights() {
        let app = launchDemoApp(extraArguments: ["-settings.countdown.sailing", "1"])
        let sailing = app.buttons["sport.sailing"]
        XCTAssertTrue(sailing.waitForExistence(timeout: 15))
        let windsurfing = app.buttons["sport.windsurfing"]
        XCTAssertTrue(windsurfing.exists)
        attachScreenshot("sport cards")
        XCTAssertFalse(app.staticTexts["Tap to start"].exists)
        XCTAssertEqual(sailing.frame.height, windsurfing.frame.height, accuracy: 1)
        XCTAssertGreaterThanOrEqual(windsurfing.frame.height, 44)
        let gear = app.buttons["sportSettings.open.windsurfing"]
        XCTAssertTrue(gear.exists)
        XCTAssertGreaterThanOrEqual(gear.frame.height, 44)
        XCTAssertGreaterThanOrEqual(gear.frame.width, 44)
        XCTAssertGreaterThanOrEqual(gear.frame.minX, windsurfing.frame.maxX + 4, "gear \(gear.frame) overlaps start")
        XCTAssertTrue(app.windows.firstMatch.frame.contains(gear.frame), "gear \(gear.frame) off screen")
    }

    /// A setting changed on the watch is used by the next session and survives leaving
    /// the screen; a hidden sport leaves the start screen.
    func testSportSettingsPersistAndHide() {
        let app = launchDemoApp()
        let canoe = app.buttons["sport.canoe"]
        XCTAssertTrue(canoe.waitForExistence(timeout: 15))
        attachScreenshot("start cards")

        // Canoe opens on heart rate.
        let canoeSettings = app.buttons["sportSettings.open.canoe"]
        scrollTo(canoeSettings, in: app)
        canoeSettings.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.5)).tap()
        let firstScreen = app.buttons["sportSettings.firstScreen"]
        XCTAssertTrue(firstScreen.waitForExistence(timeout: 10))
        attachScreenshot("sport settings")
        firstScreen.tap()
        let heartRate = app.buttons["Heart rate"]
        XCTAssertTrue(heartRate.waitForExistence(timeout: 10))
        heartRate.tap()
        XCTAssertTrue(firstScreen.waitForExistence(timeout: 10))
        XCTAssertTrue(firstScreen.label.contains("Heart rate"), "picker shows \(firstScreen.label)")
        app.swipeUp()
        attachScreenshot("sport settings lower")
        app.navigationBars.buttons.firstMatch.tap()

        // Reopening shows the saved value.
        scrollTo(canoeSettings, in: app)
        canoeSettings.tap()
        XCTAssertTrue(firstScreen.waitForExistence(timeout: 10))
        XCTAssertTrue(firstScreen.label.contains("Heart rate"), "picker shows \(firstScreen.label)")
        app.navigationBars.buttons.firstMatch.tap()

        scrollTo(canoe, in: app)
        canoe.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        XCTAssertTrue(app.staticTexts["metric.heartRate"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.staticTexts["field.Speed"].exists)
        XCTAssertTrue(app.staticTexts["field.Distance"].exists)
        XCTAssertFalse(app.staticTexts["field.Avg"].exists)
        XCTAssertFalse(app.staticTexts["field.Max 10 s"].exists)
        attachScreenshot("first screen heart rate")
        endWatchSession(app)

        // Hide windsurfing.
        let windsurfing = app.buttons["sport.windsurfing"]
        XCTAssertTrue(windsurfing.waitForExistence(timeout: 10))
        let windsurfingSettings = app.buttons["sportSettings.open.windsurfing"]
        scrollTo(windsurfingSettings, in: app)
        windsurfingSettings.tap()
        let visible = app.switches["sportSettings.visible"]
        XCTAssertTrue(firstScreen.waitForExistence(timeout: 10))
        // The Health note is short enough for a 40 mm watch (touch review 01).
        let healthNote = element("sportSettings.healthFooter", in: app)
        scrollTo(healthNote, in: app)
        XCTAssertEqual(healthNote.label, "MadeGood also saves your session.")
        scrollTo(visible, in: app)
        // Tap the switch itself, at the right of the row.
        visible.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.5)).tap()
        let off = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == '0'"), object: visible)
        XCTAssertEqual(
            XCTWaiter().wait(for: [off], timeout: 5), .completed, "toggle: \(String(describing: visible.value))")
        attachScreenshot("sport hidden")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(canoe.waitForExistence(timeout: 10))
        XCTAssertFalse(windsurfing.exists)
        // The sport just used comes first.
        XCTAssertLessThan(canoe.frame.minY, app.buttons["sport.sailing"].frame.minY)
    }

    /// The distance alert shows a banner during the session (50 m in the demo: 20 s).
    func testDistanceAlertBanner() {
        let app = launchDemoApp(extraArguments: ["-settings.distanceAlert.kayak", "0.05"])
        let kayak = app.buttons["sport.kayak"]
        XCTAssertTrue(kayak.waitForExistence(timeout: 15))
        scrollTo(kayak, in: app)
        kayak.tap()
        XCTAssertTrue(app.staticTexts["metric.speed"].waitForExistence(timeout: 15))
        let banner = element("distanceAlert.banner", in: app)
        XCTAssertTrue(banner.waitForExistence(timeout: 45))
        XCTAssertTrue(banner.label.contains("Passed 50 m"), "banner: \(banner.label)")
        sleep(1)  // let it finish sliding in
        XCTAssertFalse(element("field.Avg", in: app).exists)
        XCTAssertLessThanOrEqual(element("field.HR", in: app).frame.maxY, banner.frame.minY)
        attachScreenshot("distance alert")
        endWatchSession(app)
    }

    /// Back to launch comes before the map (kayak: controls, metrics, strokes, then it):
    /// titled, distance, bearing always in degrees true, and time home. The demo heads east,
    /// so launch is due west, and the arrow is relative to the course while moving.
    func testBackToLaunchPage() {
        let app = launchDemoApp()
        let kayak = app.buttons["sport.kayak"]
        XCTAssertTrue(kayak.waitForExistence(timeout: 15))
        scrollTo(kayak, in: app)
        kayak.tap()
        XCTAssertTrue(app.staticTexts["metric.speed"].waitForExistence(timeout: 15))
        goToPage(4, app)
        XCTAssertTrue(element("launch.title", in: app).waitForExistence(timeout: 15))
        let distance = app.staticTexts["launch.distance"]
        XCTAssertTrue(distance.waitForExistence(timeout: 15))
        XCTAssertTrue(element("launch.notForNavigation", in: app).exists)
        // Spoken with "true" and what the arrow is drawn against (BTL-1, BTL-4).
        waitForValue(
            app.staticTexts["launch.bearing"], "270 degrees true, arrow relative to your course", timeout: 30)
        // Relative to the course, never the bow (Sol review of #287).
        let behind = "(behind you, relative to your course|1[5-9][0-9] degrees (left|right) of your course)"
        waitForValue(distance, ".*, launch \(behind)", matches: true)
        waitForValue(element("launch.timeHome", in: app), "minute", contains: true)
        attachScreenshot("back to launch")
        endWatchSession(app)
    }

    /// The turnaround alert (#273) with a 1 min budget: half the budget passes at 0:30, so
    /// the backstop fires then (the estimate cannot, in the first minute). The banner shows
    /// over the back to launch page, which says "Turn back now" and "Not for navigation",
    /// with a large Heading back button, and Later dismisses it.
    func testTurnBackBanner() {
        let app = startTurnaroundDemo()
        let banner = element("turnaround.banner", in: app)
        XCTAssertTrue(banner.waitForExistence(timeout: 90))
        XCTAssertTrue(banner.label.contains("Turn back"), "banner: \(banner.label)")
        let headingBack = app.buttons["turnaround.headingBack"]
        XCTAssertTrue(headingBack.exists)
        // Wait for the banner to finish sliding in: a tap mid-slide is lost (#317).
        let later = app.buttons["turnaround.later"]
        waitForRest(later, in: app)
        XCTAssertGreaterThanOrEqual(min(later.frame.width, later.frame.height), 44)
        XCTAssertTrue(app.windows.firstMatch.frame.contains(later.frame))
        XCTAssertFalse(later.frame.intersects(headingBack.frame))
        XCTAssertGreaterThanOrEqual(headingBack.frame.height, 44, "a target for wet hands")
        waitForLabel(app.staticTexts["launch.turnaround"], "Turn back now", timeout: 15)
        XCTAssertTrue(element("launch.notForNavigation", in: app).exists)
        for id in ["launch.distance", "launch.bearing", "launch.notForNavigation"] {
            let reading = element(id, in: app)
            XCTAssertTrue(reading.exists)
            XCTAssertTrue(app.windows.firstMatch.frame.contains(reading.frame), id)
            XCTAssertLessThanOrEqual(reading.frame.maxY, headingBack.frame.minY, id)
        }
        XCTAssertTrue(later.isHittable)
        XCTAssertFalse(banner.elementType == .button)
        attachScreenshot("turn back")
        later.tap()
        XCTAssertTrue(banner.waitForNonExistence(timeout: 5))
        endWatchSession(app)
    }

    /// "Heading back" on the banner ends the alert for the session: the banner closes, the
    /// back to launch page says "Heading back", and no repeat comes 2 min later although
    /// the alert is still due.
    func testHeadingBackEndsTheAlert() {
        let app = startTurnaroundDemo()
        let banner = element("turnaround.banner", in: app)
        XCTAssertTrue(banner.waitForExistence(timeout: 90))
        let alertedAt = Date()
        let headingBack = app.buttons["turnaround.headingBack"]
        // Tap once it has finished sliding in: a tap mid-slide is lost (#317).
        waitForRest(headingBack, in: app)
        let armed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: headingBack)
        XCTAssertEqual(XCTWaiter().wait(for: [armed], timeout: 3), .completed)
        XCTAssertTrue(headingBack.isHittable)
        headingBack.tap()
        XCTAssertTrue(banner.waitForNonExistence(timeout: 5))
        waitForLabel(app.staticTexts["launch.turnaround"], "Heading back", timeout: 15)
        attachScreenshot("heading back")
        // The repeat would come 2 min after the alert.
        let quiet = 135 - Date().timeIntervalSince(alertedAt)
        XCTAssertFalse(banner.waitForExistence(timeout: max(quiet, 0)), "a repeat after Heading back")
        endWatchSession(app)
    }

    /// Launch takes precedence only while visible. The alert at 30 s remains on Launch
    /// while the demo kayak reaches 100 m at 40 s on the metrics page.
    @MainActor
    func testSwipeAwayFromTurnaroundRestoresCues() {
        let app = launchDemoApp(extraArguments: [
            "-settings.turnaround.kayak", "1", "-settings.distanceAlert.kayak", "0.05",
        ])
        let kayak = app.buttons["sport.kayak"]
        XCTAssertTrue(kayak.waitForExistence(timeout: 15))
        scrollTo(kayak, in: app)
        kayak.tap()
        let alert = element("turnaround.banner", in: app)
        XCTAssertTrue(alert.waitForExistence(timeout: 80))
        goToPage(2, app)
        let cue = element("distanceAlert.banner", in: app)
        XCTAssertTrue(cue.waitForExistence(timeout: 20))
        XCTAssertTrue(cue.label.contains("100 m"), cue.label)
        goToPage(4, app)
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        app.buttons["turnaround.later"].tap()
        endWatchSession(app)
    }

    /// The demo kayak with a 1 min turnaround budget, recording.
    private func startTurnaroundDemo() -> XCUIApplication {
        let app = launchDemoApp(extraArguments: ["-settings.turnaround.kayak", "1"])
        let kayak = app.buttons["sport.kayak"]
        XCTAssertTrue(kayak.waitForExistence(timeout: 15))
        scrollTo(kayak, in: app)
        kayak.tap()
        XCTAssertTrue(app.staticTexts["metric.speed"].waitForExistence(timeout: 15))
        return app
    }

    /// At the largest text size, "Not for navigation" stays on screen with the bearing,
    /// without scrolling (design review X-12).
    func testBackToLaunchPageAtLargestTextSize() {
        let app = launchDemoApp(extraArguments: [
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
        ])
        let kayak = app.buttons["sport.kayak"]
        XCTAssertTrue(kayak.waitForExistence(timeout: 15))
        scrollTo(kayak, in: app)
        kayak.tap()
        XCTAssertTrue(app.staticTexts["metric.speed"].waitForExistence(timeout: 15))
        goToPage(4, app)
        let bearing = app.staticTexts["launch.bearing"]
        waitForValue(bearing, "270 degrees true", contains: true, timeout: 30)
        let label = element("launch.notForNavigation", in: app)
        XCTAssertTrue(label.exists)
        attachScreenshot("back to launch at AX5")
        let screen = app.windows.firstMatch.frame
        XCTAssertTrue(screen.contains(label.frame), "\(label.frame) off screen \(screen)")
        XCTAssertTrue(screen.contains(bearing.frame), "bearing \(bearing.frame) off screen \(screen)")
        endWatchSession(app)
    }

    private func waitForValue(
        _ element: XCUIElement, _ value: String, contains: Bool = false, matches: Bool = false,
        timeout: TimeInterval = 15
    ) {
        let format = matches ? "value MATCHES %@" : contains ? "value CONTAINS %@" : "value == %@"
        let predicate = NSPredicate(format: format, value)
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        XCTAssertEqual(
            XCTWaiter().wait(for: [expectation], timeout: timeout), .completed,
            "\(element) never had value \(value); last: \(String(describing: element.value))")
    }

    /// The Action button (a stand-in, since UI tests can't press it): during a countdown a
    /// press starts recording now (kayak can't sync), then each press does the sport's
    /// action, here man-overboard, which opens the way-back page.
    func testActionButtonSkipsCountdownThenMarksManOverboard() {
        let app = launchDemoApp(extraArguments: [
            "-uiTestActionButton", "YES",
            "-settings.countdown.kayak", "1", "-demoCountdownSeconds", "60",
            "-settings.actionButton.kayak", "manOverboard",
        ])
        let kayak = app.buttons["sport.kayak"]
        XCTAssertTrue(kayak.waitForExistence(timeout: 15))
        scrollTo(kayak, in: app)
        kayak.tap()
        let action = app.buttons["debug.actionButton"]
        XCTAssertTrue(action.waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["metric.speed"].exists, "still counting down")
        action.tap()
        XCTAssertTrue(app.staticTexts["metric.speed"].waitForExistence(timeout: 15))
        action.tap()
        XCTAssertTrue(app.staticTexts["mob.distance"].waitForExistence(timeout: 10))
        // The bearing says "true", the arrow mode is shown, and the arrow is spoken relative
        // to the course, never the bow (Sol review of #287).
        waitForLabel(app.staticTexts["mob.arrowMode"], "Arrow: your course")
        XCTAssertTrue(app.staticTexts["mob.bearing"].label.hasSuffix("true"), app.staticTexts["mob.bearing"].label)
        let markLabel = NSPredicate(
            format: "label MATCHES %@",
            "Mark (behind you, relative to your course|1[5-9][0-9] degrees (left|right) of your course)")
        let arrow = element("mob.arrow", in: app)
        XCTAssertEqual(
            XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: markLabel, object: arrow)], timeout: 15),
            .completed, "arrow label: \(arrow.exists ? arrow.label : "missing")")
        attachScreenshot("action button man overboard")
        // Regression check from review: a press while a mark exists adds a second mark (the
        // first is kept, never discarded) and shows the way back again, even from another
        // page. MOB is page 1, so metrics is page 3.
        goToPage(3, app)
        XCTAssertTrue(app.staticTexts["metric.speed"].waitForExistence(timeout: 10))
        action.tap()
        XCTAssertTrue(app.staticTexts["mob.distance"].waitForExistence(timeout: 10))
        // The MOB page comes first, so the controls are page 2.
        endWatchSession(app, controlsPage: 2)
        // The marks outlive the session; clear both (the target, then the earlier one) so
        // later tests start on the sport cards.
        clearManOverboardMark(app)
        XCTAssertTrue(app.buttons["mob.clear"].waitForExistence(timeout: 10), "the first mark is still there")
        clearManOverboardMark(app)
        XCTAssertTrue(app.buttons["sport.kayak"].waitForExistence(timeout: 10))
    }
}
