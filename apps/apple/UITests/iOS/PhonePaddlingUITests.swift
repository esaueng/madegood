import XCTest

/// The paddling sport page on the iPhone: live stroke rate and count from the demo's
/// synthetic wrist motion, and the stroke section of a recorded kayak session.
final class PhonePaddlingUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    func testLiveStrokes() {
        let app = launchDemoApp(extraArguments: ["-app.appearance", "light"])
        let start = app.buttons["sport.kayak"]
        XCTAssertTrue(start.waitForExistence(timeout: 15))
        start.tap()

        // The demo paddles at 64 SPM, two strokes per wrist cycle.
        let rate = element("metric.strokeRate", in: app)
        XCTAssertTrue(rate.waitForExistence(timeout: 15))
        XCTAssertEqual(rate.label, "Stroke rate")
        let predicate = NSPredicate(format: "value MATCHES %@", "6[2-6] strokes per minute")
        XCTAssertEqual(
            XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: rate)], timeout: 30),
            .completed, "stroke rate never settled; last value: \(rate.value ?? "missing")")
        let strokes = element("metric.strokes", in: app)
        XCTAssertGreaterThan(Int(strokes.value as? String ?? "") ?? 0, 0)
        let perStroke = element("metric.distancePerStroke", in: app)
        XCTAssertTrue((perStroke.value as? String)?.hasSuffix(" meters") == true)
        // Strokes sit below the regular metrics and above the pinned controls.
        XCTAssertLessThan(element("metric.time", in: app).frame.maxY, rate.frame.minY)
        XCTAssertLessThan(rate.frame.maxY, app.buttons["control.lap"].frame.minY)
        // A fresh simulator asks for location for the live map; answer so the card is visible.
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let allow = springboard.buttons["Allow While Using App"]
        if allow.exists { allow.tap() }
        attachScreenshot("paddling live")

        endSession(app)
        leaveSavedSession(app)
        XCTAssertTrue(start.waitForExistence(timeout: 20))
    }

    /// Targets below, above and around the demo's rate and speed: both metrics settle, hold
    /// and show High, Low or On target (docs/metrics.md, "Paddling targets"), in light and
    /// dark mode, on kayak and SUP, and at the largest text size.
    func testLiveTargets() {
        // (sport, stroke rate range, speed range, spoken state, appearance, text size): the
        // demo paddles at 64 SPM (kayak) or 48 SPM (SUP) and moves at 9.0 km/h.
        let cases: [(String, String, String, String, String, String?)] = [
            ("kayak", "50,58", "1.5,2", "Above target", "dark", nil),
            ("kayak", "50,58", "1.5,2", "Above target", "light", "UICTContentSizeCategoryAccessibilityXXXL"),
            ("kayak", "70,90", "3,4", "Below target", "light", nil),
            ("sup", "40,55", "2,3", "On target", "dark", nil),
        ]
        for (sport, strokeRate, speed, state, appearance, size) in cases {
            let name = "\(sport) \(state), \(appearance)\(size == nil ? "" : ", largest text")"
            let app = launchDemoApp(
                extraArguments: [
                    "-app.appearance", appearance,
                    "-settings.targetStrokeRate.\(sport)", strokeRate,
                    "-settings.targetSpeed.\(sport)", speed,
                ] + (size.map { ["-UIPreferredContentSizeCategoryName", $0] } ?? []))
            let start = app.buttons["sport.\(sport)"]
            XCTAssertTrue(start.waitForExistence(timeout: 15))
            scrollTo(start, in: app)
            start.tap()

            let rate = element("metric.strokeRate", in: app)
            XCTAssertTrue(rate.waitForExistence(timeout: 15))
            let primary = element("metric.speed", in: app)
            for metric in [rate, primary] {
                let zone = NSPredicate(format: "value ENDSWITH %@", ", \(state)")
                XCTAssertEqual(
                    XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: zone, object: metric)], timeout: 45),
                    .completed,
                    "\(name): \(metric.identifier) never showed its target; last value: \(metric.value ?? "missing")")
            }
            // The primary speed, with its larger badge, stays within the screen's width.
            let window = app.windows.firstMatch.frame
            XCTAssertGreaterThanOrEqual(primary.frame.minX, window.minX, name)
            XCTAssertLessThanOrEqual(primary.frame.maxX, window.maxX, name)
            attachScreenshot("paddling targets: \(name)")
            endSession(app)
            leaveSavedSession(app)
            app.terminate()
        }
    }

    func testSessionDetailStrokes() {
        for appearance in ["light", "dark"] {
            let app = launchDemoHistory(extraArguments: ["-demoOmitMapKit", "-app.appearance", appearance])
            app.tabBars.buttons["History"].tap()
            let rows = app.buttons.matching(identifier: "session.row")
            let kayak = rows.containing(.staticText, identifier: "Kayak").firstMatch
            XCTAssertTrue(kayak.waitForExistence(timeout: 15))
            scrollTo(kayak, in: app)
            kayak.tap()

            let chart = element("chart.strokeRate", in: app)
            XCTAssertTrue(element("replay.map", in: app).waitForExistence(timeout: 20))
            scrollTo(chart, in: app)
            let count = app.staticTexts["stat.Strokes"]
            XCTAssertTrue(count.exists)
            // About 66 SPM for 15 minutes and 72 SPM for 18: over 2,000 strokes.
            XCTAssertGreaterThan(Int(count.label) ?? 0, 2_000)
            // The tiles set a unit off with a thin space.
            let average = app.staticTexts["stat.Avg stroke rate"].label.split(whereSeparator: \.isWhitespace)
            XCTAssertEqual(average.last, "spm", average.joined(separator: " "))
            let value = Int(average.first ?? "") ?? 0
            XCTAssertTrue((66...72).contains(value), average.joined(separator: " "))
            XCTAssertEqual(app.staticTexts["stat.Per stroke"].label.split(whereSeparator: \.isWhitespace).last, "m")
            // Kayak has no paddling side.
            XCTAssertFalse(app.staticTexts["stat.Side switches"].exists)
            attachScreenshot("\(appearance) detail strokes")
            app.terminate()
        }
    }
}
