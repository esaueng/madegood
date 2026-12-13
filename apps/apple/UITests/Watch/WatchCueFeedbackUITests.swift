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

    /// The header and speed row can update in separate accessibility snapshots.
    /// Require two matching layouts, including the absence of the cue between milestones.
    @MainActor
    private func bestsLayout(
        in app: XCUIApplication, window: CGRect, header: String, visible: Bool, timeout: Duration,
        file: StaticString = #filePath, line: UInt = #line
    ) throws -> (top: CGFloat, header: XCUIElementSnapshot?) {
        let deadline = ContinuousClock.now + timeout
        var previous: (CGRect, CGRect?)?
        repeat {
            if let screen = try? app.snapshot(),
                let peak = screen.firstMatch(where: { $0.identifier == "speed.2s" }),
                !peak.frame.isEmpty, window.contains(peak.frame)
            {
                let item = screen.firstMatch { $0.identifier == header }
                let frame = item?.frame
                if (item != nil) == visible, frame.map({ !$0.isEmpty && window.contains($0) }) ?? true {
                    if let previous, previous == (peak.frame, frame) { return (peak.frame.minY, item) }
                    previous = (peak.frame, frame)
                    continue
                }
            }
            previous = nil
            RunLoop.current.run(until: .now.addingTimeInterval(0.25))
        } while ContinuousClock.now < deadline
        XCTFail("Bests did not settle with \(header) visible = \(visible)", file: file, line: line)
        throw CancellationError()
    }

    @MainActor
    func testDistanceCueKeepsSpeedBestsInPlace() throws {
        let app = launchDemoApp(extraArguments: [
            "-settings.distanceAlert.windsurfing", "0.1",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
        ])
        let sport = app.buttons["sport.windsurfing"]
        XCTAssertTrue(sport.waitForExistence(timeout: 15))
        scrollTo(sport, in: app)
        sport.tap()
        XCTAssertTrue(app.staticTexts["metric.speed"].waitForExistence(timeout: 15))
        goToPage(3, app)
        let window = app.windows.firstMatch.frame
        let cue = "distanceAlert.banner"
        let before = try bestsLayout(in: app, window: window, header: cue, visible: false, timeout: .seconds(15))
        let during = try bestsLayout(in: app, window: window, header: cue, visible: true, timeout: .seconds(45))
        XCTAssertLessThanOrEqual(try XCTUnwrap(during.header).frame.maxY, during.top)
        XCTAssertEqual(during.top, before.top, accuracy: 2)
        attachScreenshot("distance cue on bests")
        let after = try bestsLayout(in: app, window: window, header: cue, visible: false, timeout: .seconds(10))
        XCTAssertEqual(after.top, before.top, accuracy: 2)
    }

    @MainActor
    func testLongBestAtDefaultText() throws {
        try checkBestPosition(large: false)
    }

    @MainActor
    func testLongBestKeepsSpeedsInPlace() throws {
        try checkBestPosition(large: true)
    }

    @MainActor
    private func checkBestPosition(large: Bool) throws {
        let app = launchDemoApp(extraArguments: [
            "-demoRuns", "-demoRunBest", "-settings.runCallouts.windsurfing", "1",
            "-settings.speedUnit.windsurfing", "kmh", "-demoDoubleDigitRun",
        ] + (large ? ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] : []))
        let sport = app.buttons["sport.windsurfing"]
        XCTAssertTrue(sport.waitForExistence(timeout: 15))
        scrollTo(sport, in: app)
        sport.tap()
        XCTAssertTrue(app.staticTexts["metric.speed"].waitForExistence(timeout: 15))
        goToPage(3, app)
        // Read the row and header together, before and after the first run.
        let window = app.windows.firstMatch.frame
        let before = try bestsLayout(in: app, window: window, header: "live.lastRun", visible: false, timeout: .seconds(15))
        attachScreenshot(large ? "before long best" : "before long best default")
        let after = try bestsLayout(in: app, window: window, header: "live.lastRun", visible: true, timeout: .seconds(60))
        let run = try XCTUnwrap(after.header)
        XCTAssertEqual(run.label, "New best. Last run, run 12, 28.8 km/h")
        XCTAssertLessThanOrEqual(run.frame.maxY, after.top)
        XCTAssertEqual(after.top, before.top, accuracy: 2)
        attachScreenshot(large ? "after long best" : "after long best default")
    }

    @MainActor
    func testLongPersonalBestAtLargestText() throws {
        try checkPersonalBest(long: true)
    }

    @MainActor
    func testPersonalBestAtLargestText() throws {
        try checkPersonalBest(long: false)
    }

    @MainActor
    private func checkPersonalBest(long: Bool) throws {
        let app = launchDemoApp(extraArguments: [
            "-demoRuns", "-demoRunBest", "-settings.runCallouts.windsurfing", "1",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
        ] + (long ? ["-settings.speedUnit.windsurfing", "kmh", "-demoDoubleDigitRun"] : []))
        let sport = app.buttons["sport.windsurfing"]
        XCTAssertTrue(sport.waitForExistence(timeout: 15))
        scrollTo(sport, in: app)
        let window = app.windows.firstMatch.frame
        sport.tap()
        let sample = try watchBanner("cue.runBanner", in: app, window: window, timeout: .seconds(60))
        let result = long ? "Run 12, 28.8 kilometers an hour." : "Run 1, 15.6 knots."
        XCTAssertTrue(sample.banner.label.hasPrefix("New top speed. " + result), sample.banner.label)
        attachScreenshot(long ? "long best largest text" : "new best largest text")
    }

    /// `-demoRuns` stops the demo board every half minute, so each run ends and is called out.
    @MainActor
    func testRunCalloutBanner() throws {
        for size in sizes {
            let app = launchDemoApp(
                extraArguments: ["-demoRuns", "-settings.runCallouts.windsurfing", "1"]
                    + (size.map { ["-UIPreferredContentSizeCategoryName", $0] } ?? []))
            let windsurfing = app.buttons["sport.windsurfing"]
            XCTAssertTrue(windsurfing.waitForExistence(timeout: 15))
            scrollTo(windsurfing, in: app)
            let window = app.windows.firstMatch.frame
            windsurfing.tap()
            XCTAssertTrue(app.staticTexts["metric.speed"].waitForExistence(timeout: 15))

            let status = element("live.cueStatus", in: app)
            XCTAssertTrue(status.waitForExistence(timeout: 10))
            XCTAssertEqual(status.label, "Spoken cues on")

            // Keep the settled frame and label together even if the cue expires during capture.
            let banner = try watchBanner("cue.runBanner", in: app, window: window, timeout: .seconds(60)).banner
            XCTAssertTrue(banner.label.hasPrefix("Run 1, top 15.6 knots."), "banner: \(banner.label)")
            attachScreenshot("run callout banner \(size == nil ? "default" : "largest") text")
            XCTAssertTrue(window.contains(banner.frame))
            if size == nil {
                XCTAssertLessThanOrEqual(banner.frame.height, 36, "one run fits on a single line")
            }

            // Pages: controls, metrics, speed bests, back to launch, map.
            goToPage(3, app)
            let lastRun = element("live.lastRun", in: app)
            XCTAssertTrue(lastRun.waitForExistence(timeout: 10))
            waitForRest(lastRun, in: app)
            XCTAssertEqual(lastRun.label, "Last run, run 1, 15.6 kn")
            if size != nil {
                let peak = element("speed.2s", in: app)
                let sustained = element("speed.10s", in: app)
                XCTAssertGreaterThanOrEqual(sustained.frame.minY, peak.frame.maxY)
                XCTAssertTrue(app.windows.firstMatch.frame.contains(peak.frame))
                XCTAssertGreaterThanOrEqual(lastRun.frame.minY, element("page.speed", in: app).frame.maxY)
            }
            XCTAssertGreaterThanOrEqual(lastRun.frame.minY, 20, "leave room for the system clock")
            XCTAssertTrue(app.windows.firstMatch.frame.contains(lastRun.frame))
            if size == nil {
                XCTAssertFalse(element("speed.alpha500", in: app).exists)
                let lastBest = element("speed.10s", in: app)
                XCTAssertTrue(app.windows.firstMatch.frame.contains(lastBest.frame), "last row: \(lastBest.frame)")
            }
            attachScreenshot("last run \(size == nil ? "default" : "largest") text")
            endWatchSession(app)
        }
    }

    /// Targets below the demo's 64 SPM and 2.5 m/s, watched from the map page, which has no
    /// badge: the cue shows as a banner there.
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

            // Kayak pages: controls, metrics, strokes, back to launch, map.
            goToPage(5, app)
            XCTAssertTrue(app.otherElements["page.map"].waitForExistence(timeout: 10))
            let banner = element("cue.targetBanner", in: app)
            XCTAssertTrue(banner.waitForExistence(timeout: 60), "no target banner")
            XCTAssertTrue(banner.label.contains("Above target"), "banner: \(banner.label)")
            sleep(1)
            attachScreenshot("target banner \(size == nil ? "default" : "largest") text")
            endWatchSession(app)
        }
    }

    /// Sol review finding 1: on a 40 mm watch a two-line target banner at the top of the
    /// controls page covered the top of the MOB button for up to 5 s. No banner may overlap
    /// any part of the MOB control: with target cues firing (targets below the demo's pace),
    /// the controls page is watched for a minute, longer than the demo takes to show a target
    /// banner, and every banner seen must lie clear of the MOB button.
    func testNoBannerOverlapsTheManOverboardButton() {
        let banners = ["cue.targetBanner", "cue.runBanner", "cue.mutedBanner", "distanceAlert.banner"]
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

            goToPage(1, app)
            let mob = app.buttons["control.mob"]
            XCTAssertTrue(mob.waitForExistence(timeout: 10))
            let mobFrame = mob.frame
            let label = size == nil ? "default" : "largest"
            let deadline = Date.now.addingTimeInterval(60)
            var seen = 0
            while Date.now < deadline {
                for id in banners {
                    let banner = element(id, in: app)
                    guard banner.exists else { continue }
                    seen += 1
                    let frame = banner.frame
                    if frame.intersects(mobFrame) {
                        attachScreenshot("banner over MOB \(label) text")
                        XCTFail("\(id) \(frame) overlaps the MOB button \(mobFrame) at \(label) text")
                        return
                    }
                }
                Thread.sleep(forTimeInterval: 0.5)
            }
            XCTAssertTrue(mob.isHittable, "the MOB button is covered at \(label) text")
            attachScreenshot("controls page after a minute of target cues, \(label) text (\(seen) banner sightings)")
            endWatchSession(app)
        }
    }
}
