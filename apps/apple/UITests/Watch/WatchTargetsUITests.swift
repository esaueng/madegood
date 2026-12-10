import XCTest

/// Paddling targets on the watch (docs/metrics.md, "Paddling targets"). The demo paddles
/// at 64 SPM (kayak) or 48 SPM (canoe and SUP) and moves at 2.5 m/s (9.0 km/h), so each
/// range below puts both metrics in one state once they have settled and held. Each case
/// checks the state is spoken with its value and that the Speed row keeps its whole value
/// on screen beside the badge (design review TGT-1).
final class WatchTargetsUITests: XCTestCase {
    private struct Case {
        let sport: String
        let strokeRate: String
        let speed: String
        /// The spoken state for both metrics.
        let state: String
        let sizes: [String?]
    }

    private static let largest = "UICTContentSizeCategoryAccessibilityXXXL"

    override func setUp() {
        continueAfterFailure = false
    }

    func testTargetStates() {
        let cases = [
            Case(
                sport: "kayak", strokeRate: "50,58", speed: "1.5,2", state: "Above target",
                sizes: [nil, Self.largest]),
            Case(sport: "kayak", strokeRate: "70,90", speed: "3,4", state: "Below target", sizes: [nil]),
            Case(sport: "canoe", strokeRate: "40,55", speed: "2,3", state: "On target", sizes: [nil, Self.largest]),
        ]
        for test in cases {
            for size in test.sizes {
                check(test, size: size)
            }
        }
    }

    /// The speed target's badge sits in the header line, so the hero speed keeps the size
    /// it has without one (design review TGT-2).
    func testSpeedHeroKeepsItsSize() {
        func heroFrame(targets: Bool) -> CGRect {
            let app = launchDemoApp(
                extraArguments: targets ? ["-settings.targetSpeed.kayak", "1.5,2"] : [])
            start("kayak", app)
            let hero = app.staticTexts["metric.speed"]
            waitForLabel(hero, "9.0 km/h")
            if targets {
                waitFor(hero, value: "Above target", timeout: 45)
                attachScreenshot("speed hero with a target")
            }
            let frame = hero.frame
            app.terminate()
            return frame
        }
        let plain = heroFrame(targets: false)
        let withTarget = heroFrame(targets: true)
        XCTAssertEqual(withTarget.height, plain.height, accuracy: 1, "hero changed size: \(plain) → \(withTarget)")
        XCTAssertEqual(withTarget.width, plain.width, accuracy: 1, "hero changed size: \(plain) → \(withTarget)")
    }

    /// Pausing clears the badges; the strokes page then says why (design review TGT-11).
    /// The Speed row stays one element named "Speed" before its target settles, with it,
    /// and while paused (TGT-12, and the review of #285).
    func testStrokesPageShowsPaused() {
        let app = launchDemoApp(extraArguments: [
            "-settings.targetStrokeRate.kayak", "50,58", "-settings.targetSpeed.kayak", "1.5,2",
        ])
        start("kayak", app)
        goToPage(3, app)
        let rate = element("metric.strokeRate", in: app)
        XCTAssertTrue(rate.waitForExistence(timeout: 10))
        // Straight after the start, before the targets settle (10 s), the row is still
        // one element with its name.
        let speed = element("field.Speed", in: app)
        XCTAssertTrue(speed.waitForExistence(timeout: 5))
        XCTAssertEqual(speed.label, "Speed", "before the target settles")
        XCTAssertTrue((speed.value as? String)?.hasSuffix(" km/h") == true, "\(speed.value ?? "missing")")
        waitFor(rate, valueSuffix: ", Above target", timeout: 45)
        waitFor(speed, value: "9.0 km/h, Above target", timeout: 20)

        goToPage(1, app)
        let pause = app.buttons["control.pause"]
        XCTAssertTrue(pause.waitForExistence(timeout: 10))
        pause.tap()
        XCTAssertTrue(app.buttons["control.resume"].waitForExistence(timeout: 10))
        goToPage(3, app)
        let paused = app.staticTexts["strokes.pauseBadge"]
        XCTAssertTrue(paused.waitForExistence(timeout: 10))
        XCTAssertEqual(paused.label, "Paused")
        XCTAssertFalse((rate.value as? String ?? "").contains("target"), rate.value as? String ?? "")
        XCTAssertEqual(speed.label, "Speed", "paused")
        XCTAssertFalse((speed.value as? String ?? "").contains("target"), "paused: \(speed.value ?? "missing")")
        XCTAssertTrue((speed.value as? String)?.hasSuffix(" km/h") == true, "paused: \(speed.value ?? "missing")")
        attachScreenshot("strokes paused")
        app.terminate()
    }

