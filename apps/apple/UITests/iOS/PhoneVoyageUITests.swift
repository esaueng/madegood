import CoreLocation
import XCTest

final class PhoneVoyageUITests: XCTestCase {
    @MainActor func testRelaunchRestartsTheActiveLegAndShowsTheGap() throws {
        continueAfterFailure = false
        // A teardown block, not `defer`: it also runs after a failed assertion stops the
        // test, so a recording leg never keeps receiving fixes into the next test.
        addTeardownBlock { @MainActor in XCUIDevice.shared.location = nil }

        let name = "Synthetic passage \(UUID().uuidString.prefix(8))"
        let app = XCUIApplication()
        app.launchEnvironment["MADEGOOD_TEST_VOYAGES"] = UUID().uuidString
        resetLocationPermission(app)
        allowLocationWhileUsing(during: {
            launchFresh(app)
            openVoyages(in: app)
            app.buttons["New Voyage"].tap()
            let form = app.alerts["New Voyage"]
            let field = form.textFields.firstMatch
            XCTAssertTrue(field.waitForExistence(timeout: 10))
            field.tap()
            field.typeText(name)
            form.buttons["Create"].tap()

            let start = app.buttons["Start Leg"]
            XCTAssertTrue(start.waitForExistence(timeout: 10))
            start.tap()
        })
        simulatePosition(longitude: -30)
        let lastFix = element("voyage.lastSavedPosition", in: app)
        XCTAssertTrue(lastFix.waitForExistence(timeout: 20))
        let savedCount = element("voyage.activeFixCount", in: app)
        let countBeforeRestart = try XCTUnwrap((savedCount.value as? String).flatMap(Int.init))
        XCTAssertGreaterThan(countBeforeRestart, 0)

        // Stop the leg's location updates and sessions (the leg stays active) and the
        // simulated fixes before terminating: otherwise Core Location relaunches the app in
        // the background, without this test's environment. The leg must come back from the
        // explicit launch.
        let stopUpdates = app.buttons["voyage.test.stopUpdates"]
        scrollTo(stopUpdates, in: app)
        stopUpdates.tap()
        XCTAssertTrue(app.buttons["Resume Leg"].waitForExistence(timeout: 10))
        XCUIDevice.shared.location = nil
        terminateAndSettle(app)
        launchFresh(app)
        openVoyages(in: app)
        let activeLeg = element("voyage.activeLeg", in: app)
        XCTAssertTrue(activeLeg.waitForExistence(timeout: 10))
        XCTAssertEqual(activeLeg.value as? String, "Recording")
        activeLeg.tap()
        let resume = app.buttons["Resume Leg"]
        XCTAssertTrue(lastFix.exists)
        let recoveredCount = try XCTUnwrap((savedCount.value as? String).flatMap(Int.init))
        XCTAssertGreaterThanOrEqual(recoveredCount, countBeforeRestart)
        simulatePosition(longitude: -29.999)
        XCTAssertTrue(app.staticTexts["Latest Capture Gap"].waitForExistence(timeout: 20))
        let countAdvanced = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value != %@", String(countBeforeRestart)), object: savedCount)
        XCTAssertEqual(XCTWaiter().wait(for: [countAdvanced], timeout: 15), .completed)
        let resumedCount = try XCTUnwrap((savedCount.value as? String).flatMap(Int.init))
        XCTAssertGreaterThan(resumedCount, countBeforeRestart)
        XCTAssertFalse(resume.exists)

        app.buttons["End Leg"].tap()
        // Saved legs are below the log.
        let savedLeg = app.buttons["voyage.savedLeg"]
        scrollTo(savedLeg, in: app)
        savedLeg.tap()
        XCTAssertTrue(app.staticTexts["Capture Gaps"].waitForExistence(timeout: 10))
    }

    /// #216: a voyage watched at its mooring starts a leg when the boat leaves and ends it
    /// when it stops, then watches for the next departure. A scripted passage
    /// (`-demoVoyageAuto`) stands in for Core Location.
    @MainActor func testALegStartsAndEndsByItselfWhileWatching() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["MADEGOOD_TEST_VOYAGES"] = UUID().uuidString
        app.launchArguments += ["-demoVoyageAuto"]
        launchFresh(app)
        openVoyages(in: app)
        createVoyage(named: "Synthetic passage \(UUID().uuidString.prefix(8))", in: app)

