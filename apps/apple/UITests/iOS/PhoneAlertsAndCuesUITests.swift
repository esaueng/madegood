import XCTest

/// A sport's alerts, spoken cues and paddling targets, one tap below its settings (design
/// review X-8, X-10, X-14, TGT-9, TGT-14): the Settings row and the "Alerts and cues" row
/// say what is on, a distance alert cue with no distance alert says so, the bound pickers
/// read "From" and "To", and a bound between the steps shows as "≈".
final class PhoneAlertsAndCuesUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    func testAlertsAndCuesPage() {
        let app = launchDemoApp(extraArguments: [
            "-settings.speakDistanceAlerts.kayak", "1", "-settings.speedUnit.kayak", "kn",
            "-settings.targetStrokeRate.kayak", "50,58", "-settings.targetSpeed.kayak", "1.5,2",
        ])
        app.tabBars.buttons["Settings"].tap()
        let row = app.buttons["settings.sport.kayak"]
        scrollTo(row, in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        // The distance alert cue cannot fire without a distance alert, so it is not "cues".
        XCTAssertTrue(row.label.contains("targets"), row.label)
        XCTAssertFalse(row.label.contains("cues"), row.label)
        row.tap()

        let alertsAndCues = app.buttons["sportSettings.alertsAndCues"]
        XCTAssertTrue(alertsAndCues.waitForExistence(timeout: 10))
        XCTAssertTrue(alertsAndCues.label.hasSuffix("Targets"), alertsAndCues.label)
        XCTAssertFalse(alertsAndCues.label.contains("Cues"), alertsAndCues.label)
        attachScreenshot("kayak settings")
        scrollTo(alertsAndCues, in: app)
        alertsAndCues.tap()

        // On with no distance alert: shown, and the toggle waits for an alert.
        let speakAlerts = app.switches["sportSettings.speakDistanceAlerts"]
        XCTAssertTrue(speakAlerts.waitForExistence(timeout: 10))
        XCTAssertEqual(speakAlerts.value as? String, "1")
        XCTAssertFalse(speakAlerts.isEnabled)
        XCTAssertTrue(speakAlerts.label.contains("Set a distance alert first"), speakAlerts.label)
        XCTAssertTrue(app.buttons["sportSettings.speakEvery"].label.contains("On a timer"))
        // Not recording: the sample can play.
        XCTAssertTrue(app.buttons["sportSettings.playCueSample"].isEnabled)
        attachScreenshot("alerts and cues")

        let from = app.buttons["sportSettings.targetStrokeRateLow"]
        scrollTo(from, in: app)
        XCTAssertEqual(from.label, "Stroke rate target from, 50 spm")
        // 2 m/s is 3.89 kn: "≈3.9 kn" among the 0.5 kn steps on screen (see the screenshot),
        // and VoiceOver reads it exactly, in the row's label and value.
        let to = app.buttons["sportSettings.targetSpeedHigh"]
        scrollTo(to, in: app)
        XCTAssertEqual(to.label, "Speed target to, Current, 3.89 kn")
        XCTAssertEqual(to.value as? String, "3.89 kn", "value: \(String(describing: to.value))")
        attachScreenshot("speed to row")
        // Review finding (#286): inside the menu, the off-grid option reads exactly too.
        to.tap()
        let exactOption = app.buttons["Current, 3.89 kn"].firstMatch
        XCTAssertTrue(exactOption.waitForExistence(timeout: 10), "the menu's off-grid option is not read exactly")
        XCTAssertFalse(app.buttons["≈3.9 kn"].exists)
        attachScreenshot("speed to menu")
        // Picking the current value changes nothing and closes the menu.
        exactOption.tap()
        XCTAssertTrue(to.waitForExistence(timeout: 10))
        XCTAssertEqual(to.value as? String, "3.89 kn")
        attachScreenshot("targets")

        // Setting a distance alert enables the cue and clears the note. The alert is the
        // form's first row: scrolled down to the targets, the lazy form has dropped it. Coming
        // back from above, it first shows under the floating navigation bar, so clear it.
        let distanceAlert = app.buttons["sportSettings.distanceAlert"]
        scrollTo(distanceAlert, in: app, unloaded: .above)
        scrollFullyIntoView(distanceAlert, in: app)
        distanceAlert.tap()
        let every = app.buttons["Every 1 km"].firstMatch
        XCTAssertTrue(every.waitForExistence(timeout: 10))
        every.tap()
        XCTAssertTrue(speakAlerts.waitForExistence(timeout: 10))
        XCTAssertTrue(speakAlerts.isEnabled)
        XCTAssertFalse(speakAlerts.label.contains("Set a distance alert first"), speakAlerts.label)

        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(alertsAndCues.waitForExistence(timeout: 10))
        XCTAssertTrue(alertsAndCues.label.contains("Every 1 km · Cues · Targets"), alertsAndCues.label)
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        XCTAssertTrue(row.label.contains("alert 1 km · cues · targets"), row.label)
    }

    /// Review finding (#286): 1.8 m/s is 3.49892 kn, beside the 3.5 kn step. The menu offers
    /// both, so VoiceOver must not read both as "3.5 kn": the bound reads "Current, 3.499 kn",
    /// and picking it keeps it.
    func testOffGridBoundBesideAStepReadsDistinctly() {
        let app = launchDemoApp(extraArguments: [
            "-settings.speedUnit.kayak", "kn", "-settings.targetSpeed.kayak", "1.5,1.8",
        ])
        app.tabBars.buttons["Settings"].tap()
        let row = app.buttons["settings.sport.kayak"]
        scrollTo(row, in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        let alertsAndCues = app.buttons["sportSettings.alertsAndCues"]
        XCTAssertTrue(alertsAndCues.waitForExistence(timeout: 10))
        scrollTo(alertsAndCues, in: app)
        alertsAndCues.tap()

        let to = app.buttons["sportSettings.targetSpeedHigh"]
        XCTAssertTrue(app.buttons["sportSettings.distanceAlert"].waitForExistence(timeout: 10))
        scrollTo(to, in: app)
        XCTAssertEqual(to.value as? String, "3.499 kn")
        to.tap()
        let current = app.buttons["Current, 3.499 kn"].firstMatch
        XCTAssertTrue(current.waitForExistence(timeout: 10), "the off-grid bound does not read distinctly")
        let step = app.buttons.matching(NSPredicate(format: "label == %@", "3.5 kn"))
        XCTAssertEqual(step.count, 1, "the bound and the 3.5 kn step read the same")
        attachScreenshot("speed to menu beside a step")
        current.tap()
        XCTAssertTrue(to.waitForExistence(timeout: 10))
        XCTAssertEqual(to.value as? String, "3.499 kn", "keeping the bound changed it")
    }
}
