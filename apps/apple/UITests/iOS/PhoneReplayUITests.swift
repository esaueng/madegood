import XCTest

final class PhoneReplayUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testChartAndMapShareTheReplayCursor() {
        let app = launchDemoHistory()
        app.tabBars.buttons["History"].tap()
        let rows = app.buttons.matching(identifier: "session.row")
        let sailing = rows.containing(.staticText, identifier: "Sailing")
            .containing(.staticText, identifier: "48:00").firstMatch
        // Wait for the seeded library before looking beyond the first lazy list rows.
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 30))
        scrollTo(sailing, in: app)
        XCTAssertTrue(sailing.exists)
        sailing.tap()

        let chart = app.otherElements["chart.speed"].firstMatch
        let elapsed = app.staticTexts["stat.Elapsed"]
        let speed = app.staticTexts["stat.GPS speed"]
        let distance = app.staticTexts["stat.Route distance"]
        let marker = element("replay.position", in: app)
        let map = element("replay.map", in: app)
        XCTAssertTrue(chart.waitForExistence(timeout: 10))
        // Completed totals show once, in the summary; the replay readings wait for Play or a
        // scrub instead of showing zeros beside them (touch review 08).
        XCTAssertTrue(element("session.summary.distance", in: app).waitForExistence(timeout: 10))
        let total = app.staticTexts["stat.Total time"]
        XCTAssertTrue(total.waitForExistence(timeout: 10))
        XCTAssertTrue(total.isHittable)
        XCTAssertEqual(total.label, "48:00")
        XCTAssertLessThanOrEqual(total.frame.maxY, chart.frame.minY)
        attachScreenshot("completed totals")
        XCTAssertFalse(app.staticTexts["stat.Distance"].exists)
        XCTAssertFalse(app.staticTexts["stat.Moving time"].exists)
        XCTAssertFalse(app.staticTexts["stat.Average"].exists)
        XCTAssertFalse(elapsed.exists)
        // VoiceOver still reads the cursor from the chart before any scrub.
        let initialReading = (chart.value as? String) ?? ""
        XCTAssertTrue(initialReading.hasPrefix("0:00 elapsed, GPS speed "), initialReading)
        let initialTime = "0:00"
        let initialSpeed = Self.reading(initialReading, between: ", GPS speed ", and: ", route distance ")
        let initialDistance = Self.reading(initialReading, between: ", route distance ", and: nil)
        XCTAssertTrue(marker.waitForExistence(timeout: 10))
        let startFrame = marker.frame
        let startMapFrame = map.frame
        XCTAssertGreaterThan(startMapFrame.width, 0)
        XCTAssertGreaterThan(startMapFrame.height, 0)
        // Scrubbing can scroll the list. Preserve the fix's position within the
        // map, so the tap follows the map instead of reusing a screen coordinate.
        let startOffset = CGVector(
            dx: (startFrame.midX - startMapFrame.minX) / startMapFrame.width,
            dy: (startFrame.midY - startMapFrame.minY) / startMapFrame.height)

        let leading = CGVector(dx: 0.1, dy: 0.4)
        let trailing = CGVector(dx: 0.75, dy: 0.4)
        XCTAssertGreaterThan(chart.frame.width, 0)
        let idleChart = chart.frame
        chart.coordinate(withNormalizedOffset: leading).tap()
        XCTAssertTrue(elapsed.waitForExistence(timeout: 5))
        XCTAssertEqual(chart.frame.minY, idleChart.minY, accuracy: 2, "first tap moved the chart")
        let tappedTime = elapsed.label
        XCTAssertNotEqual(tappedTime, initialTime)
        XCTAssertEqual(marker.value as? String, tappedTime)

        // XCTest resolves the drag endpoints repeatedly. Measure the chart once
        // and anchor the horizontal scrub to the window to avoid those chart queries.
        let window = app.windows.firstMatch
        let windowFrame = window.frame
        let windowOrigin = window.coordinate(withNormalizedOffset: .zero)
        let scrubFrame = chart.frame
        func scrubPoint(_ offset: CGVector) -> XCUICoordinate {
            windowOrigin.withOffset(CGVector(
                dx: scrubFrame.minX - windowFrame.minX + scrubFrame.width * offset.dx,
                dy: scrubFrame.minY - windowFrame.minY + scrubFrame.height * offset.dy))
        }
        scrubPoint(leading).press(forDuration: 0.05, thenDragTo: scrubPoint(trailing))
        let scrubbedTime = elapsed.label
        XCTAssertNotEqual(scrubbedTime, tappedTime)
        XCTAssertNotEqual(speed.label, initialSpeed)
        XCTAssertNotEqual(distance.label, initialDistance)
        XCTAssertTrue((chart.value as? String)?.contains("\(scrubbedTime) elapsed") == true)
        XCTAssertEqual(marker.value as? String, elapsed.label)
        XCTAssertNotEqual(marker.frame, startFrame)

        map.coordinate(withNormalizedOffset: startOffset).tap()
        XCTAssertNotEqual(elapsed.label, scrubbedTime)
        XCTAssertTrue(elapsed.label.hasPrefix("0:"), "Route tap should return to the start of the sailing route")
        XCTAssertEqual(marker.value as? String, elapsed.label)

        // A vertical drag starting inside the plot still scrolls the detail list.
        let beforeScroll = chart.frame.minY
        let scrollStart = chart.coordinate(withNormalizedOffset: trailing)
        // Stop before lifting so inertia cannot fling the list out of the accessibility tree.
        scrollStart.press(
            forDuration: 0.05, thenDragTo: scrollStart.withOffset(CGVector(dx: 0, dy: -260)),
            withVelocity: .slow, thenHoldForDuration: 0.25)
        XCTAssertTrue(
            !chart.exists || chart.frame.minY < beforeScroll - 100, "the drag on the plot didn't scroll the list")
    }

    private static func reading(_ value: String, between start: String, and end: String?) -> String {
        guard let lower = value.range(of: start)?.upperBound else { return "" }
        let upper = end.flatMap { value.range(of: $0, range: lower..<value.endIndex)?.lowerBound } ?? value.endIndex
        return String(value[lower..<upper])
    }

    /// The panel over the map rests at three heights: a tap on its header steps up, from
    /// full a tap drops to the replay height, and a drag on the header moves it.
    @MainActor
    func testSessionPanelRestsAtThreeHeights() {
        let app = launchDemoHistory(extraArguments: ["-demoOmitMapKit"])
        app.tabBars.buttons["History"].tap()
        let sailing = app.buttons.matching(identifier: "session.row")
            .containing(.staticText, identifier: "Sailing").firstMatch
        XCTAssertTrue(sailing.waitForExistence(timeout: 15))
        sailing.tap()

        let handle = app.buttons["session.panel.handle"]
        let panel = element("session.panel", in: app)
        XCTAssertTrue(handle.waitForExistence(timeout: 20))
        XCTAssertEqual(handle.value as? String, "Half")
        let half = panel.frame.minY
        XCTAssertTrue(element("replay.map", in: app).exists)

        handle.tap()
        waitForValue(handle, "Full")
        XCTAssertLessThan(panel.frame.minY, half - 50)

        handle.tap()
        waitForValue(handle, "Replay")
        XCTAssertGreaterThan(panel.frame.minY, half + 50)
        // The replay controls stay in reach at the lowest height, and the totals follow them.
        XCTAssertTrue(app.buttons["replay.playPause"].isHittable)
        let summary = element("session.summary.distance", in: app)
        let chart = element("chart.speed", in: app)
        scrollTo(chart, in: app, column: 0.025)
        XCTAssertTrue(chart.isHittable)
        // On short phones the next section is still unloaded. Bring its leading edge
        // into the list without flinging the chart out of the accessibility tree.
        for _ in 0..<3 where !summary.exists {
            let from = app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: 0.84))
            from.press(
                forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: 0, dy: -72)),
                withVelocity: .slow, thenHoldForDuration: 0.25)
        }
        XCTAssertTrue(summary.exists)
        XCTAssertGreaterThan(summary.frame.minY, chart.frame.minY)
        // Short drags low in the panel: its header, just above, would drag the panel itself.
        let window = app.windows.firstMatch
        for _ in 0..<6 where !(summary.isHittable && summary.frame.maxY <= window.frame.maxY) {
            let from = window.coordinate(withNormalizedOffset: CGVector(dx: 0.025, dy: 0.93))
            from.press(
                forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: 0, dy: -90)),
                withVelocity: .slow, thenHoldForDuration: 0.25)
        }
        XCTAssertTrue(summary.isHittable)
        XCTAssertEqual(handle.value as? String, "Replay")

        // Drag the header up past the middle height and let go: it settles at full.
        let start = handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 4))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -420)))
        waitForValue(handle, "Full")
    }

    private func waitForValue(_ element: XCUIElement, _ value: String) {
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", value), object: element)
        XCTAssertEqual(XCTWaiter().wait(for: [expectation], timeout: 5), .completed, "\(element.value ?? "nil")")
    }

    @MainActor
    func testHeartRateZonesRefreshAfterEditingSettings() {
        let app = launchDemoHistory()
        let history = app.tabBars.buttons["History"]
        history.tap()
        let sailing = app.buttons.matching(identifier: "session.row")
            .containing(.staticText, identifier: "Sailing").firstMatch
        XCTAssertTrue(sailing.waitForExistence(timeout: 15))
        sailing.tap()

        let maximum = app.staticTexts["session.heartRateZones.maximum"]
        scrollTo(maximum, in: app, column: 0.08)
        XCTAssertTrue(maximum.label.contains("190 bpm"))

        // The session hides the tab bar: back to the list first.
        app.navigationBars.buttons.firstMatch.tap()
        app.tabBars.buttons["Settings"].tap()
        let zones = app.buttons["Heart Rate Zones"]
        scrollTo(zones, in: app)
        zones.tap()
        let stepper = app.steppers["settings.heartRateZones.maximum"]
        XCTAssertTrue(stepper.waitForExistence(timeout: 5))
        stepper.buttons["settings.heartRateZones.maximum-Increment"].tap()

        history.tap()
        XCTAssertTrue(sailing.waitForExistence(timeout: 15))
        sailing.tap()
        scrollTo(maximum, in: app, column: 0.08)
        let updated = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label CONTAINS %@", "191 bpm"), object: maximum)
        XCTAssertEqual(XCTWaiter().wait(for: [updated], timeout: 15), .completed)
    }

    @MainActor
    func testSelectWindowsAndSaveAndRestoreTrim() {
        let app = launchDemoHistory(extraArguments: ["-demoOmitMapKit"])
        app.tabBars.buttons["History"].tap()
        let sailingRows = app.buttons.matching(identifier: "session.row")
            .containing(.staticText, identifier: "Sailing")
        let sailing = sailingRows.containing(.staticText, identifier: "48:00").firstMatch
        let trimmedSailing = sailingRows.containing(.staticText, identifier: "Trimmed").firstMatch
        XCTAssertTrue(sailing.waitForExistence(timeout: 15))
        let totals = waitForAnalyzedHistory(in: app)
        let originalTotals = totals.label
        scrollTo(sailing, in: app)
        sailing.tap()

        let interval = app.staticTexts["replay.range"]
        let elapsed = app.staticTexts["stat.Elapsed"]
        let chart = element("chart.speed", in: app)
        let duration = app.staticTexts["stat.Total time"]

        for (title, seconds) in [("Max 2 s", 2.0), ("Max 10 s", 10.0)] {
            let tile = app.buttons["replay.\(title)"]
            // The peaks lead the panel, above the replay that a selected window scrolls to.
            if !(tile.exists && tile.isHittable) { scrollUpTo(tile, in: app, column: Self.trimMargin) }
            XCTAssertTrue(tile.label.hasSuffix(" kn"))
            tile.tap()
            XCTAssertTrue(interval.waitForExistence(timeout: 5))
            let label = interval.label
            XCTAssertTrue(label.hasPrefix("\(title) · "))
            let bounds = String(label.dropFirst(title.count + 3)).components(separatedBy: " to ")
            XCTAssertEqual(bounds.count, 2)
            XCTAssertEqual(elapsed.label, bounds[0])
            XCTAssertEqual(secondsInTime(bounds[1]) - secondsInTime(bounds[0]), seconds, accuracy: 0.001)
            scrollTo(chart, in: app)
            chart.coordinate(withNormalizedOffset: CGVector(dx: 0.03, dy: 0.4)).tap()
            XCTAssertFalse(interval.exists)
        }

        let play = app.buttons["replay.playPause"]
        XCTAssertTrue(play.isHittable)
        let beforePlaying = elapsed.label
        play.tap()
        waitForLabel(play, "Pause")
        let advanced = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label != %@", beforePlaying), object: elapsed)
        XCTAssertEqual(XCTWaiter.wait(for: [advanced], timeout: 10), .completed)
        play.tap()
        waitForLabel(play, "Play")
        XCTAssertGreaterThan(secondsInTime(elapsed.label), secondsInTime(beforePlaying))

        let lap = app.buttons["replay.lap.1"]
        scrollTo(lap, in: app)
        lap.tap()
        waitForLabel(interval, "Lap 1 · 0:00 to 24:00")
        XCTAssertEqual(elapsed.label, "0:00")

        let trim = app.buttons["session.trim"]
        openSessionMenu("session.more", in: app)
        trim.tap()
        let start = app.sliders["trim.start"]
        let end = app.sliders["trim.end"]
        XCTAssertTrue(start.waitForExistence(timeout: 5))
        start.adjust(toNormalizedSliderPosition: 0.25)
        end.adjust(toNormalizedSliderPosition: 0.65)
        let save = app.buttons["trim.save"]
        let previewReady = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "enabled == true"), object: save)
        XCTAssertEqual(XCTWaiter().wait(for: [previewReady], timeout: 10), .completed)
        save.tap()
        XCTAssertTrue(app.navigationBars["Sailing"].waitForExistence(timeout: 5))
        // Saving can leave the list at the selected lap. The summary is above it,
        // and a downward drag from the upper third of the window only pans the map.
        let list = element("session.panel", in: app).collectionViews.firstMatch
        XCTAssertTrue(list.waitForExistence(timeout: 10))
        for _ in 0..<10 {
            if duration.exists, list.frame.contains(duration.frame), duration.isHittable { break }
            let from = list.coordinate(withNormalizedOffset: CGVector(dx: Self.trimMargin, dy: 0.2))
            let to = list.coordinate(withNormalizedOffset: CGVector(dx: Self.trimMargin, dy: 0.75))
            from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.1)
        }
        XCTAssertTrue(duration.isHittable)
        XCTAssertTrue(list.frame.contains(duration.frame))
        let trimmedDuration = duration.label
        XCTAssertGreaterThan(secondsInTime(trimmedDuration), 0)
        XCTAssertLessThan(secondsInTime(trimmedDuration), 2_880)

        app.navigationBars.buttons["History"].tap()
        XCTAssertTrue(trimmedSailing.waitForExistence(timeout: 5))
        XCTAssertNotEqual(totals.label, originalTotals)

        // Relaunch with the same synthetic raw recording to exercise the saved sidecar.
        app.terminate()
        launchFresh(app)
        app.tabBars.buttons["History"].tap()
        XCTAssertTrue(trimmedSailing.waitForExistence(timeout: 15))
        scrollTo(trimmedSailing, in: app)
        trimmedSailing.tap()
        scrollTo(duration, in: app)
        XCTAssertEqual(duration.label, trimmedDuration)

        openSessionMenu("session.more", in: app)
        trim.tap()
        let restore = app.buttons["trim.restore"]
        scrollTo(restore, in: app)
        restore.tap()
        // The ⋯ menu offers a fresh trim again.
        XCTAssertTrue(app.navigationBars["Sailing"].waitForExistence(timeout: 5))
        openSessionMenu("session.more", in: app)
        waitForLabel(trim, "Trim Session")
        closeMenu(in: app)
        app.navigationBars.buttons["History"].tap()
        waitForLabel(totals, originalTotals)
        XCTAssertFalse(trimmedSailing.exists)
        scrollTo(sailing, in: app)
        sailing.tap()
        scrollTo(duration, in: app)
        XCTAssertEqual(duration.label, "48:00")
    }

    /// Drags in the trim sheet run down the list's side margin: once a cut is added, the
    /// replay map sits mid-screen and drags that start on it pan the map, not the form.
    private static let trimMargin: CGFloat = 0.025

    @MainActor
    func testRemoveMiddleSegmentAndRestoreOriginal() {
        let app = launchDemoHistory(extraArguments: ["-demoOmitMapKit"])
        app.tabBars.buttons["History"].tap()
        let sailingRows = app.buttons.matching(identifier: "session.row").containing(.staticText, identifier: "Sailing")
        let sailing = sailingRows.containing(.staticText, identifier: "48:00").firstMatch
        let trimmedSailing = sailingRows.containing(.staticText, identifier: "Trimmed").firstMatch
        XCTAssertTrue(sailing.waitForExistence(timeout: 15))
        scrollTo(sailing, in: app)
        sailing.tap()

        let trim = app.buttons["session.trim"]
        openSessionMenu("session.more", in: app)
        trim.tap()
        let addCut = app.buttons["trim.addCut"]
        scrollTo(addCut, in: app, column: Self.trimMargin)
        addCut.tap()
        XCTAssertTrue(app.sliders["trim.cut.0.start"].waitForExistence(timeout: 5))
        // The second cut row can land below the visible part of the lazy list.
        scrollTo(app.sliders["trim.cut.0.end"], in: app, column: Self.trimMargin)

        // The original → kept card sits at the top of the controls, under the map.
        let comparison = element("trim.preview", in: app)
        scrollUpTo(comparison, in: app, column: Self.trimMargin)
        let cutApplied = XCTNSPredicateExpectation(
            predicate: NSPredicate(
                format: "label CONTAINS %@ AND NOT (label CONTAINS %@)", "Total time: original 48:00, kept ",
                "kept 48:00"),
            object: comparison)
        XCTAssertEqual(XCTWaiter().wait(for: [cutApplied], timeout: 10), .completed, comparison.label)
        let save = app.buttons["trim.save"]
        let previewReady = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "enabled == true"), object: save)
        XCTAssertEqual(XCTWaiter().wait(for: [previewReady], timeout: 10), .completed)
        save.tap()

        XCTAssertTrue(app.navigationBars["Sailing"].waitForExistence(timeout: 5))
        app.terminate()
        launchFresh(app)
        app.tabBars.buttons["History"].tap()
        XCTAssertTrue(trimmedSailing.waitForExistence(timeout: 15))
        scrollTo(trimmedSailing, in: app)
        trimmedSailing.tap()
        // The interval appears at the top once the saved trim loads.
        let cut = element("replay.removedInterval", in: app)
        XCTAssertTrue(cut.waitForExistence(timeout: 10))
        let duration = app.staticTexts["stat.Total time"]
        scrollTo(duration, in: app)
        XCTAssertEqual(duration.label, "32:00")

        openSessionMenu("session.more", in: app)
        trim.tap()
        XCTAssertTrue(app.sliders["trim.cut.0.start"].waitForExistence(timeout: 5))
        let restore = app.buttons["trim.restore"]
        scrollTo(restore, in: app, column: Self.trimMargin)
        restore.tap()
        XCTAssertTrue(app.navigationBars["Sailing"].waitForExistence(timeout: 5))
        app.navigationBars.buttons["History"].tap()
        XCTAssertTrue(sailing.waitForExistence(timeout: 10))
        XCTAssertFalse(trimmedSailing.exists)
        scrollTo(sailing, in: app)
        sailing.tap()
        scrollTo(duration, in: app)
        XCTAssertEqual(duration.label, "48:00")
    }

    private func secondsInTime(_ label: String) -> Double {
        label.split(separator: ":").compactMap { Double($0) }.reduce(0) { $0 * 60 + $1 }
    }
}
