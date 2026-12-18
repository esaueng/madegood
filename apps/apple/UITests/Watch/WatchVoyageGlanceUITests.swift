import XCTest

/// The voyage the iPhone is recording, on the watch (#126), from the glances the demo sends
/// as the phone would (`-demoVoyageGlance`, Debug builds, no phone): a leg under way with its
/// time, distance, speed and course and the latest entry, then a new entry, then moored
/// waiting for the next leg.
final class WatchVoyageGlanceUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    func testVoyageGlanceFromTheStartScreen() {
        let app = launchDemoApp(extraArguments: ["-demoVoyageGlance"])
        let card = element("voyage.card", in: app)
        XCTAssertTrue(card.waitForExistence(timeout: 15))
        XCTAssertTrue(card.label.contains("Demo passage"), card.label)
        card.tap()

        let phase = app.staticTexts["voyage.phase"]
        XCTAssertTrue(phase.waitForExistence(timeout: 10))
        XCTAssertEqual(phase.label, "Leg recording · Under way")
        XCTAssertTrue(
            element("voyage.legTime", in: app).label.contains("2h 15m"), element("voyage.legTime", in: app).label)
        XCTAssertTrue(element("voyage.distance", in: app).exists)
        XCTAssertTrue(element("voyage.speed", in: app).exists)
        XCTAssertTrue(element("voyage.course", in: app).label.contains("225°T"))
        let entry = element("voyage.lastEntry", in: app)
        XCTAssertTrue(entry.label.contains("Engine off"), entry.label)
        attachScreenshot("1 under way")

        // A new entry on the phone.
        let reefed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label CONTAINS %@", "Reefed"), object: entry)
        XCTAssertEqual(XCTWaiter().wait(for: [reefed], timeout: 15), .completed, entry.label)
        attachScreenshot("2 new entry")

        // Arrived: moored, waiting for the next leg; no leg figures.
        waitForLabel(phase, "Waiting to leave · Moored", timeout: 15)
        XCTAssertFalse(element("voyage.legTime", in: app).exists)
        XCTAssertFalse(element("voyage.speed", in: app).exists)
        XCTAssertTrue(entry.exists)
        attachScreenshot("3 moored")
    }

    /// Man overboard from the voyage page (no session on the watch): the press marks (or
    /// waits for a fix) and the watch shows the way back; clearing returns to the start.
    func testManOverboardFromTheVoyagePage() {
        let app = launchDemoApp(extraArguments: ["-demoVoyageGlance", "-demoVoyageLog"])
        let card = element("voyage.card", in: app)
        XCTAssertTrue(card.waitForExistence(timeout: 15))
        card.tap()
        let mob = app.buttons["voyage.mob"]
        XCTAssertTrue(mob.waitForExistence(timeout: 10))
        XCTAssertTrue(mob.isHittable, "first on the page, no scrolling")
        attachScreenshot("1 voyage page with MOB")
        mob.tap()

        let clear = app.buttons["mob.clear"]
        XCTAssertTrue(clear.waitForExistence(timeout: 10))
        attachScreenshot("2 man overboard")
        clear.tap()
        let confirm = app.buttons["mob.clearConfirm"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 10))
        confirm.tap()
        XCTAssertTrue(card.waitForExistence(timeout: 10), "back to the start screen")
    }

    /// A one-tap entry from the watch: the list offers the engine as the log last gave it,
    /// and the entry shows as the voyage's latest (`-demoVoyageLog` saves it as the phone
    /// would and keeps the leg under way).
    func testQuickLogEntryFromTheWatch() {
        let app = launchDemoApp(extraArguments: ["-demoVoyageGlance", "-demoVoyageLog"])
        let card = element("voyage.card", in: app)
        XCTAssertTrue(card.waitForExistence(timeout: 15))
        card.tap()

        let log = element("voyage.log", in: app)
        XCTAssertTrue(log.waitForExistence(timeout: 10))
        scrollTo(log, in: app)
        log.tap()
        let engine = element("voyage.log.engineOn", in: app)
        XCTAssertTrue(engine.waitForExistence(timeout: 10), "the engine is off: Engine On is offered")
        XCTAssertFalse(element("voyage.log.engineOff", in: app).exists)
        XCTAssertFalse(element("voyage.log.hourly", in: app).exists)
        attachScreenshot("1 log list")
        let reef = element("voyage.log.reef", in: app)
        scrollTo(reef, in: app)
        reef.tap()

        let status = element("voyage.log.status", in: app)
        XCTAssertTrue(status.waitForExistence(timeout: 10))
        waitForLabel(status, "Logged: Reefed", timeout: 10)
        let entry = element("voyage.lastEntry", in: app)
        XCTAssertTrue(entry.label.contains("Reefed"), entry.label)
        attachScreenshot("2 logged")

        // Engine On logged: the list now offers Engine Off.
        scrollTo(log, in: app)
        log.tap()
        let engineOn = element("voyage.log.engineOn", in: app)
        XCTAssertTrue(engineOn.waitForExistence(timeout: 10))
        engineOn.tap()
        waitForLabel(status, "Logged: Engine on", timeout: 10)
        scrollTo(log, in: app)
        log.tap()
        XCTAssertTrue(element("voyage.log.engineOff", in: app).waitForExistence(timeout: 10))
    }
}
