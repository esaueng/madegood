import XCTest

/// The app stops mid-session and is launched again (#423). The demo feed has no HealthKit
/// workout, so `-demoRecover` stands in for one still running, and `-demoRecoverWaits` for a
/// HealthKit that never answers; without them there is none to go on with.
final class PhoneSessionRecoveryUITests: XCTestCase {
    /// The demo library each test records into. It has one sailing session of its own.
    private let library = ["-demoHistory", "-demoHistoryNamespace", UUID().uuidString, "-demoOmitMapKit"]

    override func setUp() {
        continueAfterFailure = false
    }

    private func relaunch(_ arguments: [String] = []) -> XCUIApplication {
        launchDemoApp(extraArguments: library + arguments, resetSettings: false)
    }

    private func startAndKill() {
        let app = launchDemoApp(extraArguments: library)
        let sailing = app.buttons["sport.sailing"]
        XCTAssertTrue(sailing.waitForExistence(timeout: 15))
        scrollTo(sailing, in: app)
        sailing.tap()
        XCTAssertTrue(element("metric.speed", in: app).waitForExistence(timeout: 15))
        app.buttons["control.lap"].tap()
        waitForLabel(app.staticTexts["metric.lap"], "Lap 2")
        // Past the next flush: the lap is in the file.
        sleep(7)
        terminateAndSettle(app)
    }

    private func expectSailingSessions(
        _ count: Int, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line
    ) {
        app.tabBars.buttons["History"].tap()
        let rows = app.buttons.matching(identifier: "session.row").containing(.staticText, identifier: "Sailing")
        let listed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "count == %d", count), object: rows)
        _ = XCTWaiter().wait(for: [listed], timeout: 15)
        XCTAssertEqual(rows.count, count, file: file, line: line)
    }

    func testRelaunchGoesOnWithTheSession() {
        startAndKill()
        let app = relaunch(["-demoRecover"])
        XCTAssertTrue(
            element("metric.speed", in: app).waitForExistence(timeout: 20), "the session did not go on")
        waitForLabel(app.staticTexts["metric.lap"], "Lap 2")
        // Positions arrive, so nothing says it waits for them.
        waitForLabel(element("recordingBadge", in: app), "Recording")
        attachScreenshot("recovered session")
        endSession(app)
        leaveSavedSession(app)
        // One recording, not one for each launch.
        expectSailingSessions(2, in: app)
    }

    func testRelaunchWithNoWorkoutListsTheRecording() {
        startAndKill()
        let app = relaunch()
        XCTAssertTrue(app.buttons["sport.sailing"].waitForExistence(timeout: 20))
        XCTAssertFalse(app.staticTexts["recovery.status"].exists)
        expectSailingSessions(2, in: app)
    }

    /// The recording is not in History while the app may still go on with it.
    func testAWaitForHealthKitCanBeStopped() {
        startAndKill()
        let app = relaunch(["-demoRecoverWaits"])
        XCTAssertTrue(app.staticTexts["recovery.status"].waitForExistence(timeout: 20))
        XCTAssertFalse(app.buttons["sport.sailing"].exists)
        let stop = app.buttons["recovery.stop"]
        XCTAssertTrue(stop.waitForExistence(timeout: 10))
        attachScreenshot("waiting for HealthKit")
        expectSailingSessions(1, in: app)
        app.tabBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(stop.waitForExistence(timeout: 5))
        stop.tap()
        XCTAssertTrue(app.buttons["sport.sailing"].waitForExistence(timeout: 10))
        expectSailingSessions(2, in: app)
    }
}
