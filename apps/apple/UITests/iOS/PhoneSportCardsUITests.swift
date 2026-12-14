import XCTest

/// The iPhone's sport cards and per-sport settings, which match the watch's.
final class PhoneSportCardsUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    /// Set a countdown and first screen from a card's gear, then start: countdown with
    /// Sync (sailing) → the session opens on distance.
    func testCardSettingsCountdownAndStart() {
        let app = launchDemoHistory()
        let sailing = app.buttons["sport.sailing"]
        XCTAssertTrue(sailing.waitForExistence(timeout: 15))
        let history = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value BEGINSWITH 'Last session '"), object: sailing)
        XCTAssertEqual(XCTWaiter.wait(for: [history], timeout: 10), .completed)
        attachScreenshot("cards")

        app.buttons["sportSettings.open.sailing"].tap()
        let countdown = app.buttons["sportSettings.countdown"]
        XCTAssertTrue(countdown.waitForExistence(timeout: 10))
        attachScreenshot("card settings sheet")
        // How the countdown behaves shows only once one is set (touch review 08).
        let countdownFooter = element("sportSettings.countdownFooter", in: app)
        XCTAssertFalse(countdownFooter.exists)
        choose("1 min", from: countdown, app)
        XCTAssertTrue(countdownFooter.waitForExistence(timeout: 5))
        XCTAssertTrue(countdownFooter.label.hasPrefix("Taps each minute"), countdownFooter.label)
        choose("Distance", from: app.buttons["sportSettings.firstScreen"], app)
        app.buttons["sportSettings.done"].tap()

        XCTAssertTrue(sailing.waitForExistence(timeout: 10))
        XCTAssertEqual(sailing.label, "Start Sailing")
        XCTAssertEqual(sailing.value as? String, "1 min countdown")
        attachScreenshot("cards with countdown")
        sailing.tap()

        let time = element("countdown.time", in: app)
        XCTAssertTrue(time.waitForExistence(timeout: 10))
        sleep(2)
        attachScreenshot("countdown")
        app.buttons["countdown.sync"].tap()
        // 0:57 or so rounds to 1:00.
        XCTAssertTrue(["60 seconds to start", "59 seconds to start"].contains(time.label), "after sync: \(time.label)")
        app.buttons["countdown.startNow"].tap()

        let distance = element("metric.distance", in: app)
        XCTAssertTrue(distance.waitForExistence(timeout: 15))
        XCTAssertEqual(distance.label, "Distance")
        let speed = element("metric.speed", in: app)
        waitForMetricValue(speed, "4.9 knots")
        XCTAssertLessThan(distance.frame.maxY, speed.frame.minY)
        attachScreenshot("live distance first")

        endSession(app)
        leaveSavedSession(app)
        XCTAssertTrue(sailing.waitForExistence(timeout: 20))
    }

    /// Swiping a sport row offers Hide; it leaves the list, and Undo brings it back.
    func testSwipeHidesSport() {
        let app = launchDemoApp()
        let canoe = app.buttons["sport.canoe"]
        XCTAssertTrue(canoe.waitForExistence(timeout: 15))
        canoe.swipeLeft()
        let hide = app.buttons["sport.hide.canoe"]
        XCTAssertTrue(hide.waitForExistence(timeout: 5))
        attachScreenshot("swipe to hide")
        hide.tap()
        // Use the five-second Undo window for tapping Undo. Check removal on the
        // second hide, when we let the toast expire.
        let undo = app.buttons["sport.undoHide"]
        XCTAssertTrue(undo.waitForExistence(timeout: 5))
        undo.tap()
        XCTAssertTrue(canoe.waitForExistence(timeout: 5))
        attachScreenshot("restored with undo")

        // Hidden for real: it stays gone after the toast, and Settings shows it as hidden.
        canoe.swipeLeft()
        hide.tap()
        XCTAssertTrue(canoe.waitForNonExistence(timeout: 5))
        XCTAssertTrue(undo.waitForNonExistence(timeout: 10))
        XCTAssertFalse(canoe.exists)
        app.tabBars.buttons["Settings"].tap()
        XCTAssertTrue(app.staticTexts["Hidden"].waitForExistence(timeout: 10))
    }

    /// Hiding a sport in Settings removes its card; the last visible sport cannot be hidden.
    func testHiddenSportLeavesTheGrid() {
        let app = launchDemoApp()
        XCTAssertTrue(app.buttons["sport.canoe"].waitForExistence(timeout: 15))

        app.tabBars.buttons["Settings"].tap()
        let row = app.buttons["settings.sport.canoe"]
        scrollTo(row, in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        let visible = app.switches["sportSettings.visible"]
        // A lazy row at the bottom of the form: it exists once scrolled to.
        _ = visible.waitForExistence(timeout: 5)
        scrollFullyIntoView(visible, in: app)
        XCTAssertEqual(visible.value as? String, "1")
        // Waits for the value to follow the stored setting: a slow simulator can report the
        // old value just after the tap.
        setSwitch(visible, on: false, in: app)
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Hidden"].waitForExistence(timeout: 10))
        attachScreenshot("settings with hidden sport")

        app.tabBars.buttons["Record"].tap()
        XCTAssertTrue(app.buttons["sport.kayak"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["sport.canoe"].exists)
    }

    /// Picks `option` from a menu-style picker in a form.
    private func choose(_ option: String, from picker: XCUIElement, _ app: XCUIApplication) {
        XCTAssertTrue(picker.waitForExistence(timeout: 10))
        picker.tap()
        let item = app.buttons[option].firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 10), "no \(option) in the menu")
        item.tap()
        XCTAssertTrue(picker.waitForExistence(timeout: 10))
    }
}

