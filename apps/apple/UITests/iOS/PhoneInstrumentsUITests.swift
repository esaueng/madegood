import XCTest

/// Voyages > Instruments (#128) with synthetic instruments (`-demoInstruments`): no network.
/// Enter a gateway's address, connect, and see the readings arrive; and the readings on the
/// route dashboard.
final class PhoneInstrumentsUITests: XCTestCase {
    @MainActor func testTheRouteDashboardShowsTheInstruments() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = [
            "-demoSession", "-resetSettings", "-resetManOverboard", "-demoFollow", "-demoInstruments", "-demoInstrumentsOn",
        ]
        app.launchEnvironment["MADEGOOD_TEST_VOYAGES"] = UUID().uuidString
        launchFresh(app)

        let tab = app.tabBars.buttons["Voyages"]
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        tab.tap()
        XCTAssertTrue(element("voyages.instruments", in: app).waitForExistence(timeout: 10))
        XCTAssertTrue(element("voyages.instruments", in: app).label.contains("On"))
        let following = element("voyages.following", in: app)
        XCTAssertTrue(following.waitForExistence(timeout: 15))
        following.tap()

        let wind = element("instruments.glance.apparentWind", in: app)
        XCTAssertTrue(wind.waitForExistence(timeout: 15))
        XCTAssertTrue(wind.label.contains("stbd"), wind.label)
        let depth = element("instruments.glance.depth", in: app)
        XCTAssertTrue(depth.exists)
        XCTAssertTrue(depth.label.contains(" m"), depth.label)
        XCTAssertTrue(element("instruments.glance.speedThroughWater", in: app).exists)
        attachDiagnostics("route dashboard with instruments", app: app)
    }

    @MainActor func testConnectsAndShowsReadings() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-demoSession", "-resetSettings", "-resetManOverboard", "-demoInstruments"]
        app.launchEnvironment["MADEGOOD_TEST_VOYAGES"] = UUID().uuidString
        launchFresh(app)

        let tab = app.tabBars.buttons["Voyages"]
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        tab.tap()
        let instruments = element("voyages.instruments", in: app)
        XCTAssertTrue(instruments.waitForExistence(timeout: 10))
        XCTAssertTrue(instruments.label.contains("Off"), instruments.label)
        instruments.tap()

        let host = element("instruments.host", in: app)
        XCTAssertTrue(host.waitForExistence(timeout: 10))
        host.tap()
        host.typeText("192.168.4.1\n")
        XCTAssertEqual(element("instruments.port", in: app).value as? String, "10110")

        let connect = app.switches["instruments.connect"].firstMatch
        XCTAssertTrue(connect.waitForExistence(timeout: 5))
        connect.switches.firstMatch.tap()

        let status = element("instruments.status", in: app)
        XCTAssertTrue(status.waitForExistence(timeout: 10))
        let receiving = NSPredicate(format: "label CONTAINS %@", "Receiving")
        expectation(for: receiving, evaluatedWith: status)
        waitForExpectations(timeout: 15)

        let readings = app.descendants(matching: .any).matching(identifier: "instruments.reading")
        let wind = readings.matching(NSPredicate(format: "label CONTAINS %@", "Apparent wind angle")).firstMatch
        XCTAssertTrue(wind.waitForExistence(timeout: 10))
        XCTAssertTrue(wind.label.contains("stbd"), wind.label)
        attachDiagnostics("instruments receiving", app: app)
        let depth = readings.matching(NSPredicate(format: "label CONTAINS %@", "Depth below transducer")).firstMatch
        app.swipeUp()
        XCTAssertTrue(depth.waitForExistence(timeout: 10))
        XCTAssertTrue(depth.label.contains(" m"), depth.label)
        attachDiagnostics("instruments readings", app: app)
        app.swipeDown()

        // Off: the readings go.
        connect.switches.firstMatch.tap()
        XCTAssertTrue(wind.waitForNonExistence(timeout: 10))
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(instruments.waitForExistence(timeout: 10))
        XCTAssertTrue(instruments.label.contains("Off"), instruments.label)

        // A port typed just before leaving is kept.
        instruments.tap()
        let port = element("instruments.port", in: app)
        XCTAssertTrue(port.waitForExistence(timeout: 10))
        // At the end of the right-aligned number.
        port.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.5)).tap()
        port.typeText(XCUIKeyboardKey.delete.rawValue + XCUIKeyboardKey.delete.rawValue + XCUIKeyboardKey.delete.rawValue)
        port.typeText("2")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(instruments.waitForExistence(timeout: 10))
        instruments.tap()
        XCTAssertTrue(port.waitForExistence(timeout: 10))
        XCTAssertEqual(port.value as? String, "102")
    }
}
