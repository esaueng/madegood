import XCTest

/// Where `scrollTo` looks for an element that is not loaded yet (see its `unloaded`).
enum UnloadedRow {
    /// Further down the list: not reached yet. The default.
    case below
    /// Further up the list: scrolled past, so the lazy list dropped it.
    case above
}

extension XCTestCase {
    /// Launches the app with the synthetic demo session (DemoFeed in the app), so tests
    /// need no GPS, Health or permission prompts and see the same numbers every run.
    /// Settings start from their defaults, with no man-overboard mark, unless
    /// `resetSettings` is false (a relaunch that keeps them). A `-settings.<key> <value>`
    /// argument pins that setting for the launch.
    func launchDemoApp(extraArguments: [String] = [], resetSettings: Bool = true) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments =
            ["-demoSession"] + (resetSettings ? ["-resetSettings", "-resetManOverboard"] : []) + extraArguments
        launchFresh(app)
        return app
    }

    /// Launches `app` in a new process with this test's arguments and environment. On iOS,
    /// the system can start the app on its own: after a voyage test terminates it during a leg,
    /// Core Location relaunches it in the background. XCUITest did not launch that copy, so
    /// `launch()` does not terminate it and the test ends up driving a process without its
    /// arguments (no demo mode, the real voyage library). Terminate any running copy first.
    ///
    /// The system can also start its copy in the middle of `launch()`: the end of a Live
    /// Activity that an earlier process left does it (`liveactivitiesd`, #415). The two
    /// launches then become one process, without the arguments. So check what the process was
    /// started with, and launch again only if it was started without them.
    func launchFresh(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        #if os(iOS)
            // Xcode copies the app's log to its standard error, and XCTest logs several lines
            // for every element a query reads, from the app's main thread: over 100 MB for one
            // CI shard. When xcodebuild reads it slowly, each line waits, so queries took tens
            // of seconds or timed out (#415). The simulator's own log keeps every line.
            if app.launchEnvironment["OS_ACTIVITY_DT_MODE"] == nil {
                app.launchEnvironment["OS_ACTIVITY_DT_MODE"] = "NO"
            }
        #endif
        for attempt in 1...3 {
            #if os(iOS)
                if app.state != .notRunning { terminateAndSettle(app, file: file, line: line) }
            #endif
            // On watchOS, let XCTest coordinate termination and launch with the simulator.
            app.launch()
            #if os(iOS)
                guard let started = SimulatorProcess.arguments(ofAppNamed: "MadeGood"),
                    !started.contains(app.launchArguments)
                else { return }
                // Visible in the result bundle: this was the system's launch, not the test's.
                let note = XCTAttachment(string: "Launch \(attempt) started with \(started)")
                note.name = "The system started the app without the test's arguments"
                note.lifetime = .keepAlways
                add(note)
            #else
                return
            #endif
        }
        XCTFail("The system kept starting the app without the test's arguments", file: file, line: line)
    }

    /// Terminates `app` and makes sure it stays stopped: if the system starts it again
    /// within two seconds (see `launchFresh`), terminates that copy too.
    func terminateAndSettle(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        for _ in 0..<3 {
            if app.state != .notRunning {
                app.terminate()
                XCTAssertTrue(app.wait(for: .notRunning, timeout: 10), "App still running", file: file, line: line)
            }
            let restarted = XCTNSPredicateExpectation(
                predicate: NSPredicate(
                    format: "state != %@", NSNumber(value: XCUIApplication.State.notRunning.rawValue)),
                object: app)
            if XCTWaiter().wait(for: [restarted], timeout: 2) != .completed { return }
        }
        XCTFail("The system kept starting the app", file: file, line: line)
    }

    /// An independent synthetic library for each test, preserved across that test's relaunches.
    func launchDemoHistory(extraArguments: [String] = []) -> XCUIApplication {
        launchDemoApp(
            extraArguments: ["-demoHistory", "-demoHistoryNamespace", UUID().uuidString] + extraArguments)
    }

    /// Ends an iPhone recording the way a user does: Pause, Save, then confirm.
    func endSession(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        app.buttons["control.pause"].tap()
        let save = app.buttons["control.save"]
        XCTAssertTrue(save.waitForExistence(timeout: 10), file: file, line: line)
        save.tap()
        confirmSessionSave(app, file: file, line: line)
    }

    func confirmSessionSave(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let confirm = app.alerts.buttons["End and Save"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5), file: file, line: line)
        confirm.tap()
    }

    /// After Save, the new session opens with its map and stats (the watch shows a summary
    /// instead); Back returns to the start screen.
    func leaveSavedSession(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(
            element("session.panel", in: app).waitForExistence(timeout: 30), "Save didn't open the session",
            file: file, line: line)
        app.navigationBars.firstMatch.buttons.firstMatch.tap()
    }

    /// Saves a screenshot in the test results (export with `xcrun xcresulttool`).
    func attachScreenshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// Saves an App Store screenshot, named `appstore <name>` so
    /// `scripts/app-store-screenshots` can pick it out of the test results.
    func attachAppStoreScreenshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot(), quality: .original)
        attachment.name = "appstore \(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// Any element with this accessibility identifier.
    func element(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)[identifier].firstMatch
    }

    /// Saves a screenshot and the app's element tree in the test results, kept even when
    /// the test passes, so a timeout that does not reproduce can still be diagnosed.
    func attachDiagnostics(_ name: String, app: XCUIApplication) {
        attachScreenshot("\(name) screenshot")
        let tree = XCTAttachment(string: app.debugDescription)
        tree.name = "\(name) element tree"
        tree.lifetime = .keepAlways
        add(tree)
    }

    /// Scrolls until the element is vertically inside the window and can be tapped, dragging
    /// up or down depending on where its frame is (a drag can overshoot on a small screen,
    /// like the 40 mm watch). `column` is where across the window the drags run (0...1):
    /// pass a side margin when an interactive map can sit mid-screen, or the drags pan the
    /// map instead of scrolling. `unloaded` is where the element sits while it has no frame:
    /// a lazy list (a `Form`) drops rows far off screen, so after scrolling down a long form
    /// a row near its top no longer exists until scrolled back up to.
    func scrollTo(
        _ element: XCUIElement, in app: XCUIApplication, column: CGFloat = 0.5,
        unloaded: UnloadedRow = .below, file: StaticString = #filePath, line: UInt = #line
    ) {
        let window = app.windows.firstMatch
        // An element can exist before it has a usable frame (a lazy row still off screen, or
        // a slow simulator mid-layout); asking for hittability then fails the test, so
        // check the frame first. An element taller than the window only has to overlap it.
        func frame() -> CGRect? {
            guard element.exists else { return nil }
            let frame = element.frame
            return frame.isEmpty ? nil : frame
        }
        func reachable() -> Bool {
            guard let frame = frame() else { return false }
            let bounds = window.frame
            let vertical =
                frame.height > bounds.height
                ? frame.minY < bounds.maxY && frame.maxY > bounds.minY
                : frame.minY >= bounds.minY && frame.maxY <= bounds.maxY
            return vertical && bounds.intersects(frame) && element.isHittable
        }
        // Where the drags start across the window, in turn, while a drag moves nothing: the
        // caller's column, a side margin, then the trailing gutter. Content padded 16 pt from
        // the edges (the man-overboard map, which a slow drag pans instead of scrolling the
        // page) can cover both of the first two; 8 pt from the edge is outside it.
        let columns = [column, 0.15, 1 - 8 / max(window.frame.width, 16)]
        var columnIndex = 0
        var lastFrame: CGRect?
        for _ in 0..<12 {
            if reachable() { return }
            let bounds = window.frame
            let current = frame()
            // How far the content has to move up (positive) or down (negative), in points.
            // With no frame yet, the element is further down a lazy list, or further up when
            // the caller says so.
            var shift = (unloaded == .below ? 1 : -1) * bounds.height * 0.45
            if let current {
                if current.minY < bounds.minY {
                    shift = current.minY - bounds.minY - bounds.height * 0.1
                } else if current.maxY > bounds.maxY {
                    shift = current.maxY - bounds.maxY + bounds.height * 0.1
                } else {
                    // Inside the window but covered (a toolbar, the watch's clock): move it
                    // toward the middle.
                    shift = current.midY - bounds.midY
                }
                // A drag that moved nothing may have landed on a control or a map: start the
                // next one somewhere else.
                if let lastFrame, lastFrame == current { columnIndex = (columnIndex + 1) % columns.count }
            }
            lastFrame = current
            // Short drags near the target so it does not overshoot; at most 45% of the screen.
            let distance = min(max(abs(shift) / bounds.height, 0.15), 0.45)
            // Content moves up with an upward drag in the lower part of the screen, and down
            // with a downward drag in the upper part.
            let (fromY, toY) =
                shift > 0 ? (0.6 + distance / 2, 0.6 - distance / 2) : (0.4 - distance / 2, 0.4 + distance / 2)
            // A slow drag, like a finger: the watch ignores XCUITest's quick swipes.
            let dragColumn = columns[columnIndex]
            let from = window.coordinate(withNormalizedOffset: CGVector(dx: dragColumn, dy: fromY))
            let to = window.coordinate(withNormalizedOffset: CGVector(dx: dragColumn, dy: toY))
            from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.1)
        }
        if reachable() { return }
        // Reading a missing element's identifier or description raises "No matches found",
        // which would replace this failure and skip the diagnostics.
        let name = element.exists ? element.identifier : "missing element"
        attachDiagnostics("scrollTo \(name)", app: app)
        XCTFail(
            "\(name) never became fully visible and hittable; frame \(frame().map { "\($0)" } ?? "none") in window \(window.frame)",
            file: file, line: line)
    }

    #if os(iOS)
        /// The part of the window a finger can reach content in: below the navigation bar and
        /// above the tab bar or toolbar. On iOS 26 and later the bars float over the scrolling
        /// content, so an element under one still reports itself hittable while a tap on it
        /// lands on the bar.
        func unobstructedArea(in app: XCUIApplication) -> CGRect {
            let window = app.windows.firstMatch.frame
            var top = window.minY
            var bottom = window.maxY
            let navigationBar = app.navigationBars.firstMatch
            if navigationBar.exists, !navigationBar.frame.isEmpty, navigationBar.frame.maxY < window.midY {
                top = max(top, navigationBar.frame.maxY)
            }
            for bar in [app.tabBars.firstMatch, app.toolbars.firstMatch] where bar.exists {
                let frame = bar.frame
                if !frame.isEmpty, frame.minY > window.midY { bottom = min(bottom, frame.minY) }
            }
            return CGRect(x: window.minX, y: top, width: window.width, height: max(0, bottom - top))
        }

        /// Scrolls until the whole of `element` is inside the window and clear of the bars
        /// (`unobstructedArea`), dragging by about the distance it is off rather than a fixed
        /// swipe that can overshoot it under the navigation bar. An element that does not
        /// exist yet (a lazy row below the fold) is looked for further down. `column` is where
        /// across the window the drags run, as in `scrollTo`.
        func scrollFullyIntoView(
            _ element: XCUIElement, in app: XCUIApplication, column: CGFloat = 0.5,
            file: StaticString = #filePath, line: UInt = #line
        ) {
            let window = app.windows.firstMatch
            func clear(_ area: CGRect) -> Bool {
                guard element.exists else { return false }
                let frame = element.frame
                return !frame.isEmpty && frame.minY >= area.minY && frame.maxY <= area.maxY
                    && frame.minX >= window.frame.minX && frame.maxX <= window.frame.maxX && element.isHittable
            }
            // Settings at the largest text sizes runs to several screens, and a lazy row only
            // exists once it is near the screen, so allow for many drags.
            for _ in 0..<24 {
                let area = unobstructedArea(in: app).insetBy(dx: 0, dy: 8)
                if clear(area) { return }
                // Positive: the element sits below the middle of the clear area, so drag up.
                var distance = area.height * 0.6
                if element.exists, !element.frame.isEmpty { distance = element.frame.midY - area.midY }
                distance = min(max(distance, -area.height * 0.6), area.height * 0.6)
                // A drag shorter than the scroll view's touch slop does not scroll at all.
                if abs(distance) < 30 { distance = distance < 0 ? -30 : 30 }
                let origin = window.coordinate(withNormalizedOffset: .zero)
                let x = window.frame.minX + window.frame.width * column
                let from = origin.withOffset(CGVector(dx: x, dy: area.midY + distance / 2))
                let to = origin.withOffset(CGVector(dx: x, dy: area.midY - distance / 2))
                // Slow, and held at the end, so the list does not coast past the element.
                from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.2)
            }
            XCTAssertTrue(
                clear(unobstructedArea(in: app).insetBy(dx: 0, dy: 8)),
                "\(element) never came fully into view (frame \(element.exists ? element.frame : .null), clear area \(unobstructedArea(in: app)))",
                file: file, line: line)
        }

        /// Taps a SwiftUI `Toggle` the way a finger does and waits for the tap to take effect.
        /// `toggle` is the toggle's row (`app.switches[identifier]`); the native switch inside it
        /// is scrolled fully clear of the bars and tapped on its trailing half by coordinate:
        /// on compact and older-runtime simulators, an accessibility tap on the element (or on
        /// the row's center, its label) can leave the switch unchanged. `changed` defaults to
        /// the row's value differing from before the tap; pass another check when the tap
        /// opens a confirmation instead. One retry absorbs a tap lost to a settling scroll; it is
        /// recorded as an attachment, and the change must still hold a second later.
        func tapSwitch(
            _ toggle: XCUIElement, in app: XCUIApplication, until changed: (() -> Bool)? = nil,
            file: StaticString = #filePath, line: UInt = #line
        ) {
            if !toggle.exists { scrollFullyIntoView(toggle, in: app, file: file, line: line) }
            let inner = toggle.switches.firstMatch
            let knob = inner.exists ? inner : toggle
            let before = toggle.value as? String
            let done =
                changed ?? {
                    let now = toggle.value as? String
                    return now != nil && now != before
                }
            for attempt in 0..<2 {
                scrollFullyIntoView(knob, in: app, file: file, line: line)
                let frame = knob.frame
                // The native switch is about 63 pt wide; if the runtime reports the whole row
                // instead, its switch sits at the trailing edge.
                let x = frame.width > 100 ? frame.maxX - 36 : frame.maxX - frame.width * 0.3
                app.windows.firstMatch.coordinate(withNormalizedOffset: .zero)
                    .withOffset(CGVector(dx: x, dy: frame.midY))
                    .tap()
                let deadline = Date.now.addingTimeInterval(attempt == 0 ? 3 : 8)
                while !done(), Date.now < deadline { RunLoop.current.run(until: .now.addingTimeInterval(0.25)) }
                guard done() else { continue }
                if attempt > 0 {
                    // Visible in the result bundle, so a switch that needs two taps stands out.
                    let note = XCTAttachment(string: "\(toggle) needed a second tap")
                    note.name = "Switch retried"
                    note.lifetime = .keepAlways
                    add(note)
                }
                // A lost first tap that lands late would toggle the switch back after the
                // retry; let it settle and require the change to hold.
                RunLoop.current.run(until: .now.addingTimeInterval(1))
                XCTAssertTrue(
                    done(), "\(toggle) changed, then changed back; value \(String(describing: toggle.value))",
                    file: file, line: line)
                return
            }
            XCTFail(
                "\(toggle) did not respond to a tap on its switch; value \(String(describing: toggle.value))",
                file: file, line: line)
        }

        /// Sets a SwiftUI `Toggle` to `on`, tapping it only if needed, and checks its value.
        func setSwitch(
            _ toggle: XCUIElement, on: Bool, in app: XCUIApplication,
            file: StaticString = #filePath, line: UInt = #line
        ) {
            if !toggle.exists { scrollFullyIntoView(toggle, in: app, file: file, line: line) }
            let want = on ? "1" : "0"
            if toggle.value as? String != want { tapSwitch(toggle, in: app, file: file, line: line) }
            XCTAssertEqual(toggle.value as? String, want, "\(toggle)", file: file, line: line)
        }

        /// Clears the app's location permission so a test that records positions starts from
        /// "not determined" and answers the prompt itself. Earlier tests can leave it denied:
        /// a live session's map asks for location, and when a test does not answer, XCTest's
        /// default interruption handler taps "Don't Allow". Call before `launch()`.
        func resetLocationPermission(_ app: XCUIApplication) {
            app.resetAuthorizationStatus(for: .location)
        }

        /// Answers the location prompt that a reset permission guarantees.
        func allowLocationWhileUsing(file: StaticString = #filePath, line: UInt = #line) {
            let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Allow While Using App"]
            XCTAssertTrue(allow.waitForExistence(timeout: 10), "No location prompt", file: file, line: line)
            allow.tap()
        }

        /// The recording tab can request location on launch. Answer that prompt if
        /// it interrupts navigation, or require the prompt when the leg starts.
        @MainActor
        func allowLocationWhileUsing(
            during startLeg: () -> Void, file: StaticString = #filePath, line: UInt = #line
        ) {
            var accepted = false
            let monitor = addUIInterruptionMonitor(withDescription: "Location permission") { alert in
                guard alert.label.hasSuffix("to use your location?") else { return false }
                let allow = alert.buttons["Allow While Using App"]
                guard allow.exists else { return false }
                allow.tap()
                accepted = true
                return true
            }
            defer { removeUIInterruptionMonitor(monitor) }
            startLeg()
            if !accepted { allowLocationWhileUsing(file: file, line: line) }
        }
    #endif

    /// A transient cue may expire between exists and frame. Sample it atomically and
    /// wait through a gap for the next milestone if this one is already leaving.
    @MainActor
    func settledCueFrame(_ cue: XCUIElement, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) -> CGRect {
        let window = app.windows.firstMatch.frame
        let deadline = ContinuousClock.now + .seconds(30)
        var previous: CGRect?
        repeat {
            let frame = try? cue.snapshot().frame
            if let frame, !frame.isEmpty, window.contains(frame), frame == previous { return frame }
            previous = frame
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        } while ContinuousClock.now < deadline
        XCTFail("Cue did not settle in the window", file: file, line: line)
        return .null
    }

    /// Waits until `element` has finished moving: its frame lies inside the window and is the
    /// same on two checks in a row. Use it before tapping something that slides in, like a
    /// banner. XCUITest reads an element's frame where it is drawn at that moment, and a
    /// sliver of it on screen already counts as hittable, so a tap mid-transition goes to that
    /// sliver and lands after the element has moved on: the tap is lost (#317).
    /// Return the settled frame so transient banners need no further queries after they expire.
    @discardableResult
    func waitForRest(
        _ element: XCUIElement, in app: XCUIApplication, timeout: TimeInterval = 10,
        file: StaticString = #filePath, line: UInt = #line
    ) -> CGRect {
        let window = app.windows.firstMatch.frame
        var last: CGRect?
        let atRest = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                guard element.exists else {
                    last = nil
                    return false
                }
                let frame = element.frame
                defer { last = frame }
                // An empty frame (zero or null) is "contained" by any rect, so two in a row
                // would pass without the element ever being laid out on screen.
                guard !frame.isEmpty, !window.isEmpty else { return false }
                return window.contains(frame) && frame == last
            }, object: nil)
        XCTAssertEqual(
            XCTWaiter().wait(for: [atRest], timeout: timeout), .completed,
            "\(element) never came to rest inside \(window); last frame: \(String(describing: last))",
            file: file, line: line)
        return last ?? .null
    }

    /// Waits until `predicate` holds for `element`. One slow accessibility query can use up
    /// the whole wait, and then it ends without looking at what the query found (#415). So
    /// look once more: false means the last reading was wrong too. The Watch tests keep their
    /// exact limits.
    func waitUntil(_ element: XCUIElement, _ predicate: NSPredicate, timeout: TimeInterval) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        let result = XCTWaiter().wait(for: [expectation], timeout: timeout)
        #if os(watchOS)
            return result == .completed
        #else
            return result == .completed
                || (result == .timedOut && element.exists && predicate.evaluate(with: element))
        #endif
    }

    /// Waits until the element's label equals `label`.
    func waitForLabel(_ element: XCUIElement, _ label: String, timeout: TimeInterval = 15) {
        XCTAssertTrue(
            waitUntil(element, NSPredicate(format: "label == %@", label), timeout: timeout),
            "\(element) never showed \(label); last label: \(element.exists ? element.label : "missing")")
    }

    #if os(iOS)
        /// Raises the session detail's panel over the map to full height.
        func expandSessionPanel(in app: XCUIApplication) {
            let handle = app.buttons["session.panel.handle"]
            XCTAssertTrue(handle.waitForExistence(timeout: 20))
            for _ in 0..<3 where handle.value as? String != "Full" { handle.tap() }
            XCTAssertEqual(handle.value as? String, "Full")
        }

        /// Opens one of the session detail's toolbar menus ("session.share", "session.more").
        func openSessionMenu(_ identifier: String, in app: XCUIApplication) {
            let menu = app.buttons[identifier]
            XCTAssertTrue(menu.waitForExistence(timeout: 10))
            menu.tap()
        }

        /// Scrolls a list back up until `element`, above the loaded rows, is in view. Drags run
        /// over the lower half of the window, clear of a map at the top, and start below the
        /// session panel's header, which drags the panel itself.
        func scrollUpTo(_ element: XCUIElement, in app: XCUIApplication, column: CGFloat = 0.5) {
            let window = app.windows.firstMatch
            for _ in 0..<10 where !(element.exists && element.isHittable) {
                let start = max(0.5, panelContentTop(in: app) ?? 0)
                let from = window.coordinate(withNormalizedOffset: CGVector(dx: column, dy: start))
                let to = window.coordinate(withNormalizedOffset: CGVector(dx: column, dy: min(start + 0.35, 0.92)))
                from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.1)
            }
            XCTAssertTrue(element.exists && element.isHittable, "\(element) never came into view above")
        }

        /// Where the session panel's scrolling content starts, as a share of the window's
        /// height: below its grabber and title, which drag the panel rather than scroll it.
        /// Nil when no session panel is showing.
        func panelContentTop(in app: XCUIApplication) -> CGFloat? {
            let panel = app.descendants(matching: .any)["session.panel"].firstMatch
            guard panel.exists, !panel.frame.isEmpty else { return nil }
            let window = app.windows.firstMatch.frame
            return min(0.9, (panel.frame.minY + 110 - window.minY) / max(window.height, 1))
        }

        /// Waits until History's totals count every demo session with its metrics: History
        /// publishes summaries as each recording is analyzed (#244), so "3 sessions · " alone
        /// also matches "3 sessions · 3 awaiting metrics" or a partial distance.
        @discardableResult
        func waitForAnalyzedHistory(in app: XCUIApplication, sessions: Int = 3, timeout: TimeInterval = 15) -> XCUIElement {
            let totals = element("history.totals", in: app)
            let prefix = "\(sessions)\u{00A0}\(sessions == 1 ? "session" : "sessions")\u{00A0}· "
            let predicate = NSPredicate(
                format: "label BEGINSWITH %@ AND NOT (label CONTAINS %@)", prefix, "awaiting metrics")
            XCTAssertTrue(
                waitUntil(totals, predicate, timeout: timeout),
                "History never counted \(sessions) analyzed sessions; last totals: \(totals.exists ? totals.label : "missing")")
            return totals
        }

        /// Dismisses an open menu with a tap outside it, on the window's top-left margin.
        func closeMenu(in app: XCUIApplication) {
            app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.03, dy: 0.2)).tap()
        }
    #endif

    func waitForLabelPrefix(_ element: XCUIElement, _ prefix: String, timeout: TimeInterval = 15) {
        let predicate = NSPredicate(format: "label BEGINSWITH %@", prefix)
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        XCTAssertEqual(
            XCTWaiter().wait(for: [expectation], timeout: timeout), .completed,
            "\(element) never started with \(prefix); last label: \(element.exists ? element.label : "missing")")
    }
}

