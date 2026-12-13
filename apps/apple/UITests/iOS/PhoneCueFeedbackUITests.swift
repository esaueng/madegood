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
    func testRunCalloutBanner() {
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
            if size != nil {
                app.buttons["control.lap"].tap()
                XCTAssertTrue(element("metric.lap", in: app).waitForExistence(timeout: 5))
                XCTAssertEqual(speed.frame.minY, originalY, accuracy: 2)
                attachScreenshot("before run callout largest text")
            }
            let banner = element("cue.runBanner", in: app)
            XCTAssertTrue(banner.waitForExistence(timeout: 60), "no run callout banner")
            XCTAssertTrue(banner.label.hasPrefix("Run 1, top 15.6 knots."), "banner: \(banner.label)")
            sleep(1)  // let it finish sliding in
            XCTAssertTrue(app.windows.firstMatch.frame.contains(banner.frame))
            XCTAssertFalse(banner.frame.intersects(element("recordingBadge", in: app).frame))
            XCTAssertFalse(banner.frame.intersects(element("metric.speed", in: app).frame))
            XCTAssertLessThanOrEqual(banner.frame.height, element("recordingBadge", in: app).frame.height, "Short run reading should fit one line")
            XCTAssertEqual(speed.frame.minY, originalY, accuracy: 2, "the callout must not move speed")
            attachScreenshot("run callout banner \(size == nil ? "default" : "largest") text")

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

    /// Targets below the demo's 64 SPM and 2.5 m/s: the cue shows as a banner too.
    @MainActor
    func testTargetBanner() {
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

            let banner = element("cue.targetBanner", in: app)
            XCTAssertTrue(banner.waitForExistence(timeout: 60), "no target banner")
            XCTAssertTrue(banner.label.contains("Above target"), "banner: \(banner.label)")
            sleep(1)
            attachScreenshot("target banner \(size == nil ? "default" : "largest") text")
            endSession(app)
            leaveSavedSession(app)
        }
    }
}
