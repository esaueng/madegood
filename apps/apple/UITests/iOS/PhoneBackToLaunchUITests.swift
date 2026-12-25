import XCTest

/// Back to launch on the iPhone's own recording (#248). The demo heads east, so launch is
/// due west.
final class PhoneBackToLaunchUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    func testBackToLaunchCard() {
        let app = launchDemoApp(extraArguments: ["-app.appearance", "light"])
        let start = app.buttons["sport.kayak"]
        XCTAssertTrue(start.waitForExistence(timeout: 15))
        // The pinned tab bar can cover the card while SwiftUI still calls it hittable.
        for _ in 0..<6 where start.frame.maxY > app.tabBars.firstMatch.frame.minY - 12 {
            let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.51))
            let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
            from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.15)
        }
        start.tap()
        XCTAssertTrue(element("metric.speed", in: app).waitForExistence(timeout: 15))

        // Straight after the headline metrics, above More metrics (BTL-10).
        let card = element("live.launch", in: app)
        XCTAssertTrue(card.waitForExistence(timeout: 15))
        let more = app.buttons["More metrics"].firstMatch
        if more.exists { XCTAssertLessThan(card.frame.minY, more.frame.minY, "card below More metrics") }
        scrollFullyIntoView(card, in: app, column: 0.1)
        let distance = element("launch.distance", in: app)
        XCTAssertTrue(distance.waitForExistence(timeout: 15))
        // The bearing always says "true", and the arrow mode is spoken with it (BTL-1).
        waitForValue(element("launch.bearing", in: app), "270 degrees true, arrow relative to your course")
        XCTAssertTrue(element("launch.notForNavigation", in: app).exists)
        // Launch is behind a boat heading east; units are spoken in full.
        // Relative to the course, never the bow (Sol review of #287).
        let behind = "(behind you, relative to your course|1[5-9][0-9] degrees (left|right) of your course)"
        waitForValue(distance, ".*, launch \(behind)", matches: true)
        XCTAssertTrue(
            ["meters", "kilometers"].contains { (distance.value as? String)?.contains($0) == true },
            "distance: \(String(describing: distance.value))")
        waitForValue(element("launch.timeHome", in: app), "minute", contains: true)
        attachScreenshot("back to launch")
        endSession(app)
        leaveSavedSession(app)
    }

    /// The turnaround alert (#273) with a 1 min budget: half the budget passes at 0:30, so
    /// the backstop fires then (the estimate cannot, in the first minute). The banner shows
    /// with a large Heading back button, and Later leaves the reminder on the card.
    func testTurnBackBanner() {
        let app = startTurnaroundDemo()
        let banner = element("turnaround.banner", in: app)
        XCTAssertTrue(banner.waitForExistence(timeout: 90))
        XCTAssertTrue(banner.label.contains("Turn back"), "banner: \(banner.label)")
        let headingBack = app.buttons["turnaround.headingBack"]
        XCTAssertTrue(headingBack.exists)
        XCTAssertGreaterThanOrEqual(headingBack.frame.height, 44, "a target for wet hands")
        let card = element("live.launch", in: app)
        scrollFullyIntoView(card, in: app, column: 0.1)
        XCTAssertFalse(element("launch.turnaround", in: app).exists, "the banner already gives the warning")
        XCTAssertTrue(element("launch.notForNavigation", in: app).exists)
        // Wait for the banner to finish sliding in: a tap mid-slide is lost (#317).
        let later = app.buttons["turnaround.later"]
        waitForRest(later, in: app)
        attachScreenshot("turn back")
        later.tap()
        XCTAssertTrue(banner.waitForNonExistence(timeout: 5))
        waitForLabel(element("launch.turnaround", in: app), "Turn back now", timeout: 15)
        endSession(app)
        leaveSavedSession(app)
    }

    /// "Heading back" on the banner ends the alert for the session: the banner closes, the
    /// card says "Heading back", and no repeat comes 2 min later although the alert is
    /// still due.
    func testHeadingBackEndsTheAlert() {
        let app = startTurnaroundDemo()
        let banner = element("turnaround.banner", in: app)
        XCTAssertTrue(banner.waitForExistence(timeout: 90))
        let alertedAt = Date()
        let headingBack = app.buttons["turnaround.headingBack"]
        // Tap once it has finished sliding in: a tap mid-slide is lost (#317).
        waitForRest(headingBack, in: app)
        XCTAssertTrue(headingBack.isHittable)
        headingBack.tap()
        XCTAssertTrue(banner.waitForNonExistence(timeout: 5))
        let card = element("live.launch", in: app)
        scrollFullyIntoView(card, in: app, column: 0.1)
        waitForLabel(element("launch.turnaround", in: app), "Heading back", timeout: 15)
        attachScreenshot("heading back")
        // The repeat would come 2 min after the alert.
        let quiet = 135 - Date().timeIntervalSince(alertedAt)
        XCTAssertFalse(banner.waitForExistence(timeout: max(quiet, 0)), "a repeat after Heading back")
        endSession(app)
        leaveSavedSession(app)
    }

    /// Review of #300 (round 7), 1: the watch fires the alert while the phone mirrors it,
    /// and the user taps "Heading back" on the watch while the phone's banner is up. The
    /// next snapshot says headed back, and the phone's banner goes at once, not when its
    /// 30 s timer runs out.
    func testHeadingBackOnTheWatchClosesThePhoneBanner() {
        let app = launchDemoApp(extraArguments: [
            "-app.appearance", "light", "-demoWatchMirror", "-demoWatchTurnaround", "-demoManualHeadingBack",
            "-demoTriggerWatchTurnaround", "-demoOmitMapKit",
        ])
        let trigger = app.buttons["demo.watchTurnaround"]
        XCTAssertTrue(trigger.waitForExistence(timeout: 15))
        let shownAt = Date()
        trigger.tap()
        XCTAssertTrue(element("status.watchWorkout", in: app).waitForExistence(timeout: 15))
        let banner = element("turnaround.banner", in: app)
        XCTAssertTrue(banner.waitForExistence(timeout: 15))
        let bannerFrame = waitForRest(banner, in: app)
        attachScreenshot("turn back from the watch")
        // Send the Watch snapshot while the banner is visible. The phone's own
        // Heading back action must not be involved. Auto-dismiss takes 30 s.
        let send = app.buttons["demo.watchHeadingBack"]
        XCTAssertGreaterThan(send.frame.minY, bannerFrame.maxY)
        XCTAssertTrue(send.isHittable)
        XCTAssertTrue(banner.exists)
        send.tap()
        XCTAssertTrue(send.waitForNonExistence(timeout: 5))
        XCTAssertTrue(banner.waitForNonExistence(timeout: 15), "the banner outlived the watch's Heading back")
        // Counted from before the tap that raised the banner, so its own timer can't have run
        // out within 30 s. Slow queries used up a tighter limit on their own (#415).
        XCTAssertLessThan(Date().timeIntervalSince(shownAt), 30, "the banner may have closed by itself")
        XCTAssertFalse(banner.waitForExistence(timeout: 3), "a banner after Heading back")
    }

    /// The demo kayak with a 1 min turnaround budget, recording.
    private func startTurnaroundDemo() -> XCUIApplication {
        let app = launchDemoApp(extraArguments: [
            "-app.appearance", "light", "-settings.turnaround.kayak", "1", "-demoSilentCues", "-demoOmitMapKit",
        ])
        let start = app.buttons["sport.kayak"]
        XCTAssertTrue(start.waitForExistence(timeout: 15))
        scrollFullyIntoView(start, in: app, column: 0.5)
        start.tap()
        XCTAssertTrue(element("metric.speed", in: app).waitForExistence(timeout: 15))
        return app
    }

    /// Design review BTL-3 / X-3, and Sol's review of #287: at the largest text size the
    /// distance and time home scale fully (a cap at AX2 kept them at about 154% of the
    /// default), the card changes layout instead, and scrolling brings each value clear of
    /// the navigation bar and the pinned controls.
    func testBackToLaunchValuesScaleFullyAtLargestTextSize() {
        let normal = launchValueHeights(extraArguments: [])
        let largest = launchValueHeights(
            extraArguments: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"],
            checkClearOfControls: true)
        // Caption plus value. Both at full AX5 size are about 2.3 times the default; capped at
        // AX2 they were about 1.7 times. Each row is checked, so a cap on either one fails.
        for id in Self.valueIDs {
            let ratio = (largest[id] ?? 0) / max(normal[id] ?? 0, 1)
            XCTAssertGreaterThanOrEqual(
                ratio, 2, "\(id): \(normal[id] ?? 0) pt at default, \(largest[id] ?? 0) pt at AX5")
        }
    }

    private static let valueIDs = ["launch.distance", "launch.timeHome"]

    /// The heights of the distance and time home elements (caption and value) once the card
    /// has a reading.
    private func launchValueHeights(
        extraArguments: [String], checkClearOfControls: Bool = false
    ) -> [String: CGFloat] {
        let app = launchDemoApp(extraArguments: extraArguments)
        let start = app.buttons["sport.kayak"]
        XCTAssertTrue(start.waitForExistence(timeout: 15))
        scrollFullyIntoView(start, in: app, column: 0.5)
        start.tap()
        XCTAssertTrue(element("launch.distance", in: app).waitForExistence(timeout: 20))
        waitForValue(element("launch.bearing", in: app), "270 degrees true", contains: true)
        // The estimate can update after the bearing. Allow a delayed simulator
        // snapshot before measuring, then check visibility independently below.
        waitForValue(element("launch.timeHome", in: app), "minute", contains: true, timeout: 60)
        var heights: [String: CGFloat] = [:]
        for id in Self.valueIDs { heights[id] = element(id, in: app).frame.height }
        if checkClearOfControls {
            let controls = app.buttons["control.lap"]
            XCTAssertTrue(controls.waitForExistence(timeout: 5))
            for id in Self.valueIDs {
                let value = element(id, in: app)
                scrollClear(value, below: app.navigationBars.firstMatch.frame.maxY, above: controls.frame.minY, in: app)
                attachScreenshot("\(id) at AX5")
            }
        }
        endSession(app)
        leaveSavedSession(app)
        return heights
    }

    /// Drags the live screen in short steps until `element` sits wholly between `top` and
    /// `bottom`.
    private func scrollClear(
        _ element: XCUIElement, below top: CGFloat, above bottom: CGFloat, in app: XCUIApplication
    ) {
        let window = app.windows.firstMatch
        func clear() -> Bool { element.frame.minY >= top && element.frame.maxY <= bottom }
        for _ in 0..<20 where !clear() {
            let down = element.frame.maxY > bottom
            let from = window.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: down ? 0.6 : 0.4))
            let to = window.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: down ? 0.5 : 0.5))
            from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.2)
        }
        XCTAssertTrue(clear(), "\(element) at \(element.frame) not clear between \(top) and \(bottom)")
    }

    private func waitForValue(
        _ element: XCUIElement, _ value: String, contains: Bool = false, matches: Bool = false,
        timeout: TimeInterval = 30
    ) {
        let format = matches ? "value MATCHES %@" : contains ? "value CONTAINS %@" : "value == %@"
        let predicate = NSPredicate(format: format, value)
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        XCTAssertEqual(
            XCTWaiter().wait(for: [expectation], timeout: timeout), .completed,
            "\(element) never had value \(value); last: \(String(describing: element.value))")
    }
}