extension XCUIElementSnapshot {
    @MainActor
    func firstMatch(where matches: (XCUIElementSnapshot) -> Bool) -> XCUIElementSnapshot? {
        if matches(self) { return self }
        for child in children {
            if let result = child.firstMatch(where: matches) { return result }
        }
        return nil
    }
}

#if os(watchOS)
    extension XCTestCase {
        /// A single existence query can outlast a five-second cue on a slow runner.
        /// Detect it and sample its bounds in the same pass, retaining the settled page.
        @MainActor
        func watchBanner(
            _ identifier: String, in app: XCUIApplication, window: CGRect, timeout: Duration,
            file: StaticString = #filePath, line: UInt = #line
        ) throws -> (screen: XCUIElementSnapshot, banner: XCUIElementSnapshot) {
            let deadline = ContinuousClock.now + timeout
            var previous: CGRect?
            repeat {
                if let screen = try? app.snapshot(),
                    let banner = screen.firstMatch(where: { $0.identifier == identifier }),
                    !banner.frame.isEmpty, window.contains(banner.frame)
                {
                    if banner.frame == previous { return (screen, banner) }
                    // Request confirmation immediately while the short cue is visible.
                    previous = banner.frame
                } else {
                    previous = nil
                    RunLoop.current.run(until: .now.addingTimeInterval(0.25))
                }
            } while ContinuousClock.now < deadline
            XCTFail("No settled \(identifier) inside \(window)", file: file, line: line)
            throw CancellationError()
        }
    }
