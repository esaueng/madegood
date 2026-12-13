import XCTest

/// Settings → Sync → Nearby Devices and both pairing screens with the demo stand-ins
/// (`-demoNearby <state>`, `-demoPairing <step>`): no network, camera or second device.
final class PhoneNearbySyncUITests: XCTestCase {
    @MainActor
    private func openSync(_ arguments: [String]) -> XCUIApplication {
        continueAfterFailure = false
        let app = launchDemoApp(extraArguments: ["-demoSync", "off"] + arguments)
        let settings = app.tabBars.buttons["Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 15))
        settings.tap()
        scrollFullyIntoView(app.switches["settings.sync.nearby"], in: app)
        return app
    }

    /// Turning nearby on shows its status, the key's digits and the pairing entries; turning
    /// it off hides them, and Join stays.
    @MainActor
    func testNearbyRowsFollowTheSwitch() {
        let app = openSync(["-demoNearby", "off"])
        let toggle = app.switches["settings.sync.nearby"]
        XCTAssertEqual(toggle.value as? String, "0")
        XCTAssertFalse(element("settings.sync.nearbyStatus", in: app).exists)
        XCTAssertTrue(app.buttons["settings.sync.join"].exists, "joining works with nearby off")
        attachScreenshot("Nearby off")

        tapSwitch(toggle, in: app)
        XCTAssertEqual(toggle.value as? String, "1")
        let status = element("settings.sync.nearbyStatus", in: app)
        XCTAssertTrue(status.waitForExistence(timeout: 5))
        XCTAssertTrue(status.label.contains("Looking for your devices"), status.label)
        let fingerprint = element("settings.sync.nearbyFingerprint", in: app)
        scrollTo(fingerprint, in: app)
        XCTAssertNotNil(
            fingerprint.label.range(of: #"\d{4} \d{4} \d{4} \d{4} \d{4} \d{4}"#, options: .regularExpression),
            fingerprint.label)
        XCTAssertTrue(app.buttons["settings.sync.pair"].exists)
        attachScreenshot("Nearby on")

        tapSwitch(toggle, in: app)
        XCTAssertEqual(toggle.value as? String, "0")
        XCTAssertFalse(element("settings.sync.nearbyStatus", in: app).exists)
        XCTAssertFalse(app.buttons["settings.sync.pair"].exists)
    }

    @MainActor
    func testNearbyStatesExplainThemselves() {
        let connected = openSync(["-demoNearby", "connected"])
        XCTAssertTrue(element("settings.sync.nearbyStatus", in: connected).label.contains("Connected to 2 devices"))
        attachScreenshot("Nearby connected")

        let synced = openSync(["-demoNearby", "synced"])
        XCTAssertTrue(element("settings.sync.nearbyStatus", in: synced).label.contains("synced"))

        let waiting = openSync(["-demoNearby", "waitingForKey"])
        XCTAssertTrue(element("settings.sync.nearbyStatus", in: waiting).label.contains("Waiting for your sync key"))
        XCTAssertFalse(waiting.buttons["settings.sync.pair"].exists, "no key to share yet")
        scrollTo(element("settings.sync.nearbyExplanation", in: waiting), in: waiting)
        attachScreenshot("Nearby waiting for key")

        let denied = openSync(["-demoNearby", "localNetworkDenied"])
        XCTAssertTrue(element("settings.sync.nearbyStatus", in: denied).label.contains("Local Network"))
        let explanation = element("settings.sync.nearbyExplanation", in: denied)
        scrollTo(explanation, in: denied)
        XCTAssertTrue(explanation.label.contains("Privacy & Security"), explanation.label)
        attachScreenshot("Nearby needs Local Network")
    }

    /// The inviting screen shows a QR code with its expiry, then the key's digits once the
    /// key went; an expired code offers a new one.
    @MainActor
    func testPairingCodeAndFingerprint() {
        let app = openSync(["-demoNearby", "looking", "-demoPairing", "code"])
        openPair(in: app)
        XCTAssertTrue(element("settings.sync.pairCode", in: app).waitForExistence(timeout: 5))
        XCTAssertTrue(element("settings.sync.pairExpiry", in: app).label.contains("Expires in"))
        attachScreenshot("Pairing code")
        app.buttons["settings.sync.pairDone"].tap()
        XCTAssertTrue(app.navigationBars["Pair a Nearby Device"].waitForNonExistence(timeout: 5))

        let sent = openSync(["-demoNearby", "looking", "-demoPairing", "codeSent"])
        openPair(in: sent)
        let fingerprint = element("settings.sync.pairFingerprint", in: sent)
        XCTAssertTrue(fingerprint.waitForExistence(timeout: 5))
        XCTAssertNotNil(
            fingerprint.label.range(of: #"\d{4} \d{4} \d{4} \d{4} \d{4} \d{4}"#, options: .regularExpression),
            fingerprint.label)
        attachScreenshot("Pairing sent: check the numbers")

        let expired = openSync(["-demoNearby", "looking", "-demoPairing", "codeExpired"])
        openPair(in: expired)
        XCTAssertTrue(expired.buttons["settings.sync.pairAgain"].waitForExistence(timeout: 5))
        attachScreenshot("Pairing code expired")
    }

    /// The joining screen asks the person to compare the digits; confirming turns nearby on.
    @MainActor
    func testJoiningAsksToCompareTheNumbers() {
        let app = openSync(["-demoNearby", "off", "-demoPairing", "scanMatch"])
        openJoin(in: app)
        let fingerprint = element("settings.sync.pairFingerprint", in: app)
        XCTAssertTrue(fingerprint.waitForExistence(timeout: 5))
        XCTAssertNotNil(
            fingerprint.label.range(of: #"\d{4} \d{4} \d{4} \d{4} \d{4} \d{4}"#, options: .regularExpression),
            fingerprint.label)
        XCTAssertFalse(element("settings.sync.joinReplaces", in: app).exists, "nothing to replace")
        attachScreenshot("Join: check the numbers")
        app.buttons["settings.sync.joinConfirm"].tap()
        XCTAssertTrue(app.navigationBars["Join with a QR Code"].waitForNonExistence(timeout: 5))
        let toggle = app.switches["settings.sync.nearby"]
        scrollTo(toggle, in: app)
        XCTAssertEqual(toggle.value as? String, "1", "nearby sync is on with the key")

        let replaces = openSync(["-demoNearby", "looking", "-demoPairing", "scanReplaces"])
        openJoin(in: replaces)
        let warning = element("settings.sync.joinReplaces", in: replaces)
        XCTAssertTrue(warning.waitForExistence(timeout: 5))
        XCTAssertTrue(warning.label.contains("turns off iCloud sync"), warning.label)
        attachScreenshot("Join: replaces another key")
        replaces.buttons["settings.sync.joinReject"].tap()
        XCTAssertTrue(replaces.navigationBars["Join with a QR Code"].waitForNonExistence(timeout: 5))

        let failed = openSync(["-demoNearby", "off", "-demoPairing", "scanFailed"])
        openJoin(in: failed)
        XCTAssertTrue(failed.buttons["settings.sync.joinAgain"].waitForExistence(timeout: 5))
        attachScreenshot("Join failed")
        failed.buttons["settings.sync.joinAgain"].tap()
        // The simulator has no camera: the scanner says so instead.
        XCTAssertTrue(element("settings.sync.cameraUnavailable", in: failed).waitForExistence(timeout: 5))
        attachScreenshot("Join: scanning")
    }

    @MainActor
    private func openPair(in app: XCUIApplication) {
        let pair = app.buttons["settings.sync.pair"]
        scrollFullyIntoView(pair, in: app)
        pair.tap()
        XCTAssertTrue(app.navigationBars["Pair a Nearby Device"].waitForExistence(timeout: 5))
    }

    @MainActor
    private func openJoin(in app: XCUIApplication) {
        let join = app.buttons["settings.sync.join"]
        scrollFullyIntoView(join, in: app)
        join.tap()
        XCTAssertTrue(app.navigationBars["Join with a QR Code"].waitForExistence(timeout: 5))
    }
}
