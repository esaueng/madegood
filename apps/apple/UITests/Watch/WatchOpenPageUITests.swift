import XCTest

/// Pages open over the start screen while something outside them changes what is under them:
/// the Action button starts a session, or Siri or a control sets a man-overboard mark
/// (`-uiTestOutsidePresses`). The page stays, and Back leads to the session or the way back.
/// They hold for every way the pages are opened, which changed in #429.
final class WatchOpenPageUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    private func launch(_ arguments: [String] = ["-uiTestOutsidePresses"]) -> XCUIApplication {
        launchDemoApp(extraArguments: ["-demoVoyageGlance", "-demoVoyageLog"] + arguments)
    }

    func testASessionStartsUnderAlertsAndCues() {
        let app = launch()
        openAlertsAndCues(app)
        press("debug.start", in: app)
        goBack(from: "Alerts", in: app)
        goBack(from: "Kayak", in: app)
        XCTAssertTrue(app.staticTexts["metric.speed"].waitForExistence(timeout: 15), "not on the session")
        XCTAssertFalse(app.navigationBars.buttons["Back"].exists)
    }

    func testASessionStartsUnderTheVoyageLog() {
        let app = launch()
        openVoyageLog(app)
        press("debug.start", in: app)
        goBack(from: "Log", in: app)
        goBack(from: "Voyage", in: app)
        XCTAssertTrue(app.staticTexts["metric.speed"].waitForExistence(timeout: 15), "not on the session")
    }

    func testASessionStartsUnderTheAboutPages() {
        let app = launch()
        let about = app.buttons["start.about"].firstMatch
        XCTAssertTrue(about.waitForExistence(timeout: 15))
        about.tap()
        let diagnostics = app.buttons["about.transferDiagnostics"]
        scrollTo(diagnostics, in: app)
        diagnostics.tap()
        XCTAssertTrue(app.navigationBars["Waiting to send"].waitForExistence(timeout: 10))
        press("debug.start", in: app)
        goBack(from: "Waiting to send", in: app)
        XCTAssertTrue(diagnostics.waitForExistence(timeout: 10))
        goBack(from: "MadeGood", in: app)
        XCTAssertTrue(app.staticTexts["metric.speed"].waitForExistence(timeout: 15), "not on the session")
    }

    /// The way back under an open page, then the pages over the way back: New session, a
    /// sport's settings and its alerts, each left with Back.
    func testAMarkIsSetUnderAlertsAndCues() {
        let app = launch()
        openAlertsAndCues(app)
        press("debug.mark", in: app)
        goBack(from: "Alerts", in: app)
        goBack(from: "Kayak", in: app)
        let clear = app.buttons["mob.clear"]
        XCTAssertTrue(clear.waitForExistence(timeout: 10), "not on the way back")

        let newSession = app.buttons["mob.newSession"]
        scrollTo(newSession, in: app)
        newSession.tap()
        openAlertsAndCues(app)
        goBack(from: "Alerts", in: app)
        goBack(from: "Kayak", in: app)
        XCTAssertTrue(app.buttons["sport.kayak"].waitForExistence(timeout: 10), "not on New session")
        goBack(from: "MadeGood", in: app)
        XCTAssertTrue(clear.waitForExistence(timeout: 10), "not on the way back")
    }

    /// A sport started on New session shows its session, with nothing over it.
    func testNewSessionGivesWayToTheSession() {
        let app = openNewSession()
        startKayak(app)
        XCTAssertTrue(app.staticTexts["metric.speed"].waitForExistence(timeout: 15), "not on the session")
        XCTAssertFalse(app.navigationBars.buttons["Back"].exists)
        endWatchSession(app, controlsPage: 2)  // the way back is page 1
        XCTAssertTrue(app.buttons["mob.newSession"].waitForExistence(timeout: 10), "not on the way back")
    }

    /// With a countdown, which must be in reach at once.
    func testNewSessionGivesWayToTheCountdown() {
        let app = openNewSession(["-settings.countdown.kayak", "1", "-demoCountdownSeconds", "120"])
        startKayak(app)
        let startNow = app.buttons["countdown.startNow"]
        XCTAssertTrue(startNow.waitForExistence(timeout: 10), "not on the countdown")
        startNow.tap()
        XCTAssertTrue(app.staticTexts["metric.speed"].waitForExistence(timeout: 15), "not on the session")
        XCTAssertFalse(app.navigationBars.buttons["Back"].exists)
    }

    /// A start from outside leaves New session open, as every other page.
    func testASessionStartsUnderNewSession() {
        let app = openNewSession(["-uiTestOutsidePresses"])
        press("debug.start", in: app)
        XCTAssertFalse(app.staticTexts["metric.speed"].waitForExistence(timeout: 5), "New session closed")
        goBack(from: "MadeGood", in: app)
        XCTAssertTrue(app.staticTexts["metric.speed"].waitForExistence(timeout: 15), "not on the session")
    }

    /// The log open for a voyage never becomes the next one's: an entry would go to it.
    func testTheVoyageLogClosesWhenAnotherVoyageTakesItsPlace() {
        let app = launch(["-uiTestVoyageChanges"])
        openVoyageLog(app)
        press("debug.voyageNext", in: app)
        waitForVoyagePage(app)
        waitForLabel(app.staticTexts["voyage.name"], "Next passage")
        XCTAssertFalse(element("voyage.lastEntry", in: app).exists, "logged in the next voyage")
    }

    func testTheVoyageLogClosesWhenItsVoyageEnds() {
        let app = launch(["-uiTestVoyageChanges"])
        openVoyageLog(app)
        press("debug.voyageEnd", in: app)
        waitForVoyagePage(app)
        XCTAssertTrue(element("voyage.none", in: app).waitForExistence(timeout: 10))
        press("debug.voyageNext", in: app)
        waitForLabel(app.staticTexts["voyage.name"], "Next passage")
        XCTAssertFalse(element("voyage.log.engineOn", in: app).exists, "the next voyage's log opened")
    }

    private func waitForVoyagePage(_ app: XCUIApplication, line: UInt = #line) {
        XCTAssertTrue(app.navigationBars["Voyage"].waitForExistence(timeout: 10), "the log stayed open", line: line)
        XCTAssertFalse(element("voyage.log.engineOn", in: app).exists, line: line)
    }

    /// New session, over the way back to a mark set at launch.
    private func openNewSession(_ arguments: [String] = []) -> XCUIApplication {
        let app = launch(["-uiTestManOverboardPress"] + arguments)
        let newSession = app.buttons["mob.newSession"]
        XCTAssertTrue(newSession.waitForExistence(timeout: 15))
        scrollTo(newSession, in: app)
        newSession.tap()
        XCTAssertTrue(app.buttons["sport.kayak"].waitForExistence(timeout: 10))
        return app
    }

    private func startKayak(_ app: XCUIApplication) {
        let kayak = app.buttons["sport.kayak"]
        scrollTo(kayak, in: app)
        kayak.tap()
    }

    /// By its place: XCTest finds no point to tap on a stand-in with a card right under it.
    private func press(_ identifier: String, in app: XCUIApplication) {
        app.buttons[identifier].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    }

    private func openAlertsAndCues(_ app: XCUIApplication) {
        let settings = app.buttons["sportSettings.open.kayak"]
        XCTAssertTrue(settings.waitForExistence(timeout: 15))
        scrollTo(settings, in: app)
        settings.tap()
        XCTAssertTrue(app.buttons["sportSettings.firstScreen"].waitForExistence(timeout: 10))
        let alertsAndCues = app.buttons["sportSettings.alertsAndCues"]
        scrollTo(alertsAndCues, in: app)
        alertsAndCues.tap()
        XCTAssertTrue(app.buttons["sportSettings.distanceAlert"].waitForExistence(timeout: 10))
    }

    private func openVoyageLog(_ app: XCUIApplication) {
        let card = element("voyage.card", in: app)
        XCTAssertTrue(card.waitForExistence(timeout: 15))
        card.tap()
        let log = element("voyage.log", in: app)
        XCTAssertTrue(log.waitForExistence(timeout: 10))
        scrollTo(log, in: app)
        log.tap()
        XCTAssertTrue(element("voyage.log.engineOn", in: app).waitForExistence(timeout: 10))
    }

    /// Back, from the page with this title: it must still be the open one.
    private func goBack(from title: String, in app: XCUIApplication, line: UInt = #line) {
        XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 10), "\(title) closed", line: line)
        let back = app.navigationBars[title].buttons["Back"]
        XCTAssertTrue(back.waitForExistence(timeout: 10), line: line)
        back.tap()
    }
}