#endif

#if os(iOS)
    /// Reads how a process in this simulator was started, which XCUITest does not tell.
    enum SimulatorProcess {
        /// The arguments after the executable's path of the running app `name`, or nil when it
        /// is not running or can't be read (as on a device).
        static func arguments(ofAppNamed name: String) -> [String]? {
            // Other simulators on the same Mac can run the app too: only this one's.
            guard let device = ProcessInfo.processInfo.environment["SIMULATOR_UDID"] else { return nil }
            for pid in processIDs() {
                guard let (path, arguments) = commandLine(of: pid) else { continue }
                if path.contains("/\(device)/"), path.hasSuffix("/\(name).app/\(name)") { return arguments }
            }
            return nil
        }

        /// This user's process IDs, the newest process first.
        private static func processIDs() -> [pid_t] {
            var query = [CTL_KERN, KERN_PROC, KERN_PROC_UID, Int32(getuid())]
            var size = 0
            guard sysctl(&query, 4, nil, &size, nil, 0) == 0 else { return [] }
            // Room for processes that start between the two calls.
            var processes = [kinfo_proc](repeating: kinfo_proc(), count: size / MemoryLayout<kinfo_proc>.stride + 64)
            size = processes.count * MemoryLayout<kinfo_proc>.stride
            guard sysctl(&query, 4, &processes, &size, nil, 0) == 0 else { return [] }
            return processes.prefix(size / MemoryLayout<kinfo_proc>.stride)
                .sorted { $0.kp_proc.p_starttime.tv_sec > $1.kp_proc.p_starttime.tv_sec }
                .map(\.kp_proc.p_pid)
        }

        /// The executable's path and the arguments after it. KERN_PROCARGS2 is the argument
        /// count, the path, padding zeros, then each argument ended by a zero.
        private static func commandLine(of pid: pid_t) -> (path: String, arguments: [String])? {
            var query = [CTL_KERN, KERN_PROCARGS2, pid]
            var size = 0
            guard sysctl(&query, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
            var bytes = [UInt8](repeating: 0, count: size)
            guard sysctl(&query, 3, &bytes, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
            let count = bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
            var rest = bytes[MemoryLayout<Int32>.size..<size]
            func next() -> String {
                let text = String(decoding: rest.prefix { $0 != 0 }, as: UTF8.self)
                rest = rest.drop { $0 != 0 }.dropFirst()
                return text
            }
            let path = next()
            rest = rest.drop { $0 == 0 }
            return (path, (0..<max(Int(count), 0)).map { _ in next() }.dropFirst().map { $0 })
        }
    }
#endif
