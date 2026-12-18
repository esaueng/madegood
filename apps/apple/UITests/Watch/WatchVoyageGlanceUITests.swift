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
        XCTAssertTrue(element("voyage.legTime", in: app).label.contains("2h 15m"), element("voyage.legTime", in: app).label)
        XCTAssertTrue(element("voyage.distance", in: app).exists)
        XCTAssertTrue(element("voyage.speed", in: app).exists)
        XCTAssertTrue(element("voyage.course", in: app).label.contains("225°T"))
        let entry = element("voyage.lastEntry", in: app)
        XCTAssertTrue(entry.label.contains("Engine off"), entry.label)
        attachScreenshot("1 under way")

        // A new entry on the phone.
        let reefed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS %@", "Reefed"), object: entry)
        XCTAssertEqual(XCTWaiter().wait(for: [reefed], timeout: 15), .completed, entry.label)
        attachScreenshot("2 new entry")

        // Arrived: moored, waiting for the next leg; no leg figures.
        waitForLabel(phase, "Waiting to leave · Moored", timeout: 15)
        XCTAssertFalse(element("voyage.legTime", in: app).exists)
        XCTAssertFalse(element("voyage.speed", in: app).exists)
        XCTAssertTrue(entry.exists)
        attachScreenshot("3 moored")
    }
}