/// Dragging the start screen's sports into the user's own order.
final class PhoneSportOrderUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    /// Touch and hold a card, drag it above another: the new order shows, survives a
    /// relaunch, and Settings can put it back to most recent first.
    @MainActor
    func testDragReordersSportsAndSticks() throws {
        var app = launchDemoApp(extraArguments: ["-app.appearance", "dark"])
        let canoe = app.buttons["sport.canoe"]
        let sailing = app.buttons["sport.sailing"]
        XCTAssertTrue(canoe.waitForExistence(timeout: 15))
        XCTAssertTrue(sailing.waitForExistence(timeout: 5))
        let canoeWasBelow = canoe.frame.minY > sailing.frame.minY
        let (moving, target) = canoeWasBelow ? (canoe, sailing) : (sailing, canoe)
        // Fix both points before lifting the row. The target card moves as the list
        // makes space, so drag past its original midpoint without tracking the button.
        let window = app.windows.firstMatch
        let bounds = window.frame
        let source = moving.frame
        let destination = target.frame
        XCTAssertTrue(bounds.contains(source) && bounds.contains(destination))
        let origin = window.coordinate(withNormalizedOffset: .zero)
        let from = origin.withOffset(CGVector(dx: source.midX - bounds.minX, dy: source.midY - bounds.minY))
        let to = origin.withOffset(CGVector(
            dx: source.midX - bounds.minX, dy: destination.minY + destination.height * 0.2 - bounds.minY))
        // Inspect the lift before the finger moves. The rectangular backing disappears on drop.
        let resting = try XCTUnwrap(Self.edgeColors(at: source))
        let lifted = expectation(description: "Captured the lifted sport card")
        let holdDuration = 2.5
        let holdEnds = ContinuousClock.now.advanced(by: .seconds(holdDuration))
        let timer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { timer in
            let edge = MainActor.assumeIsolated { Self.edgeColors(at: source) }
            // A vacated row also looks different. Only accept samples during the hold.
            guard ContinuousClock.now < holdEnds, let edge, edge != resting else { return }
            timer.invalidate()
            XCTAssertFalse(edge.contains(0), "Black rectangle around the lifted sport card")
            lifted.fulfill()
        }
        timer.fireDate = Date().addingTimeInterval(1.1)
        from.press(forDuration: holdDuration, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 1)
        timer.invalidate()
        wait(for: [lifted], timeout: 1)
        let moved = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in (canoe.frame.minY > sailing.frame.minY) != canoeWasBelow }, object: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [moved], timeout: 5), .completed, "The drag didn't reorder the cards")
        attachScreenshot("reordered")

        // The order is kept across launches.
        app = launchDemoApp(resetSettings: false)
        XCTAssertTrue(canoe.waitForExistence(timeout: 15))
        XCTAssertNotEqual(app.buttons["sport.canoe"].frame.minY > app.buttons["sport.sailing"].frame.minY, canoeWasBelow)

        // Settings puts it back to most recent first.
        app.tabBars.buttons["Settings"].tap()
        let recent = app.buttons["settings.recentOrder"]
        scrollTo(recent, in: app)
        XCTAssertTrue(recent.waitForExistence(timeout: 10))
        recent.tap()
        XCTAssertTrue(recent.waitForNonExistence(timeout: 5))
        app.tabBars.buttons["Record"].tap()
        XCTAssertTrue(app.buttons["sport.canoe"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.buttons["sport.canoe"].frame.minY > app.buttons["sport.sailing"].frame.minY, canoeWasBelow)
    }

    /// Hold the moving card over the title. The empty part of the card should cover
    /// the lettering completely, even though it was visible before and after the drag.
    @MainActor
    func testMovingSportCardIsOpaque() throws {
        let app = launchDemoApp(extraArguments: ["-app.appearance", "dark"])
        let sup = app.buttons["sport.sup"]
        XCTAssertTrue(sup.waitForExistence(timeout: 15))
        let source = sup.frame
        let header = element("start.header", in: app).frame
        let window = app.windows.firstMatch
        let origin = window.coordinate(withNormalizedOffset: .zero)
        let from = origin.withOffset(CGVector(dx: source.midX, dy: source.midY))
        let to = origin.withOffset(CGVector(dx: source.midX, dy: header.midY))

        // Past the short SUP label, over the right half of the MadeGood title.
        let sample = CGRect(x: source.minX + 132, y: header.midY - 16, width: 24, height: 16)
        let title = try XCTUnwrap(Self.blueChannel(in: sample))
        let fill = try XCTUnwrap(Self.blueChannel(in: sample.offsetBy(dx: 0, dy: source.midY - header.midY)))
        XCTAssertTrue(title.contains { $0 > 180 })
        XCTAssertEqual(Set(fill).count, 1)
        let covered = expectation(description: "The moving card fully covers the title")
        let timer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { timer in
            let pixels = MainActor.assumeIsolated { Self.blueChannel(in: sample) }
            if let pixels, pixels.allSatisfy({ $0 == fill.first }) {
                timer.invalidate()
                covered.fulfill()
            }
        }
        from.press(forDuration: 1, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 2)
        timer.invalidate()
        wait(for: [covered], timeout: 1)
        XCTAssertLessThan(sup.frame.midY, app.buttons["sport.sailing"].frame.midY)
    }

    /// The card and the canvas are both blue in dark mode. An unmasked reorder
    /// snapshot paints a solid black strip across the row's transparent insets.
    @MainActor
    private static func edgeColors(at source: CGRect) -> [UInt8]? {
        blueChannel(in: CGRect(x: source.midX, y: source.minY - 8, width: 1, height: 16))
    }

    @MainActor
    private static func blueChannel(in rect: CGRect) -> [UInt8]? {
        let image = XCUIScreen.main.screenshot().image
        let strip = rect
            .applying(.init(scaleX: image.scale, y: image.scale)).integral
        guard
            let crop = image.cgImage?.cropping(to: strip),
            let context = CGContext(
                data: nil, width: crop.width, height: crop.height, bitsPerComponent: 8, bytesPerRow: crop.width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
            let pixels = context.data?.assumingMemoryBound(to: UInt8.self)
        else { return nil }
        context.draw(crop, in: CGRect(x: 0, y: 0, width: crop.width, height: crop.height))
        return (0..<(crop.width * crop.height)).map { pixels[$0 * 4 + 2] }
    }
}

