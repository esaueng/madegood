import XCTest

/// The Appearance picker in Settings: the choice applies straight away and survives a
/// relaunch. The screen's brightness is sampled to check the style really changed.
final class PhoneAppearanceUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    func testAppearanceChoiceAppliesAndPersists() {
        // Start from the style the simulator isn't using, so each step is a real change.
        var app = launchDemoApp(extraArguments: [])
        var picker = openAppearance(app)
        let systemIsDark = isDark(app)

        let opposite = systemIsDark ? "Light" : "Dark"
        picker.buttons[opposite].tap()
        XCTAssertTrue(picker.buttons[opposite].isSelected)
        expectDark(!systemIsDark, app)
        attachScreenshot("settings \(opposite.lowercased())")

        app.terminate()
        app = launchDemoApp(resetSettings: false)
        picker = openAppearance(app)
        XCTAssertTrue(picker.buttons[opposite].isSelected)
        expectDark(!systemIsDark, app)

        picker.buttons["System"].tap()
        XCTAssertTrue(picker.buttons["System"].isSelected)
        expectDark(systemIsDark, app)
        attachScreenshot("settings system")
    }

    /// `-resetSettings` clears a saved choice, so one test's Dark can't leak into the next.
    func testResetSettingsClearsAppearance() {
        var app = launchDemoApp()
        var picker = openAppearance(app)
        let systemIsDark = isDark(app)
        let opposite = systemIsDark ? "Light" : "Dark"
        picker.buttons[opposite].tap()
        expectDark(!systemIsDark, app)

        app.terminate()
        app = launchDemoApp()
        picker = openAppearance(app)
        XCTAssertTrue(picker.buttons["System"].isSelected)
        expectDark(systemIsDark, app)
    }

    private func openAppearance(_ app: XCUIApplication) -> XCUIElement {
        XCTAssertTrue(app.tabBars.buttons["Settings"].waitForExistence(timeout: 15))
        app.tabBars.buttons["Settings"].tap()
        let picker = app.segmentedControls["settings.appearance"]
        for _ in 0..<4 where !picker.waitForExistence(timeout: 2) { app.swipeUp() }
        XCTAssertTrue(picker.exists)
        return picker
    }

    private func expectDark(_ dark: Bool, _ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(3)
        while isDark(app) != dark, Date() < deadline { usleep(200_000) }
        XCTAssertEqual(isDark(app), dark, "expected a \(dark ? "dark" : "light") screen", file: file, line: line)
    }

    /// Whether the screen background, just below the status bar, is dark.
    private func isDark(_ app: XCUIApplication) -> Bool {
        guard let image = app.screenshot().image.cgImage else { return false }
        let x = 8
        let y = image.height / 12
        var pixel = [UInt8](repeating: 0, count: 4)
        guard let context = CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return false }
        context.draw(image, in: CGRect(x: -x, y: -(image.height - 1 - y), width: image.width, height: image.height))
        let brightness = (Int(pixel[0]) + Int(pixel[1]) + Int(pixel[2])) / 3
        return brightness < 128
    }
}