    /// With no speed target the paddling Speed row is still one element named "Speed",
    /// and still found as static text, as other tests look it up (review of #285).
    func testSpeedRowNamedWithoutATarget() {
        let app = launchDemoApp()
        start("kayak", app)
        goToPage(3, app)
        let speed = app.staticTexts["field.Speed"]
        XCTAssertTrue(speed.waitForExistence(timeout: 10))
        XCTAssertEqual(speed.label, "Speed")
        waitFor(speed, value: "9.0 km/h", timeout: 20)
        app.terminate()
    }

    /// Always on (simulated with `-uiTestAlwaysOn`, the environment value only): the
    /// badges drop their fill and word for an outline round the glyph, and the state is
    /// still spoken (design review TGT-10). For screenshots; the real dimming needs a watch.
    func testAlwaysOnBadges() {
        let app = launchDemoApp(extraArguments: [
            "-uiTestAlwaysOn",
            "-settings.targetStrokeRate.kayak", "50,58", "-settings.targetSpeed.kayak", "3,4",
        ])
        start("kayak", app)
        let hero = app.staticTexts["metric.speed"]
        waitFor(hero, value: "Below target", timeout: 45)
        attachScreenshot("always on: speed page")
        goToPage(3, app)
        let rate = element("metric.strokeRate", in: app)
        XCTAssertTrue(rate.waitForExistence(timeout: 10))
        waitFor(rate, valueSuffix: ", Above target", timeout: 45)
        attachScreenshot("always on: strokes page")
        app.terminate()
    }

    private func check(_ test: Case, size: String?) {
        let name = "\(test.sport) \(test.state), \(size == nil ? "default" : "largest") text"
        let app = launchDemoApp(
            extraArguments: [
                "-settings.targetStrokeRate.\(test.sport)", test.strokeRate,
                "-settings.targetSpeed.\(test.sport)", test.speed,
            ] + (size.map { ["-UIPreferredContentSizeCategoryName", $0] } ?? []))
        start(test.sport, app)
        // The speed page: the hero speaks its target with its value.
        let hero = app.staticTexts["metric.speed"]
        waitFor(hero, value: test.state, timeout: 45)
        attachScreenshot("\(name): speed page")

        goToPage(3, app)
        // Any type: with the badge beside it the combined element is no longer plain text.
        let rate = element("metric.strokeRate", in: app)
        XCTAssertTrue(rate.waitForExistence(timeout: 10))
        waitFor(rate, valueSuffix: ", \(test.state)", timeout: 45)

        // The Speed row is one element: its name, then the value and the state.
        let speed = element("field.Speed", in: app)
        waitFor(speed, valueSuffix: ", \(test.state)", timeout: 20)
        // At the largest sizes the page scrolls, with the Speed row below the fold.
        if size != nil { scrollTo(speed, in: app) }
        attachScreenshot("\(name): strokes page")
        XCTAssertEqual(speed.label, "Speed", name)
        XCTAssertTrue((speed.value as? String)?.hasPrefix("9.0 km/h") == true, "\(name): \(speed.value ?? "missing")")
        // The row spans the page and, at the default size, sits wholly on screen. The badge
        // goes beside the value only when the whole value fits there (ViewThatFits), else
        // on a line of its own; the attached screenshots show which.
        let window = app.windows.firstMatch.frame
        XCTAssertGreaterThanOrEqual(speed.frame.minX, window.minX, "\(name): Speed row \(speed.frame)")
        XCTAssertLessThanOrEqual(speed.frame.maxX, window.maxX, "\(name): Speed row \(speed.frame)")
        if size == nil {
            XCTAssertTrue(window.contains(speed.frame), "\(name): Speed row \(speed.frame) outside \(window)")
        }
        XCTAssertGreaterThanOrEqual(speed.frame.width, window.width * 0.8, "\(name): Speed row \(speed.frame)")
        app.terminate()
    }

    private func start(_ sport: String, _ app: XCUIApplication) {
        let button = app.buttons["sport.\(sport)"]
        XCTAssertTrue(button.waitForExistence(timeout: 15))
        scrollTo(button, in: app)
        button.tap()
        XCTAssertTrue(app.staticTexts["metric.speed"].waitForExistence(timeout: 15))
    }

