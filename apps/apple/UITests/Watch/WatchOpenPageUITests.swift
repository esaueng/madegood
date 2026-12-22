import XCTest

/// Pages open over the start screen while something outside them changes what is under them:
/// the Action button starts a session, or Siri or a control sets a man-overboard mark
/// (`-uiTestOutsidePresses`). The page stays, and Back leads to the session or the way back.
/// They hold for every way the pages are opened, which changed in #429.
final class WatchOpenPageUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    private func launch() -> XCUIApplication {
        launchDemoApp(extraArguments: ["-uiTestOutsidePresses", "-demoVoyageGlance", "-demoVoyageLog"])
    }

    func testASessionStartsUnderAlertsAndCues() {
        let app = launch()
        openAlertsAndCues(app)
        app.buttons["debug.start"].tap()
        goBack(from: "Alerts", in: app)
        goBack(from: "Kayak", in: app)
        XCTAssertTrue(app.staticTexts["metric.speed"].waitForExistence(timeout: 15), "not on the session")
        XCTAssertFalse(app.navigationBars.buttons["Back"].exists)
    }

    func testASessionStartsUnderTheVoyageLog() {
        let app = launch()
        openVoyageLog(app)
        app.buttons["debug.start"].tap()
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
        app.buttons["debug.start"].tap()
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
        app.buttons["debug.mark"].tap()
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