/// The start screen's local conditions card, from canned conditions (no network).
final class PhoneWeatherUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    func testConditionsCardShowsMoodWarningAndRatings() {
        let app = launchDemoApp(extraArguments: ["-demoWeather", "stormComing"])
        let card = app.descendants(matching: .any)["weather.card"]
        XCTAssertTrue(card.waitForExistence(timeout: 15))
        XCTAssertTrue(card.label.contains("Storm on the way"), card.label)
        XCTAssertTrue(card.label.contains("Thunder likely"), card.label)
        XCTAssertTrue(card.label.contains("Sailing: Stay ashore"), card.label)
        attachScreenshot("storm coming")
    }

    func testShowLoadsConditionsWithoutAPermissionPrompt() {
        let app = launchDemoApp()
        let show = app.buttons["weather.enable"]
        XCTAssertTrue(show.waitForExistence(timeout: 15))
        show.tap()
        let card = app.descendants(matching: .any)["weather.card"]
        XCTAssertTrue(card.waitForExistence(timeout: 15))
        XCTAssertTrue(card.label.contains("Sailing:"), card.label)
    }

    /// Without a choice the card offers to turn on; Not now hides it for good.
    func testOfferCanBeDeclined() {
        let app = launchDemoApp()
        let notNow = app.buttons["weather.notNow"]
        XCTAssertTrue(notNow.waitForExistence(timeout: 15))
        XCTAssertTrue(app.buttons["weather.enable"].exists)
        attachScreenshot("weather offer")
        notNow.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.5)).tap()
        XCTAssertTrue(notNow.waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.descendants(matching: .any)["weather.card"].exists)
        app.tabBars.buttons["Settings"].tap()
        app.buttons["settings.startScreen"].tap()
        let weather = app.switches["settings.localWeather"]
        XCTAssertTrue(weather.waitForExistence(timeout: 5))
        XCTAssertEqual(weather.value as? String, "0")
        app.tabBars.buttons["Record"].tap()
        XCTAssertTrue(app.buttons["sport.sailing"].exists)
    }
}