    private func waitFor(_ element: XCUIElement, value: String, timeout: TimeInterval) {
        let predicate = NSPredicate(format: "value == %@", value)
        XCTAssertEqual(
            XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: timeout),
            .completed, "\(element.identifier) never read \(value); last value: \(element.value ?? "missing")")
    }

    private func waitFor(_ element: XCUIElement, valueSuffix: String, timeout: TimeInterval) {
        let predicate = NSPredicate(format: "value ENDSWITH %@", valueSuffix)
        XCTAssertEqual(
            XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: timeout),
            .completed, "\(element.identifier) never showed \(valueSuffix); last value: \(element.value ?? "missing")")
    }

    /// Design review TGT-6: a bound's list opens at its current value, not at 20 spm, and
    /// goes back once a value is picked. The bounds read "From" and "To" (TGT-9).
    func testBoundListOpensAtTheCurrentValue() {
        let app = launchDemoApp(extraArguments: [
            "-settings.targetStrokeRate.kayak", "50,98", "-settings.speedUnit.kayak", "kn",
            "-settings.targetSpeed.kayak", "1.5,2",
        ])
        let settings = app.buttons["sportSettings.open.kayak"]
        XCTAssertTrue(settings.waitForExistence(timeout: 15))
        scrollTo(settings, in: app)
        settings.tap()
        // Rows below the fold of a 40 mm watch's lazy list exist only once scrolled to.
        XCTAssertTrue(app.buttons["sportSettings.firstScreen"].waitForExistence(timeout: 10))
        let alertsAndCues = app.buttons["sportSettings.alertsAndCues"]
        scrollTo(alertsAndCues, in: app)
        XCTAssertTrue(alertsAndCues.label.contains("Targets"), alertsAndCues.label)
        alertsAndCues.tap()

        let to = app.buttons["sportSettings.targetStrokeRateHigh"]
        XCTAssertTrue(app.buttons["sportSettings.distanceAlert"].waitForExistence(timeout: 10))
        scrollTo(to, in: app)
        XCTAssertEqual(to.label, "Stroke rate target to")
        to.tap()
        let current = app.buttons["98 spm"]
        XCTAssertTrue(current.waitForExistence(timeout: 10))
        XCTAssertTrue(current.isHittable, "the list did not open at the current value")
        XCTAssertFalse(app.buttons["52 spm"].isHittable, "the list opened at the top")
        attachScreenshot("to list")
        let next = app.buttons["100 spm"]
        scrollTo(next, in: app)
        next.tap()
        XCTAssertTrue(to.waitForExistence(timeout: 10))
        XCTAssertEqual(to.value as? String, "100 spm")

        // Review finding (#286): 2 m/s in knots is off the 0.5 kn steps. It shows as
        // "≈3.9 kn", and VoiceOver reads it exactly on the row and in the list.
        let speedTo = app.buttons["sportSettings.targetSpeedHigh"]
        scrollTo(speedTo, in: app)
        XCTAssertEqual(speedTo.value as? String, "3.89 kn")
        speedTo.tap()
        let exactOption = app.buttons["Current, 3.89 kn"]
        XCTAssertTrue(exactOption.waitForExistence(timeout: 10), "the list's off-grid option is not read exactly")
        XCTAssertTrue(exactOption.isHittable, "the list did not open at the current value")
        XCTAssertFalse(app.buttons["≈3.9 kn"].exists)
        attachScreenshot("speed to list")
        exactOption.tap()
        XCTAssertTrue(speedTo.waitForExistence(timeout: 10))
        XCTAssertEqual(speedTo.value as? String, "3.89 kn")
    }

    /// Review finding (#286): 1.8 m/s is 3.49892 kn, beside the 3.5 kn step. The list offers
    /// both, so VoiceOver must not read both as "3.5 kn": the bound reads "Current, 3.499 kn",
    /// and picking it keeps it.
    func testOffGridBoundBesideAStepReadsDistinctly() {
        let app = launchDemoApp(extraArguments: [
            "-settings.speedUnit.kayak", "kn", "-settings.targetSpeed.kayak", "1.5,1.8",
        ])
        let settings = app.buttons["sportSettings.open.kayak"]
        XCTAssertTrue(settings.waitForExistence(timeout: 15))
        scrollTo(settings, in: app)
        settings.tap()
        XCTAssertTrue(app.buttons["sportSettings.firstScreen"].waitForExistence(timeout: 10))
        let alertsAndCues = app.buttons["sportSettings.alertsAndCues"]
        scrollTo(alertsAndCues, in: app)
        alertsAndCues.tap()

        let speedTo = app.buttons["sportSettings.targetSpeedHigh"]
        XCTAssertTrue(app.buttons["sportSettings.distanceAlert"].waitForExistence(timeout: 10))
        scrollTo(speedTo, in: app)
        XCTAssertEqual(speedTo.value as? String, "3.499 kn")
        speedTo.tap()
        let current = app.buttons["Current, 3.499 kn"]
        XCTAssertTrue(current.waitForExistence(timeout: 10), "the off-grid bound does not read distinctly")
        XCTAssertTrue(current.isHittable, "the list did not open at the current value")
        let step = app.buttons.matching(NSPredicate(format: "label == %@", "3.5 kn"))
        XCTAssertEqual(step.count, 1, "the bound and the 3.5 kn step read the same")
        attachScreenshot("speed to list beside a step")
        current.tap()
        XCTAssertTrue(speedTo.waitForExistence(timeout: 10))
        XCTAssertEqual(speedTo.value as? String, "3.499 kn", "keeping the bound changed it")
    }
}
