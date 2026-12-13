import XCTest

/// Settings → Sync with the demo stand-in (`-demoSync <state>`): no iCloud account needed.
final class PhoneSyncSettingsUITests: XCTestCase {
    @MainActor
    private func openSync(_ state: String) -> XCUIApplication {
        continueAfterFailure = false
        let app = launchDemoApp(extraArguments: ["-demoSync", state])
        let settings = app.tabBars.buttons["Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 15))
        settings.tap()
        scrollFullyIntoView(app.switches["settings.sync.icloud"], in: app)
        return app
    }

    /// Turning sync on the first time explains recovery first; "Not Now" leaves it off.
    @MainActor
    func testTurningOnExplainsEncryptionFirst() {
        let app = openSync("off")
        let toggle = app.switches["settings.sync.icloud"]
        XCTAssertEqual(toggle.value as? String, "0")
        attachScreenshot("Sync off")

        let warning = element("settings.sync.warning", in: app)
        tapSwitch(toggle, in: app, until: { warning.exists })
        XCTAssertTrue(app.staticTexts["Before You Turn On iCloud Sync"].waitForExistence(timeout: 5))
        XCTAssertTrue(
            app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'including MadeGood'")).firstMatch.exists)
        XCTAssertTrue(
            app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'Export All Recordings'")).firstMatch.exists)
        attachScreenshot("Sync warning")

        app.buttons["settings.sync.cancel"].tap()
        XCTAssertTrue(warning.waitForNonExistence(timeout: 5))
        XCTAssertEqual(toggle.value as? String, "0", "Not Now leaves sync off")

        tapSwitch(toggle, in: app, until: { warning.exists })
        app.buttons["settings.sync.confirm"].tap()
        XCTAssertTrue(warning.waitForNonExistence(timeout: 5))
        XCTAssertEqual(toggle.value as? String, "1")
        let status = element("settings.sync.status", in: app)
        XCTAssertTrue(status.waitForExistence(timeout: 5))
        XCTAssertTrue(status.label.contains("Up to date"), status.label)
        let fingerprint = element("settings.sync.fingerprint", in: app)
        scrollTo(fingerprint, in: app)
        XCTAssertNotNil(
            fingerprint.label.range(of: #"\d{4} \d{4} \d{4} \d{4} \d{4} \d{4}"#, options: .regularExpression),
            fingerprint.label)
        // Below the nearby rows, so it may need scrolling to.
        let remove = app.buttons["settings.sync.remove"]
        scrollTo(remove, in: app)
        XCTAssertTrue(remove.exists)
        attachScreenshot("Sync on")
    }

    @MainActor
    func testStatusStatesExplainThemselves() {
        let waiting = openSync("waitingForKey")
        XCTAssertTrue(
            element("settings.sync.status", in: waiting).label.contains("Waiting for your sync key from iCloud Keychain"))
        scrollTo(element("settings.sync.explanation", in: waiting), in: waiting)
        attachScreenshot("Sync waiting for key")

        let changed = openSync("keyChanged")
        XCTAssertTrue(element("settings.sync.status", in: changed).label.contains("Sync key changed"))
        let useNewKey = changed.buttons["settings.sync.useNewKey"]
        scrollTo(useNewKey, in: changed)
        attachScreenshot("Sync key changed")
        useNewKey.tap()
        let status = element("settings.sync.status", in: changed)
        XCTAssertTrue(status.waitForExistence(timeout: 5))
        XCTAssertTrue(status.label.contains("Up to date"), status.label)

        let syncing = openSync("syncing")
        XCTAssertTrue(element("settings.sync.status", in: syncing).label.contains("Syncing 3 changes"))

        let full = openSync("quotaExceeded")
        XCTAssertTrue(element("settings.sync.status", in: full).label.contains("iCloud storage is full"))
        attachScreenshot("Sync storage full")

        let removed = openSync("removed")
        XCTAssertEqual(removed.switches["settings.sync.icloud"].value as? String, "0")
        let notice = element("settings.sync.notice", in: removed)
        scrollTo(notice, in: removed)
        XCTAssertTrue(notice.label.contains("removed from iCloud"), notice.label)
        attachScreenshot("Sync turned off after removal elsewhere")
    }

    /// Removing the data from iCloud asks first, then turns sync off here.
    @MainActor
    func testRemoveFromICloudAsksFirst() {
        let app = openSync("upToDate")
        let remove = app.buttons["settings.sync.remove"]
        scrollTo(remove, in: app)
        remove.tap()
        let confirm = app.buttons["settings.sync.confirmRemove"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        attachScreenshot("Remove from iCloud confirmation")
        confirm.tap()
        let toggle = app.switches["settings.sync.icloud"]
        let off = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == '0'"), object: toggle)
        XCTAssertEqual(XCTWaiter().wait(for: [off], timeout: 5), .completed)
        XCTAssertFalse(app.buttons["settings.sync.remove"].exists)
    }
}
