import XCTest

/// Following a route (#378) with a synthetic route and a replayed track (`-demoFollow`):
/// no location, no network. The demo leaves the leg, loses GPS and finishes in about a
/// minute.
final class PhoneRouteFollowUITests: XCTestCase {
    @MainActor func testFollowsAReplayedTrackWithAlarms() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-demoSession", "-resetSettings", "-resetManOverboard", "-demoFollow"]
        app.launchEnvironment["MADEGOOD_TEST_VOYAGES"] = UUID().uuidString
        launchFresh(app)

        let tab = app.tabBars.buttons["Voyages"]
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        tab.tap()
        let following = element("voyages.following", in: app)
        XCTAssertTrue(following.waitForExistence(timeout: 15))
        XCTAssertTrue(following.label.contains("Demo follow"), following.label)
        following.tap()

        // The dashboard: the next waypoint, a bearing in degrees true, the label.
        XCTAssertTrue(element("follow.notForNavigation", in: app).waitForExistence(timeout: 10))
        XCTAssertTrue(element("follow.waypoint", in: app).label.hasPrefix("To "))
        let bearing = element("follow.bearing", in: app)
        waitForLabel(bearing, containing: "°T", timeout: 15)
        XCTAssertTrue(element("follow.distance", in: app).exists)
        XCTAssertTrue(element("follow.crossTrack", in: app).exists)
        XCTAssertTrue(element("follow.etaWaypoint", in: app).exists)

        // Off the leg to the north of an eastbound leg: steer starboard.
        let alarm = element("follow.alarm", in: app)
        waitForLabel(alarm, containing: "Off course", timeout: 40)
        XCTAssertTrue(alarm.label.contains("Steer starboard"), alarm.label)
        attachDiagnostics("route following off course", app: app)

        // Magnetic bearings, course up and the night palette.
        element("follow.settings", in: app).tap()
        let reference = element("follow.reference", in: app)
        XCTAssertTrue(reference.waitForExistence(timeout: 5))
        reference.tap()
        let magnetic = app.buttons["Magnetic"]
        XCTAssertTrue(magnetic.waitForExistence(timeout: 5))
        magnetic.tap()
        // XCTest can put the tap at the menu's edge, just below the item (#415). Then the menu
        // stays open, and the tap on Done only closes it. So choose again while it is open.
        if !magnetic.waitForNonExistence(timeout: 5) { magnetic.tap() }
        XCTAssertTrue(magnetic.waitForNonExistence(timeout: 5), "the Bearings menu did not close")
        XCTAssertTrue(
            waitUntil(
                reference, NSPredicate(format: "label CONTAINS 'Magnetic' OR value CONTAINS 'Magnetic'"), timeout: 5),
            "Bearings reads \(reference.label), \(String(describing: reference.value))")
        app.buttons["Done"].tap()
        waitForLabel(bearing, containing: "°M", timeout: 10)
        element("follow.orientation", in: app).tap()
        XCTAssertEqual(element("follow.orientationLabel", in: app).label, "Course up")
        element("follow.night", in: app).tap()

        // Lost GPS: the alarm, and the readings marked old.
        waitForLabel(alarm, containing: "GPS lost", timeout: 60)
        XCTAssertTrue(element("follow.stale", in: app).waitForExistence(timeout: 5))
        attachDiagnostics("route following GPS lost at night", app: app)

        // The end of the route.
        let finished = element("follow.finished", in: app)
        XCTAssertTrue(finished.waitForExistence(timeout: 60))
        XCTAssertTrue(element("follow.lastAlarm", in: app).label.contains("End of route"))
        element("follow.night", in: app).tap()
        attachDiagnostics("route following finished", app: app)

        // Stop following: the Voyages list no longer offers it.
        element("follow.stop", in: app).tap()
        let stop = app.alerts.buttons["Stop Following"]
        XCTAssertTrue(stop.waitForExistence(timeout: 5))
        stop.tap()
        XCTAssertTrue(element("voyages.routes", in: app).waitForExistence(timeout: 10))
        XCTAssertFalse(element("voyages.following", in: app).exists)
    }

    @MainActor private func waitForLabel(
        _ element: XCUIElement, containing text: String, timeout: TimeInterval,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let predicate = NSPredicate(format: "exists == true AND label CONTAINS %@", text)
        let found = XCTNSPredicateExpectation(predicate: predicate, object: element)
        let result = XCTWaiter().wait(for: [found], timeout: timeout)
        XCTAssertEqual(
            result, .completed, "No \"\(text)\" in \(element.exists ? element.label : "missing element")", file: file,
            line: line)
    }
}
