import XCTest

/// What the iPhone shows with a cue's haptic during its own recording (docs/metrics.md,
/// "Spoken cues", "On screen"): the cue status beside "Recording", a banner at each run
/// callout and the last run in the speed bests, and a banner at each target cue. At the
/// default and the largest text size.
final class PhoneCueFeedbackUITests: XCTestCase {
    private let sizes: [String?] = [nil, "UICTContentSizeCategoryAccessibilityXXXL"]

    override func setUp() {
        continueAfterFailure = false
    }

    /// `-demoRuns` stops the demo board every half minute, so each run ends and is called out.
    @MainActor
    func testRunCalloutBanner() throws {
        for size in sizes {
            let app = launchDemoHistory(
                extraArguments: [
                    "-demoOmitMapKit", "-app.appearance", "light",
                    "-demoRuns", "-demoSilentCues", "-settings.runCallouts.windsurfing", "1",
                ] + (size.map { ["-UIPreferredContentSizeCategoryName", $0] } ?? []))
            // A system relaunch can reach Record without the demo arguments. Confirm
            // the synthetic library is present before tapping a recording control.
            let start = app.buttons["sport.windsurfing"]
            let seeded = NSPredicate(format: "value BEGINSWITH 'Last session 6.11 nm'")
            if XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: seeded, object: start)], timeout: 8) != .completed {
                launchFresh(app)
                XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: seeded, object: start)], timeout: 10), .completed)
            }
            XCTAssertTrue(start.waitForExistence(timeout: 15))
            scrollTo(start, in: app)
            waitForRest(start, in: app)
            start.tap()

            let status = element("live.cueStatus", in: app)
            guard status.waitForExistence(timeout: 15) else {
                attachScreenshot("missing live cue status")
                XCTFail("Expected live cue status after starting Windsurfing")
                return
            }
            XCTAssertEqual(status.label, "Spoken cues on")

            let speed = element("metric.speed", in: app)
            let originalY = speed.frame.minY
            let lap = app.buttons["control.lap"]
            let currentLap = app.staticTexts["metric.lap"]
            lap.tap()
            waitForLabel(currentLap, "Lap 2")
            XCTAssertEqual(speed.frame.minY, originalY, accuracy: 2)
            let window = app.windows.firstMatch.frame
            let badge = element("recordingBadge", in: app).frame
            attachScreenshot("before run callout \(size == nil ? "default" : "largest") text")

            let banner = element("cue.runBanner", in: app)
            XCTAssertTrue(banner.waitForExistence(timeout: 60), "no run callout banner")
            // Read one accessibility tree. Separate XCTest queries can span the entire
            // five-second cue on CI, mixing the banner with the restored last-run row.
            Thread.sleep(forTimeInterval: 0.5)  // Allow the entrance transition to finish.
            let screen = try app.snapshot()
            let cue = try XCTUnwrap(find("cue.runBanner", in: screen))
            let lapReading = try XCTUnwrap(find("metric.lap", in: screen))
            let liveSpeed = try XCTUnwrap(find("metric.speed", in: screen))
            XCTAssertTrue(cue.label.hasPrefix("Run 1, top 15.6 knots."), "banner: \(cue.label)")
            let frame = cue.frame
            XCTAssertFalse(frame.isEmpty)
            XCTAssertTrue(window.contains(frame))
            XCTAssertFalse(frame.intersects(badge))
            XCTAssertFalse(frame.intersects(liveSpeed.frame))
            XCTAssertLessThanOrEqual(frame.height, badge.height, "Short run reading should fit one line")
            XCTAssertEqual(liveSpeed.frame.minY, originalY, accuracy: 2, "the callout must not move speed")
            XCTAssertEqual(lapReading.label, "Lap 2")
            XCTAssertFalse(lapReading.frame.isEmpty)
            XCTAssertTrue(window.contains(lapReading.frame))
            XCTAssertFalse(frame.intersects(lapReading.frame))
            XCTAssertNil(find("live.lastRun", in: screen), "Run already appears beside Recording")
            attachScreenshot("run callout banner \(size == nil ? "default" : "largest") text")
            lap.tap()
            waitForLabel(currentLap, "Lap 3")
            XCTAssertEqual(lap.label, "Lap")
            XCTAssertEqual(speed.frame.minY, originalY, accuracy: 2)

            let lastRun = element("live.lastRun", in: app)
            XCTAssertTrue(lastRun.waitForExistence(timeout: 10))
            XCTAssertEqual(lastRun.label, "Last run, run 1, 15.6 kn")
            // At the largest sizes the speed bests card runs several screens down, under the
            // pinned controls; bring it up for the screenshot without needing it tappable.
            for _ in 0..<8 where lastRun.frame.maxY > app.windows.firstMatch.frame.maxY * 0.7 {
                app.swipeUp(velocity: .slow)
            }
            attachScreenshot("last run \(size == nil ? "default" : "largest") text")
            endSession(app)
            leaveSavedSession(app)
        }
    }

    @MainActor
    private func find(_ identifier: String, in node: XCUIElementSnapshot) -> XCUIElementSnapshot? {
        if node.identifier == identifier { return node }
        for child in node.children {
            if let match = find(identifier, in: child) { return match }
        }
        return nil
    }

    /// Targets below the demo's 64 SPM and 2.5 m/s: the cue shows as a banner too.
    @MainActor
    func testTargetBanner() throws {
        for size in sizes {
            let app = launchDemoApp(
                extraArguments: [
                    "-demoOmitMapKit", "-app.appearance", "dark",
                    "-settings.targetStrokeRate.kayak", "50,58", "-settings.targetSpeed.kayak", "1.5,2",
                ] + (size.map { ["-UIPreferredContentSizeCategoryName", $0] } ?? []))
            let start = app.buttons["sport.kayak"]
            XCTAssertTrue(start.waitForExistence(timeout: 15))
            scrollTo(start, in: app)
            waitForRest(start, in: app)
            start.tap()

            let status = element("live.cueStatus", in: app)
            XCTAssertTrue(status.waitForExistence(timeout: 15))
            XCTAssertEqual(status.label, "Targets on")

            // Read the first target and its label together. A second live query can
            // outlast the five-second cue on a busy simulator.
            let deadline = ProcessInfo.processInfo.systemUptime + 60
            var target: XCUIElementSnapshot?
            var lastError: Error?
            repeat {
                do {
                    target = find("cue.targetBanner", in: try app.snapshot())
                    if target != nil { break }
                } catch {
                    lastError = error
                }
                Thread.sleep(forTimeInterval: 0.5)
            } while ProcessInfo.processInfo.systemUptime < deadline
            let banner = try XCTUnwrap(
                target, "No target banner. Last snapshot error: \(lastError?.localizedDescription ?? "none")")
            XCTAssertTrue(banner.label.contains("Above target"), "banner: \(banner.label)")
            sleep(1)
            attachScreenshot("target banner \(size == nil ? "default" : "largest") text")
            endSession(app)
            leaveSavedSession(app)
        }
    }
}
