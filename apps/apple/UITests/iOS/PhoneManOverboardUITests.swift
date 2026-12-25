import XCTest
import notify

/// Man-overboard on the iPhone (docs/PLAN.md §5, Phase 2 task 6): hold to mark, the way
/// back, the mark kept across a relaunch until cleared, and a mark made on the watch.
@MainActor
final class PhoneManOverboardUITests: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = false
    }

    /// Until a choice is made, the button shows for sailing and motorboating only (design
    /// review #8). Settings offers three explicit choices (touch review 07), each applies
    /// to the right sports, and the boat-sports default can be chosen again after a change.
    func testPhoneButtonDefaultsToBoatSportsAndCanBeToggled() {
        let immediateStart = ["-settings.countdown.kayak", "0", "-settings.countdown.sailing", "0"]
        var app = launchDemoApp(extraArguments: immediateStart)
        XCTAssertTrue(app.buttons["sport.kayak"].waitForExistence(timeout: 15))
        XCTAssertFalse(element("control.mob", in: app).exists)

        // Sailing shows it by default; kayak doesn't.
        let sailing = app.buttons["sport.sailing"]
        scrollTo(sailing, in: app)
        sailing.tap()
        XCTAssertTrue(app.buttons["control.pause"].waitForExistence(timeout: 15))
        XCTAssertTrue(element("control.mob", in: app).waitForExistence(timeout: 5))
        attachScreenshot("sailing with MOB by default")
        endSession(app)
        leaveSavedSession(app)
        waitForRest(sailing, in: app)
        XCTAssertFalse((sailing.value as? String ?? "").contains("0.00 nm"))
        attachScreenshot("short sailing outing")
        startKayak(app, waitForSpeed: false)
        XCTAssertFalse(element("control.mob", in: app).exists)
        endSession(app)
        leaveSavedSession(app)

        let setting = openButtonSetting(app)
        assertManOverboardChoice("boatSports", in: app)
        XCTAssertEqual(setting.value as? String, "Sailing & Motorboating")
        let footer = element("settings.manOverboardFooter", in: app)
        scrollFullyIntoView(footer, in: app)
        // The choice names the sports, so the footer keeps only how MOB works and the Watch note.
        XCTAssertEqual(footer.label, "Hold MOB on iPhone to mark a position. On Watch, tap MOB in Controls.")
        attachScreenshot("safety choices")
        // All Sports applies to every sport from then on, including the start screen.
        chooseManOverboard("allSports", in: app)
        XCTAssertEqual(setting.value as? String, "All Sports")
        app.tabBars.buttons["Record"].tap()
        XCTAssertTrue(element("control.mob", in: app).waitForExistence(timeout: 5))

        app = launchDemoApp(extraArguments: immediateStart, resetSettings: false)
        let mob = element("control.mob", in: app)
        XCTAssertTrue(mob.waitForExistence(timeout: 15))

        _ = openButtonSetting(app)
        assertManOverboardChoice("allSports", in: app)
        chooseManOverboard("off", in: app)
        app.tabBars.buttons["Record"].tap()
        XCTAssertTrue(app.buttons["sport.kayak"].waitForExistence(timeout: 5))
        XCTAssertTrue(mob.waitForNonExistence(timeout: 5))

        startKayak(app)
        XCTAssertFalse(mob.exists)
        app.buttons["control.pause"].tap()
        let save = app.buttons["control.save"]
        XCTAssertTrue(save.waitForExistence(timeout: 5))
        XCTAssertFalse(mob.exists)
        save.tap()
        confirmSessionSave(app)
        leaveSavedSession(app)

        // Turned off, it stays off for sailing too.
        scrollTo(sailing, in: app)
        sailing.tap()
        XCTAssertTrue(app.buttons["control.pause"].waitForExistence(timeout: 15))
        XCTAssertFalse(mob.exists)
        endSession(app)
        leaveSavedSession(app)

        // Choosing Sailing & Motorboating again restores the default exactly: not every sport.
        _ = openButtonSetting(app)
        chooseManOverboard("boatSports", in: app)
        app.tabBars.buttons["Record"].tap()
        XCTAssertTrue(app.buttons["sport.kayak"].waitForExistence(timeout: 5))
        XCTAssertFalse(mob.exists)
        scrollTo(sailing, in: app)
        sailing.tap()
        XCTAssertTrue(app.buttons["control.pause"].waitForExistence(timeout: 15))
        XCTAssertTrue(mob.waitForExistence(timeout: 5))
        endSession(app)
        leaveSavedSession(app)
        startKayak(app, waitForSpeed: false)
        XCTAssertFalse(mob.exists)
        endSession(app)
    }

    /// Exactly one of the three choices is selected.
    private func assertManOverboardChoice(
        _ choice: String, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line
    ) {
        for option in ["boatSports", "allSports", "off"] {
            let button = app.buttons["settings.manOverboard." + option]
            XCTAssertTrue(button.waitForExistence(timeout: 5), option, file: file, line: line)
            XCTAssertEqual(button.isSelected, option == choice, option, file: file, line: line)
            XCTAssertGreaterThanOrEqual(button.frame.height, 44, option, file: file, line: line)
        }
    }

    private func chooseManOverboard(_ choice: String, in app: XCUIApplication) {
        let button = app.buttons["settings.manOverboard." + choice]
        scrollFullyIntoView(button, in: app)
        button.tap()
        assertManOverboardChoice(choice, in: app)
    }

    func testHoldToMarkShowsTheWayBackAndSurvivesRelaunch() {
        let app = launchWithPhoneButton(extraArguments: [
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL",
            "-app.appearance", "light",
        ])
        startKayak(app)

        // A tap is not enough: MOB needs a hold, so a stray touch cannot mark.
        let mob = element("control.mob", in: app)
        XCTAssertTrue(mob.exists)
        XCTAssertGreaterThanOrEqual(mob.frame.height, 44)
        attachScreenshot("1 controls with MOB")
        mob.tap()
        let screen = element("mob.screen", in: app)
        XCTAssertFalse(screen.waitForExistence(timeout: 2))

        mob.press(forDuration: 1.2)
        let distance = app.staticTexts["mob.distance"]
        XCTAssertTrue(distance.waitForExistence(timeout: 10))
        // The demo boat heads east at 2.5 m/s: the mark falls behind, and the arrow follows
        // the course.
        waitForLabel(app.staticTexts["mob.arrowMode"], "Arrow relative to your course")
        // Spoken relative to the course, never the bow: the app has no heading (Sol review
        // of #287).
        assertCourseRelativeMarkLabel(element("mob.arrow", in: app))
        XCTAssertTrue(app.staticTexts["mob.bearing"].label.hasPrefix("Bearing 27"))
        XCTAssertTrue(element("mob.map", in: app).exists)
        XCTAssertTrue(app.staticTexts["label.notForNavigation"].exists)
        attachScreenshot("2 man overboard light")

        // Back on the session: the card and the map keep the mark in view.
        app.buttons["mob.done"].tap()
        let card = app.buttons["mob.card"]
        XCTAssertTrue(card.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["control.pause"].exists)
        attachScreenshot("3 session with MOB card")
        // With a mark set, the control shows the way back instead of moving the mark.
        mob.tap()
        XCTAssertTrue(distance.waitForExistence(timeout: 5))
        app.buttons["mob.done"].tap()

        // The mark survives the app being closed mid-session.
        app.terminate()
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 20))
        let relaunched = launchDemoApp(
            extraArguments: [
                "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL", "-app.appearance", "light",
            ], resetSettings: false)
        XCTAssertTrue(element("mob.screen", in: relaunched).waitForExistence(timeout: 15))
        // With no session, guidance comes from the phone's own location (in the demo
        // build, a still boat at the demo origin), pointing from north.
        XCTAssertTrue(relaunched.staticTexts["mob.distance"].waitForExistence(timeout: 10))
        waitForLabel(relaunched.staticTexts["mob.arrowMode"], "Arrow points from north")
        XCTAssertTrue(relaunched.buttons["mob.newSession"].exists)
        attachScreenshot("4 relaunched")

        clearMark(relaunched)
        XCTAssertTrue(relaunched.buttons["sport.kayak"].waitForExistence(timeout: 10))
    }

    func testLargestTextDarkKeepsMOBReachable() {
        let app = launchWithPhoneButton(extraArguments: [
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
            "-app.appearance", "dark",
        ])
        startKayak(app)
        let mob = element("control.mob", in: app)
        let pause = app.buttons["control.pause"]
        XCTAssertTrue(mob.isHittable)
        XCTAssertTrue(pause.isHittable)
        // Whole controls on screen and apart, not just a hittable sliver: on 440-pt phones
        // the side-by-side layout once let MOB overflow its slot, over Pause and off the edge.
        let window = app.windows.firstMatch.frame
        let mobFrame = mob.frame
        let pauseFrame = pause.frame
        XCTAssertTrue(window.contains(mobFrame), "MOB \(mobFrame) leaves the window \(window)")
        XCTAssertTrue(window.contains(pauseFrame), "Pause \(pauseFrame) leaves the window \(window)")
        XCTAssertFalse(mobFrame.intersects(pauseFrame), "MOB \(mobFrame) overlaps Pause \(pauseFrame)")
        attachScreenshot("5 controls largest text dark")

        mob.press(forDuration: 1.2)
        XCTAssertTrue(app.staticTexts["mob.distance"].waitForExistence(timeout: 10))
        attachScreenshot("6 man overboard largest text dark")

        // Clearing from the session returns to it with no mark.
        clearMark(app)
        XCTAssertTrue(element("mob.screen", in: app).waitForNonExistence(timeout: 10))
        XCTAssertFalse(app.buttons["mob.card"].exists)
        XCTAssertTrue(pause.waitForExistence(timeout: 5))
        attachScreenshot("7 cleared")
        endSession(app)
    }

    /// A mark made on the watch during a mirrored session shows on the phone: the demo
    /// mirror carries a mark 150 m north of the demo origin.
    func testWatchMarkStaysReachableWithPhoneButtonHidden() {
        var app = launchDemoApp(extraArguments: [
            "-settings.countdown.kayak", "0", "-demoWatchMirror", "-demoWatchMOB", "-app.appearance", "dark",
        ])
        startKayak(app, waitForSpeed: false)
        let distance = app.staticTexts["mob.distance"]
        XCTAssertTrue(distance.waitForExistence(timeout: 15))
        attachScreenshot("8 watch mark dark")
        app.buttons["mob.done"].tap()
        endSession(app)
        let watchStatus = element("status.watchWorkout", in: app)
        XCTAssertTrue(watchStatus.waitForExistence(timeout: 15))
        XCTAssertTrue(app.buttons["mob.card"].waitForExistence(timeout: 5))
        XCTAssertFalse(element("control.mob", in: app).exists)
        waitForStaleWatchStatus(watchStatus)
        app.buttons["mob.card"].tap()
        XCTAssertTrue(distance.waitForExistence(timeout: 5))

        // Relaunch without the demo watch connection, as if the watch disconnected.
        app = launchDemoApp(extraArguments: ["-settings.countdown.kayak", "1"], resetSettings: false)
        let newSession = app.buttons["mob.newSession"]
        XCTAssertTrue(newSession.waitForExistence(timeout: 15))
        newSession.tap()
        let card = app.buttons["mob.card"]
        XCTAssertTrue(card.waitForExistence(timeout: 5))
        card.tap()
        XCTAssertTrue(app.staticTexts["mob.distance"].waitForExistence(timeout: 5))
        app.buttons["mob.done"].tap()
        let kayak = app.buttons["sport.kayak"]
        scrollTo(kayak, in: app)
        kayak.tap()
        XCTAssertTrue(element("countdown.time", in: app).waitForExistence(timeout: 10))
        XCTAssertFalse(element("control.mob", in: app).exists)
        scrollTo(card, in: app)
        card.tap()
        XCTAssertTrue(app.staticTexts["mob.distance"].waitForExistence(timeout: 5))
        clearMark(app)
        XCTAssertTrue(app.buttons["countdown.cancel"].waitForExistence(timeout: 10))
        XCTAssertFalse(card.exists)
        app.buttons["countdown.cancel"].tap()
        app.alerts.buttons["Stop"].tap()
    }

    /// MOB during a countdown, before any local recording, marks from the phone's own
    /// location; after canceling, the mark fills the Record tab. Then MOB from the start
    /// screen itself.
    func testMarkDuringACountdownAndFromTheStartScreen() {
        let app = launchWithPhoneButton(countdownMinutes: 1, extraArguments: ["-app.appearance", "light"])
        let kayak = app.buttons["sport.kayak"]
        XCTAssertTrue(kayak.waitForExistence(timeout: 15))
        scrollTo(kayak, in: app)
        kayak.tap()
        XCTAssertTrue(element("countdown.time", in: app).waitForExistence(timeout: 10))
        let mob = element("control.mob", in: app)
        XCTAssertTrue(mob.waitForExistence(timeout: 5))
        attachScreenshot("9 countdown with MOB")
        mob.press(forDuration: 1.2)
        XCTAssertTrue(app.staticTexts["mob.distance"].waitForExistence(timeout: 10))
        attachScreenshot("10 marked during countdown")
        app.buttons["mob.done"].tap()

        app.buttons["countdown.cancel"].tap()
        app.alerts.buttons["Stop"].tap()
        XCTAssertTrue(app.buttons["mob.newSession"].waitForExistence(timeout: 10))
        clearMark(app)
        XCTAssertTrue(kayak.waitForExistence(timeout: 10))

        let startMOB = element("control.mob", in: app)
        XCTAssertTrue(startMOB.waitForExistence(timeout: 5))
        attachScreenshot("11 start screen with MOB")
        startMOB.press(forDuration: 1.2)
        XCTAssertTrue(app.staticTexts["mob.distance"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["mob.newSession"].exists)
        clearMark(app)
        XCTAssertTrue(kayak.waitForExistence(timeout: 10))
    }

    /// MOB during a mirrored watch session, with no local recording: the phone marks from
    /// its own location and keeps showing the watch's session.
    func testMarkDuringAMirroredWatchSession() {
        let app = launchWithPhoneButton(extraArguments: ["-demoWatchMirror", "-app.appearance", "dark"])
        startKayak(app, waitForSpeed: false)
        endSession(app)
        let watchStatus = element("status.watchWorkout", in: app)
        XCTAssertTrue(watchStatus.waitForExistence(timeout: 15))
        XCTAssertFalse(app.buttons["control.pause"].exists)
        let mob = element("control.mob", in: app)
        XCTAssertTrue(mob.waitForExistence(timeout: 5))
        attachScreenshot("12 mirrored session with MOB")
        mob.press(forDuration: 1.2)
        XCTAssertTrue(app.staticTexts["mob.distance"].waitForExistence(timeout: 10))
        attachScreenshot("13 marked during mirrored session")
        app.buttons["mob.done"].tap()
        XCTAssertTrue(app.buttons["mob.card"].waitForExistence(timeout: 5))
        waitForStaleWatchStatus(watchStatus)
        app.buttons["mob.card"].tap()
        clearMark(app)
        XCTAssertTrue(app.buttons["mob.card"].waitForNonExistence(timeout: 10))
    }

    /// With location denied, a MOB press says so at once, offers Settings, and keeps the
    /// press waiting rather than failing silently.
    func testDeniedLocationIsShownAtOnce() {
        let app = launchWithPhoneButton(extraArguments: ["-demoLocationIssue", "denied", "-app.appearance", "light"])
        let mob = element("control.mob", in: app)
        XCTAssertTrue(mob.waitForExistence(timeout: 15))
        mob.press(forDuration: 1.2)
        XCTAssertTrue(element("mob.locationIssue", in: app).waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["mob.openSettings"].exists)
        XCTAssertTrue(app.staticTexts["mob.pending"].exists)
        XCTAssertEqual(app.staticTexts["mob.waiting"].label, "Getting a position to mark")
        attachScreenshot("14 location denied")
        clearMark(app)
        XCTAssertTrue(app.buttons["sport.kayak"].waitForExistence(timeout: 10))
    }

    /// A new target while the Clear card is open closes the card, so the new guidance shows
    /// and the card can't describe the wrong thing. Here a press waits for a position (no
    /// location) when a mark arrives and becomes the target.
    func testClearCardClosesWhenTheTargetChanges() {
        // The setting as an argument: the demo watch session covers the tabs from launch.
        let app = launchDemoApp(extraArguments: [
            "-app.showManOverboardButton", "1", "-demoWatchMirror", "-demoWatchMOBOnRequest",
            "-demoLocationIssue", "denied", "-app.appearance", "dark",
        ])
        // The demo watch session starts at launch here, with no phone recording.
        XCTAssertTrue(element("status.watchWorkout", in: app).waitForExistence(timeout: 15))
        let mob = element("control.mob", in: app)
        XCTAssertTrue(mob.waitForExistence(timeout: 5))
        mob.press(forDuration: 1.2)
        XCTAssertTrue(app.staticTexts["mob.pending"].waitForExistence(timeout: 5))

        let clear = app.buttons["mob.clear"]
        if !clear.isHittable { scrollTo(clear, in: app) }
        XCTAssertEqual(clear.label, "Cancel press")
        clear.tap()
        let title = app.staticTexts["confirmation.title"]
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        XCTAssertEqual(title.label, "Cancel this MOB press?")
        attachScreenshot("15 cancel press card dark")

        // The watch marks now, with the card open, and its mark becomes the target: the card
        // closes by itself, and Clear now offers to clear the watch's mark. (A mark a fixed time
        // after the press could come before a slow machine had opened the card, #415.)
        XCTAssertEqual(notify_post("app.madegood.demo.watchMOB"), UInt32(NOTIFY_STATUS_OK))
        XCTAssertTrue(title.waitForNonExistence(timeout: 15), "the card stayed open for a new target")
        let origin = app.staticTexts["mob.origin"]
        XCTAssertTrue(origin.waitForExistence(timeout: 5))
        XCTAssertTrue(origin.label.hasPrefix("Marked on Apple Watch"), origin.label)
        XCTAssertEqual(clear.label, "Clear mark")
        // The phone's press still waits for its own position.
        XCTAssertTrue(app.staticTexts["mob.pending"].exists)
        attachScreenshot("16 watch mark replaced the card")
    }

    /// Opens Settings at the man-overboard choices and returns their heading, whose value
    /// is the current choice.
    private func openButtonSetting(_ app: XCUIApplication) -> XCUIElement {
        let settings = app.tabBars.buttons["Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 15))
        settings.tap()
        let heading = element("settings.showManOverboardButton", in: app)
        scrollFullyIntoView(heading, in: app)
        if !app.buttons["settings.manOverboard.boatSports"].exists { heading.tap() }
        return heading
    }

    private func launchWithPhoneButton(countdownMinutes: Int = 0, extraArguments: [String]) -> XCUIApplication {
        let app = launchDemoApp(extraArguments: ["-settings.countdown.kayak", String(countdownMinutes)] + extraArguments)
        _ = openButtonSetting(app)
        chooseManOverboard("allSports", in: app)
        app.tabBars.buttons["Record"].tap()
        return app
    }

    private func startKayak(_ app: XCUIApplication, waitForSpeed: Bool = true) {
        // At the largest text sizes Kayak is a lazy row far below the fold, so wait for the
        // start list itself and let scrollTo bring Kayak into being.
        let anySport = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'sport.'")).firstMatch
        XCTAssertTrue(anySport.waitForExistence(timeout: 15))
        let kayak = app.buttons["sport.kayak"]
        scrollTo(kayak, in: app)
        kayak.tap()
        XCTAssertTrue(app.buttons["control.pause"].waitForExistence(timeout: 15))
        if waitForSpeed {
            waitForMetricValue(element("metric.speed", in: app), "9.0 kilometers per hour")
        }
    }

    /// The demo watch sends one snapshot, so 15 s later its status grows to "Status unknown"
    /// and moves the mark's card below it. Wait for that: a tap found the card before it moved
    /// and landed after (#415).
    private func waitForStaleWatchStatus(_ status: XCUIElement) {
        XCTAssertTrue(
            waitUntil(status, NSPredicate(format: "label CONTAINS %@", "Status unknown"), timeout: 20),
            "the watch status never went stale: \(status.exists ? status.label : "missing")")
    }

    private func clearMark(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let clear = app.buttons["mob.clear"]
        if !clear.isHittable { scrollTo(clear, in: app, file: file, line: line) }
        clear.tap()
        let confirm = app.buttons["mob.confirmClear"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5), file: file, line: line)
        // At the largest text sizes the card scrolls.
        if !confirm.isHittable { scrollTo(confirm, in: app, file: file, line: line) }
        confirm.tap()
    }

    /// The man-overboard arrow's VoiceOver label for a mark behind a boat heading east.
    func assertCourseRelativeMarkLabel(
        _ arrow: XCUIElement, file: StaticString = #filePath, line: UInt = #line
    ) {
        let pattern =
            "Mark (behind you, relative to your course|1[5-9][0-9] degrees (left|right) of your course)"
        XCTAssertTrue(
            waitUntil(arrow, NSPredicate(format: "label MATCHES %@", pattern), timeout: 15),
            "arrow label: \(arrow.exists ? arrow.label : "missing")", file: file, line: line)
    }

}
