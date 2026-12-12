import XCTest

/// The on-device session debrief (docs/session-debrief.md) with the demo model: the card
/// shows only with the setting on and the model available, and its suggested name changes
/// nothing until the user saves it. The setting is hidden when the model is unavailable.
final class PhoneSessionDebriefUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testCardShowsWithTheSettingOnAndItsNameIsOnlyASuggestion() {
        let app = launchDemoHistory(extraArguments: ["-demoOmitMapKit", "-demoDebrief", "-debrief.enabled", "YES"])
        openSailing(in: app)
        expandSessionPanel(in: app)

        // Below the stats, further down than the panel shows at first.
        let first = app.staticTexts["debrief.observation.0"]
        XCTAssertTrue(app.staticTexts["stat.Moving time"].waitForExistence(timeout: 20))
        scrollTo(first, in: app, column: 0.025)
        XCTAssertTrue(first.label.hasPrefix("Distance: "), first.label)
        // The app writes the sentence around the comparison the fake model chose.
        let second = app.staticTexts["debrief.observation.1"]
        XCTAssertTrue(second.exists)
        XCTAssertTrue(second.label.hasPrefix("Best 10-second average speed, "), second.label)
        XCTAssertTrue(second.label.contains(", was faster than average speed while moving, "), second.label)
        XCTAssertFalse(app.staticTexts["debrief.unavailable"].exists)
        attachScreenshot("session debrief")

        // The suggested name fills in the editor; Cancel keeps the session unnamed.
        let useTitle = app.buttons["debrief.useTitle"]
        scrollTo(useTitle, in: app, column: 0.025)
        XCTAssertEqual(useTitle.label, "Suggested name, Lap session")
        useTitle.tap()
        let name = element("details.name", in: app)
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        XCTAssertEqual(name.value as? String, "Lap session")
        XCTAssertTrue(app.buttons["details.save"].isEnabled)
        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.navigationBars["Sailing"].waitForExistence(timeout: 5))
        XCTAssertTrue(useTitle.waitForExistence(timeout: 5))

        // Settings shows the setting, on.
        app.navigationBars.buttons.firstMatch.tap()
        app.tabBars.buttons["Settings"].tap()
        let toggle = app.switches["settings.sessionDebrief"]
        XCTAssertTrue(app.switches["settings.localWeather"].waitForExistence(timeout: 5))
        scrollTo(toggle, in: app)
        XCTAssertEqual(toggle.value as? String, "1")
    }

    @MainActor
    func testCardIsAbsentWithTheSettingOff() {
        let app = launchDemoHistory(extraArguments: ["-demoOmitMapKit", "-demoDebrief"])
        app.tabBars.buttons["Settings"].tap()
        let toggle = app.switches["settings.sessionDebrief"]
        XCTAssertTrue(app.switches["settings.localWeather"].waitForExistence(timeout: 5))
        scrollTo(toggle, in: app)
        XCTAssertEqual(toggle.value as? String, "0", "the debrief is off until the user turns it on")
        XCTAssertTrue(app.staticTexts["settings.sessionDebriefFooter"].exists)

        openSailing(in: app)
        assertNoDebrief(in: app)
    }

    @MainActor
    func testUnavailableModelHidesTheSettingAndTheCard() {
        let app = launchDemoHistory(extraArguments: [
            "-demoOmitMapKit", "-demoDebriefUnavailable", "-debrief.enabled", "YES",
        ])
        openSailing(in: app)
        assertNoDebrief(in: app)

        app.navigationBars.buttons.firstMatch.tap()
        app.tabBars.buttons["Settings"].tap()
        // Load the rows after Health & Safety where the on-device features would appear.
        XCTAssertTrue(app.switches["settings.localWeather"].waitForExistence(timeout: 5))
        scrollTo(element("settings.exportAll", in: app), in: app)
        XCTAssertFalse(app.switches["settings.sessionDebrief"].exists)
        XCTAssertFalse(app.staticTexts["settings.sessionDebriefFooter"].exists)
    }

    /// With the section after the card's place in view (the heart-rate chart, after the
    /// stats), no part of the card exists.
    @MainActor
    private func assertNoDebrief(in app: XCUIApplication) {
        expandSessionPanel(in: app)
        XCTAssertTrue(app.staticTexts["stat.Moving time"].waitForExistence(timeout: 20))
        scrollTo(app.staticTexts["Heart rate (bpm)"], in: app, column: 0.025)
        for identifier in ["debrief.writing", "debrief.observation.0", "debrief.unavailable"] {
            XCTAssertFalse(element(identifier, in: app).exists, identifier)
        }
        XCTAssertFalse(app.staticTexts["Debrief"].exists)
    }

    @MainActor
    private func openSailing(in app: XCUIApplication) {
        app.tabBars.buttons["History"].tap()
        let card = app.buttons.matching(identifier: "session.row")
            .containing(NSPredicate(format: "label == %@", "Sailing")).firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 15))
        card.tap()
        XCTAssertTrue(app.buttons["session.panel.handle"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.navigationBars["Sailing"].waitForExistence(timeout: 5))
    }
}