        let watch = app.buttons["voyage.watchForDeparture"]
        XCTAssertTrue(watch.waitForExistence(timeout: 10))
        watch.tap()
        let status = element("voyage.autoStatus", in: app)
        XCTAssertTrue(status.waitForExistence(timeout: 10))
        XCTAssertEqual(status.value as? String, "Moored")
        XCTAssertTrue(app.buttons["voyage.stopWatching"].exists)

        // Leaves the mooring: a leg starts by itself.
        XCTAssertTrue(app.buttons["End Leg"].waitForExistence(timeout: 30))
        wait(for: status, value: "Under way", timeout: 20)
        let savedCount = element("voyage.activeFixCount", in: app)
        XCTAssertGreaterThan(try XCTUnwrap((savedCount.value as? String).flatMap(Int.init)), 0)

        // Stops for 10 minutes on the script's clock: the leg ends, and the next departure
        // is watched for.
        let ended = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"), object: app.buttons["End Leg"])
        XCTAssertEqual(XCTWaiter().wait(for: [ended], timeout: 60), .completed)
        let stop = app.buttons["voyage.stopWatching"]
        XCTAssertTrue(stop.waitForExistence(timeout: 10))
        wait(for: status, value: "Moored", timeout: 10)
        attachDiagnostics("watching after arrival", app: app)

        stop.tap()
        XCTAssertTrue(watch.waitForExistence(timeout: 10))
        XCTAssertFalse(status.exists)

        // #122: the voyage's stats count the saved leg.
        let statsLink = app.buttons["voyage.stats"]
        scrollTo(statsLink, in: app)
        statsLink.tap()
        let distance = element("voyage.stats.distance", in: app)
        XCTAssertTrue(distance.waitForExistence(timeout: 10))
        XCTAssertFalse(distance.label.contains(" 0.0 "), distance.label)
        XCTAssertTrue(element("voyage.stats.max", in: app).exists)
        XCTAssertTrue(element("voyage.stats.dayRun", in: app).exists)
        attachDiagnostics("voyage stats", app: app)
        app.navigationBars.buttons.element(boundBy: 0).tap()

        // #122: the track exports as GPX through the share sheet, under the note on what a
        // file holds. By label: items in a menu section don't keep their identifiers.
        let export = app.buttons["voyage.export"]
        XCTAssertTrue(export.waitForExistence(timeout: 10))
        export.tap()
        let gpx = app.buttons["Track as GPX"]
        XCTAssertTrue(gpx.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Log as PDF"].exists)
        XCTAssertTrue(app.buttons["Log as CSV"].exists)
        let note = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "Exports contain precise locations and times"))
            .firstMatch
        XCTAssertTrue(note.exists)
        attachDiagnostics("voyage export menu", app: app)
        gpx.tap()
        XCTAssertTrue(app.otherElements["ActivityListView"].waitForExistence(timeout: 20))
        attachDiagnostics("voyage GPX share sheet", app: app)
        // The sheet's content comes after the sheet, seconds later the first time on a slow machine.
        let close = app.buttons["Close"]
        if close.waitForExistence(timeout: 15) { close.tap() } else { app.swipeDown(velocity: .fast) }
        XCTAssertTrue(app.otherElements["ActivityListView"].waitForNonExistence(timeout: 10))

        // Saved legs are below the log.
        let savedLeg = app.buttons["voyage.savedLeg"]
        scrollTo(savedLeg, in: app)
        savedLeg.tap()
        XCTAssertTrue(app.staticTexts["Positions saved"].waitForExistence(timeout: 10))
    }

    @MainActor private func createVoyage(named name: String, in app: XCUIApplication) {
        app.buttons["New Voyage"].tap()
        let form = app.alerts["New Voyage"]
        let field = form.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText(name)
        form.buttons["Create"].tap()
    }

    @MainActor private func wait(for element: XCUIElement, value: String, timeout: TimeInterval) {
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", value), object: element)
        XCTAssertEqual(XCTWaiter().wait(for: [expectation], timeout: timeout), .completed, "\(value)")
    }

    @MainActor private func openVoyages(in app: XCUIApplication) {
        let tab = app.tabBars.buttons["Voyages"]
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        tab.tap()
    }

    @MainActor private func simulatePosition(longitude: Double) {
        XCUIDevice.shared.location = XCUILocation(
            location: CLLocation(
                coordinate: CLLocationCoordinate2D(latitude: 0, longitude: longitude),
                altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5, course: 90, speed: 3,
                timestamp: .now))
    }
}
