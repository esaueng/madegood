import XCTest

/// The route planner with a synthetic demo route (`-demoRoute`) in the test's own voyage
/// library: no location, no network.
final class PhoneRoutePlannerUITests: XCTestCase {
    @MainActor func testPlansEditsAndExportsARoute() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-demoSession", "-resetSettings", "-resetManOverboard", "-demoRoute"]
        app.launchEnvironment["MADEGOOD_TEST_VOYAGES"] = UUID().uuidString
        launchFresh(app)

        let tab = app.tabBars.buttons["Voyages"]
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        tab.tap()
        let routes = element("voyages.routes", in: app)
        XCTAssertTrue(routes.waitForExistence(timeout: 10))
        routes.tap()
        let demo = app.buttons.matching(identifier: "routes.route").firstMatch
        XCTAssertTrue(demo.waitForExistence(timeout: 10))
        XCTAssertTrue(demo.label.contains("Demo route"), demo.label)
        XCTAssertTrue(demo.label.contains("3 waypoints"), demo.label)
        demo.tap()

        // The planner: three waypoints, two legs with a course in degrees true, the totals.
        let waypoints = app.buttons.matching(identifier: "planner.waypoint")
        XCTAssertTrue(waypoints.firstMatch.waitForExistence(timeout: 10))
        XCTAssertEqual(waypoints.count, 3)
        XCTAssertTrue(waypoints.element(boundBy: 0).label.contains("WP1"), waypoints.element(boundBy: 0).label)
        XCTAssertTrue(waypoints.element(boundBy: 1).label.contains("°T"), waypoints.element(boundBy: 1).label)
        XCTAssertTrue(element("planner.notForNavigation", in: app).exists)
        XCTAssertTrue(element("planner.totalDistance", in: app).exists)
        XCTAssertTrue(element("planner.plannedTime", in: app).exists)
        attachDiagnostics("route planner", app: app)
        XCTAssertEqual(app.descendants(matching: .any).matching(identifier: "planner.marker").count, 3)

        // Reverse.
        menu(app, "Reverse")
        XCTAssertTrue(waypoints.element(boundBy: 0).label.contains("WP3"), waypoints.element(boundBy: 0).label)

        // Insert a waypoint halfway along the first leg, then delete the last waypoint.
        reveal(waypoints.element(boundBy: 1), in: app)
        waypoints.element(boundBy: 1).swipeRight()
        app.buttons["Insert Before"].tap()
        XCTAssertTrue(waitForCount(waypoints, 4))
        XCTAssertTrue(waypoints.element(boundBy: 1).label.contains("WP4"), waypoints.element(boundBy: 1).label)
        reveal(waypoints.element(boundBy: 3), in: app)
        waypoints.element(boundBy: 3).swipeLeft()
        app.buttons["Delete"].tap()
        XCTAssertTrue(waitForCount(waypoints, 3))

        // Tapping the map adds a waypoint at the end.
        let map = element("planner.map", in: app)
        map.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.3)).tap()
        XCTAssertTrue(waitForCount(waypoints, 4))
        XCTAssertTrue(waypoints.element(boundBy: 3).label.contains("WP5"), waypoints.element(boundBy: 3).label)

        // Rename.
        menu(app, "Rename")
        let alert = app.alerts["Rename Route"]
        let field = alert.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        // The field starts with the current name, cursor at the end: clear it with deletes.
        let current = (field.value as? String) ?? ""
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count + 2) + "Harbor run")
        // The first tap can land while the keyboard's suggestions settle; tap again if the
        // alert is still up.
        for _ in 0..<3 where alert.exists {
            alert.buttons["Rename"].tap()
            _ = alert.waitForNonExistence(timeout: 2)
        }
        XCTAssertTrue(app.navigationBars["Harbor run"].waitForExistence(timeout: 5))

        // Export opens the share sheet with a GPX file.
        menu(app, "Export GPX")
        let sheet = app.otherElements["ActivityListView"]
        XCTAssertTrue(sheet.waitForExistence(timeout: 10))
        attachDiagnostics("route export", app: app)
        // The sheet's content comes after the sheet, seconds later the first time on a slow machine.
        let close = app.buttons["Close"]
        if close.waitForExistence(timeout: 15) { close.tap() } else { app.swipeDown(velocity: .fast) }

        // A new route opens empty in the planner.
        app.navigationBars.buttons.firstMatch.tap()
        let newRoute = app.buttons["New Route"]
        XCTAssertTrue(newRoute.waitForExistence(timeout: 10))
        newRoute.tap()
        XCTAssertTrue(app.staticTexts["Tap the map to add waypoints."].waitForExistence(timeout: 10))
        XCTAssertEqual(waypoints.count, 0)
    }

    @MainActor private func menu(_ app: XCUIApplication, _ item: String) {
        let menu = element("planner.menu", in: app)
        XCTAssertTrue(menu.waitForExistence(timeout: 10))
        menu.tap()
        let button = app.buttons[item]
        XCTAssertTrue(button.waitForExistence(timeout: 5), "No \(item) in the route menu")
        button.tap()
    }

    /// Scrolls the planner's list (below the map, so the map is never panned) until `row` is
    /// clear of the tab bar.
    @MainActor private func reveal(_ row: XCUIElement, in app: XCUIApplication) {
        let list = app.collectionViews.firstMatch
        let tabBar = app.tabBars.firstMatch
        for _ in 0..<8 {
            if row.exists, row.isHittable, row.frame.maxY < tabBar.frame.minY { return }
            list.swipeUp(velocity: .slow)
        }
        XCTAssertTrue(row.isHittable, "Row not reachable")
    }

    @MainActor private func waitForCount(_ query: XCUIElementQuery, _ count: Int) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "count == %d", count), object: query)
        return XCTWaiter().wait(for: [expectation], timeout: 10) == .completed
    }
}
