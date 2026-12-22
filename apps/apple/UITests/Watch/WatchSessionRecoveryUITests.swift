import XCTest

/// The app stops mid-session and is launched again (#315). The demo feed has no HealthKit
/// workout, so `-demoRecover` stands in for one still running; without it there is none to go
/// on with. Skipped on CI, as `WatchSessionUITests.testManOverboardSurvivesRelaunch`.
final class WatchSessionRecoveryUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
        if ProcessInfo.processInfo.environment["CI"] != nil {
            throw XCTSkip("Relaunching the watch app is unreliable on CI simulators.")
        }
    }

    private func startAndKill() {
        let app = launchDemoApp()
        let kayak = app.buttons["sport.kayak"]
        XCTAssertTrue(kayak.waitForExistence(timeout: 15))
        scrollTo(kayak, in: app)
        kayak.tap()
        waitForLabel(app.staticTexts["metric.speed"], "9.0 km/h")
        goToPage(1, app)
        app.buttons["control.lap"].tap()
        // Past the next flush: the lap is in the file.
        sleep(7)
        app.terminate()
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 20))
        sleep(3)
    }

    func testRelaunchGoesOnWithTheSession() {
        let started = Date()
        startAndKill()
        let app = launchDemoApp(extraArguments: ["-demoRecover"], resetSettings: false)
        let speed = app.staticTexts["metric.speed"]
        XCTAssertTrue(speed.waitForExistence(timeout: 20), "the session did not go on")
        waitForLabel(speed, "9.0 km/h")
        waitForLabel(app.staticTexts["metric.lap"], "Lap 2")
        attachScreenshot("recovered session")
        goToPage(1, app)
        app.buttons["control.end"].tap()
        let confirm = app.buttons["control.endConfirm"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 10))
        let ended = Date()
        confirm.tap()
        XCTAssertTrue(app.buttons["summary.done"].waitForExistence(timeout: 20))
        XCTAssertEqual(app.staticTexts["field.Laps"].label, "2")
        // One session, timed from its first start.
        let time = app.staticTexts["field.Time"].label.split(separator: ":").compactMap { Double($0) }
        let seconds = (time.first ?? 0) * 60 + (time.last ?? 0)
        XCTAssertGreaterThan(seconds, 15)
        XCTAssertLessThanOrEqual(seconds, ended.timeIntervalSince(started) + 5)
    }

    func testRelaunchWithNoWorkoutOpensTheStartScreen() {
        startAndKill()
        let app = launchDemoApp(resetSettings: false)
        XCTAssertTrue(app.buttons["sport.kayak"].waitForExistence(timeout: 20))
    }
}