final class PhoneStartHeaderUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    func testHeaderGalleryLight() { checkGallery("light") }
    func testHeaderGalleryDark() { checkGallery("dark") }

    private func checkGallery(_ appearance: String) {
        let app = launchDemoHistory(extraArguments: ["-app.appearance", appearance])
        XCTAssertTrue(app.tabBars.buttons["Settings"].waitForExistence(timeout: 15))
        app.tabBars.buttons["Settings"].tap()
        let editor = app.buttons["settings.startScreen"]
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        // The layout and whether weather is on are two choices, named apart (touch review 07).
        XCTAssertTrue(editor.label.contains("Horizon · Weather off"), editor.label)
        attachScreenshot(appearance + " overview")
        editor.tap()
        let weather = app.switches["settings.localWeather"]
        XCTAssertTrue(weather.waitForExistence(timeout: 10))
        let initial = element("settings.preview.horizon", in: app)
        XCTAssertTrue(initial.waitForExistence(timeout: 5))
        XCTAssertLessThanOrEqual(initial.frame.maxY, app.tabBars.firstMatch.frame.minY)
        XCTAssertTrue(app.navigationBars.buttons.firstMatch.isHittable)
        // The Apple Weather disclosure stays attached to the switch that grants access.
        let switchDisclosure = element("settings.weatherDisclosure", in: app)
        XCTAssertTrue(switchDisclosure.exists)
        XCTAssertTrue(switchDisclosure.label.contains("Apple Weather"), switchDisclosure.label)
        XCTAssertLessThanOrEqual(weather.frame.maxY, switchDisclosure.frame.minY)
        XCTAssertLessThan(switchDisclosure.frame.minY - weather.frame.maxY, 20)
        for style in ["horizon", "wind", "lastOuting", "minimal"] {
            let button = app.buttons["settings.header." + style]
            XCTAssertTrue(button.isHittable)
            button.tap()
            let preview = element("settings.preview." + style, in: app)
            XCTAssertTrue(preview.waitForExistence(timeout: 5))
            XCTAssertEqual(preview.label, style == "lastOuting" ? "Last Outing preview" : "Sample " + button.label + " header")
            XCTAssertTrue(button.isSelected)
            XCTAssertEqual(weather.value as? String, "0")
            XCTAssertLessThanOrEqual(button.frame.maxY, preview.frame.minY)
            XCTAssertGreaterThanOrEqual(button.frame.height, 44)
            XCTAssertGreaterThanOrEqual(button.frame.width, 44)
            // The sample sits right below its choices, before any weather control, so Last
            // Outing's preview never follows a weather notice.
            XCTAssertLessThanOrEqual(preview.frame.maxY, weather.frame.minY)
            XCTAssertLessThanOrEqual(weather.frame.maxY, app.tabBars.firstMatch.frame.minY)
            let offline = style == "lastOuting"
            let hint = offline ? "Last Outing works without location" : "Turn on to show " + button.label + " on Record"
            XCTAssertTrue(weather.label.contains(hint), weather.label)
            XCTAssertEqual(button.value as? String, offline ? "On Record" : "Saved. Turn on Local Conditions to show on Record.")
            if style == "horizon" {
                let center = CGVector(dx: preview.frame.midX, dy: preview.frame.midY)
                app.coordinate(withNormalizedOffset: .zero).withOffset(center).press(forDuration: 0.8)
                XCTAssertFalse(app.buttons["Hide Conditions"].exists)
                XCTAssertFalse(app.buttons["Refresh"].exists)
            }
            if style == "minimal" {
                XCTAssertLessThan(preview.frame.height, 80, "The calm-weather strip should fit in one row")
            }
            XCTAssertLessThanOrEqual(preview.frame.maxY, app.tabBars.firstMatch.frame.minY)
            attachScreenshot(appearance + " " + style)
            if !offline {
                let samples = app.segmentedControls["settings.sampleWeather"]
                XCTAssertLessThanOrEqual(preview.frame.maxY, samples.frame.minY)
                XCTAssertLessThanOrEqual(samples.frame.maxY, weather.frame.minY)
                samples.buttons["Warning"].tap()
                XCTAssertTrue((preview.value as? String)?.contains("Sample weather warning") == true)
                XCTAssertEqual(weather.value as? String, "0")
                attachScreenshot(appearance + " " + style + " warning")
                samples.buttons["Breeze"].tap()
            }
        }
        app.tabBars.buttons["Record"].tap()
        XCTAssertTrue(element("weather.offer", in: app).waitForExistence(timeout: 5))
        let disclosure = element("weather.locationDisclosure", in: app)
        XCTAssertEqual(app.buttons["weather.enable"].label, "Show Weather")
        XCTAssertEqual(app.buttons["weather.enable"].value as? String, "Minimal on Record")
        XCTAssertTrue(disclosure.label.contains("Apple Weather"))
        XCTAssertTrue(disclosure.label.contains("~11 km"))
        XCTAssertTrue(disclosure.label.contains("Not a marine forecast"))
        XCTAssertLessThanOrEqual(disclosure.frame.maxY, app.buttons["weather.enable"].frame.minY)
        scrollFullyIntoView(element("weather.offer", in: app), in: app)
        attachScreenshot(appearance + " offer")
        app.tabBars.buttons["Settings"].tap()
        scrollFullyIntoView(weather, in: app)
        setSwitch(weather, on: true, in: app)
        XCTAssertTrue(weather.label.contains("Minimal on Record"), weather.label)
        let minimal = app.buttons["settings.header.minimal"]
        XCTAssertEqual(minimal.value as? String, "On Record")
        attachScreenshot(appearance + " enabled")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(element("settings.preview.minimal", in: app).waitForNonExistence(timeout: 5))
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        XCTAssertTrue(editor.label.contains("Minimal · Weather on"), editor.label)
        attachScreenshot(appearance + " updated overview")
        editor.tap()
        XCTAssertTrue(minimal.waitForExistence(timeout: 5))
        XCTAssertTrue(minimal.isSelected)
        XCTAssertTrue(element("settings.preview.minimal", in: app).waitForExistence(timeout: 5))
        XCTAssertEqual(weather.value as? String, "1")
        app.tabBars.buttons["Record"].tap()
        waitForStyle("Minimal", in: app)
        attachScreenshot(appearance + " minimal on Record")
        app.tabBars.buttons["Settings"].tap()
        setSwitch(weather, on: false, in: app)
        XCTAssertTrue(minimal.isSelected)
        XCTAssertEqual(minimal.value as? String, "Saved. Turn on Local Conditions to show on Record.")
        XCTAssertTrue(weather.label.contains("Turn on to show Minimal on Record"), weather.label)
        app.tabBars.buttons["Record"].tap()
        XCTAssertTrue(element("start.header", in: app).waitForExistence(timeout: 5))
        XCTAssertFalse(element("weather.card", in: app).exists)
        app.tabBars.buttons["Settings"].tap()
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        XCTAssertTrue(editor.label.contains("Minimal · Weather off"), editor.label)
        attachScreenshot(appearance + " minimal off overview")
        scrollTo(element("settings.manOverboardFooter", in: app), in: app)
        attachScreenshot(appearance + " safety")
        // Without account sync, storage is one row in Your Data, not an Account card.
        let storage = element("sessionSync.unavailable", in: app)
        scrollFullyIntoView(storage, in: app)
        XCTAssertTrue(storage.label.contains("Storage"), storage.label)
        XCTAssertTrue(storage.label.contains("On this iPhone"), storage.label)
        XCTAssertFalse(storage.label.contains("without account sync"), storage.label)
        let exportAll = app.buttons["settings.exportAll"]
        XCTAssertTrue(exportAll.exists)
        XCTAssertLessThanOrEqual(storage.frame.maxY, exportAll.frame.minY)
        scrollTo(element("settings.privacyPolicy", in: app), in: app)
        attachScreenshot(appearance + " data")
    }

    func testHeaderMenuPersistsAndSettingsUpdatesRecord() {
        let args = ["-demoWeather", "stormComing"]
        var app = launchDemoApp(extraArguments: args)
        let card = element("weather.card", in: app)
        XCTAssertTrue(card.waitForExistence(timeout: 15))
        XCTAssertEqual(card.value as? String, "Horizon")
        attachScreenshot("horizon header")
        card.press(forDuration: 1)
        XCTAssertTrue(app.buttons["Wind"].waitForExistence(timeout: 5))
        app.buttons["Wind"].tap()
        waitForStyle("Wind", in: app)
        attachScreenshot("wind header")

        app.terminate()
        app = launchDemoApp(extraArguments: args, resetSettings: false)
        waitForStyle("Wind", in: app)
        app.tabBars.buttons["Settings"].tap()
        app.buttons["settings.startScreen"].tap()
        let minimal = app.buttons["settings.header.minimal"]
        XCTAssertTrue(minimal.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["settings.header.wind"].isSelected)
        minimal.tap()
        XCTAssertTrue(element("settings.preview.minimal", in: app).waitForExistence(timeout: 5))
        app.tabBars.buttons["Record"].tap()
        waitForStyle("Minimal", in: app)
        XCTAssertTrue(element("weather.card", in: app).label.contains("Thunder likely"))
        attachScreenshot("minimal header with warning")
    }

    func testLastOutingOpensHistoryWithoutEnablingWeather() {
        let app = launchDemoHistory()
        let title = element("start.header", in: app)
        XCTAssertTrue(title.waitForExistence(timeout: 15))
        title.press(forDuration: 1)
        XCTAssertTrue(app.buttons["Last Outing"].waitForExistence(timeout: 5))
        app.buttons["Last Outing"].tap()
        let outing = app.buttons["start.lastOuting"]
        XCTAssertTrue(outing.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["weather.enable"].exists)
        attachScreenshot("last outing header")
        // Record exposes the List row, including its 4 pt top and bottom insets.
        let recordedCard = outing.frame.insetBy(dx: 0, dy: 4)
        app.tabBars.buttons["Settings"].tap()
        // Last Outing needs no weather, so its summary says nothing about it.
        let editor = app.buttons["settings.startScreen"]
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        XCTAssertTrue(editor.label.contains("Last Outing"), editor.label)
        XCTAssertFalse(editor.label.contains("Weather"), editor.label)
        editor.tap()
        let sample = element("settings.preview.lastOuting", in: app)
        XCTAssertTrue(sample.waitForExistence(timeout: 5))
        XCTAssertEqual(sample.label, "Last Outing preview")
        let detail = sample.value as? String ?? ""
        XCTAssertTrue(detail.contains("Sailing"), detail)
        XCTAssertTrue(detail.contains("48:00"), detail)
        attachScreenshot("saved outing preview")
        XCTAssertEqual(sample.frame.width, recordedCard.width, accuracy: 2)
        XCTAssertEqual(sample.frame.height, recordedCard.height, accuracy: 2)
        app.tabBars.buttons["Record"].tap()
        outing.tap()
        XCTAssertTrue(element("session.panel", in: app).waitForExistence(timeout: 20))
    }

    private func waitForStyle(_ style: String, in app: XCUIApplication) {
        let card = element("weather.card", in: app)
        XCTAssertTrue(card.waitForExistence(timeout: 15))
        let changed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", style), object: card)
        XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 5), .completed)
    }
}
