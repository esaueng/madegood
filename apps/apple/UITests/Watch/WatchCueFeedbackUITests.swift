import XCTest

/// What the watch shows with a cue's haptic (docs/metrics.md, "Spoken cues", "On screen"):
/// the cue status in the page header, a banner at each run callout and the last run on the
/// speed bests page, and a target banner on a page without the badge. At the default and
/// the largest text size.
final class WatchCueFeedbackUITests: XCTestCase {
    private let sizes: [String?] = [nil, "UICTContentSizeCategoryAccessibilityXXXL"]

    override func setUp() {
        continueAfterFailure = false
    }

    /// `-demoRuns` stops the demo board every half minute, so each run ends and is called out.
    func testRunCalloutBanner() {
        for size in sizes {
            let app = launchDemoApp(
                extraArguments: ["-demoRuns", "-settings.runCallouts.windsurfing", "1"]
                    + (size.map { ["-UIPreferredContentSizeCategoryName", $0] } ?? []))
            let windsurfing = app.buttons["sport.windsurfing"]
            XCTAssertTrue(windsurfing.waitForExistence(timeout: 15))
            scrollTo(windsurfing, in: app)
            windsurfing.tap()
            XCTAssertTrue(app.staticTexts["metric.speed"].waitForExistence(timeout: 15))

            let status = element("live.cueStatus", in: app)
            XCTAssertTrue(status.waitForExistence(timeout: 10))
            XCTAssertEqual(status.label, "Spoken cues on")

            let banner = element("cue.runBanner", in: app)
            XCTAssertTrue(banner.waitForExistence(timeout: 60), "no run callout banner")
            XCTAssertTrue(banner.label.hasPrefix("Run 1, 15.6 knots."), "banner: \(banner.label)")
            sleep(1)  // let it finish sliding in
            attachScreenshot("run callout banner \(size == nil ? "default" : "largest") text")

            // Pages: controls, metrics, speed bests, map, back to launch.
            goToPage(3, app)
            let lastRun = element("live.lastRun", in: app)
            XCTAssertTrue(lastRun.waitForExistence(timeout: 10))
            XCTAssertEqual(lastRun.label, "Last run, run 1, 15.6 kn")
            attachScreenshot("last run \(size == nil ? "default" : "largest") text")
            endWatchSession(app)
        }
    }

    /// Targets below the demo's 64 SPM and 2.5 m/s, watched from the controls page, which
    /// has no badge: the cue shows as a banner there.
    func testTargetBannerOnAPageWithoutTheBadge() {
        for size in sizes {
            let app = launchDemoApp(
                extraArguments: [
                    "-settings.targetStrokeRate.kayak", "50,58", "-settings.targetSpeed.kayak", "1.5,2",
                ] + (size.map { ["-UIPreferredContentSizeCategoryName", $0] } ?? []))
            let kayak = app.buttons["sport.kayak"]
            XCTAssertTrue(kayak.waitForExistence(timeout: 15))
            scrollTo(kayak, in: app)
            kayak.tap()
            XCTAssertTrue(app.staticTexts["metric.speed"].waitForExistence(timeout: 15))
            let status = element("live.cueStatus", in: app)
            XCTAssertTrue(status.waitForExistence(timeout: 10))
            XCTAssertEqual(status.label, "Targets on")

            goToPage(1, app)
            let banner = element("cue.targetBanner", in: app)
            XCTAssertTrue(banner.waitForExistence(timeout: 60), "no target banner")
            XCTAssertTrue(banner.label.contains("Above target"), "banner: \(banner.label)")
            sleep(1)
            attachScreenshot("target banner \(size == nil ? "default" : "largest") text")
            endWatchSession(app)
        }
    }
}
