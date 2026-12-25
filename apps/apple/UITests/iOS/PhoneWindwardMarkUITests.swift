import XCTest

/// The windward mark pinged on the watch, mirrored to the iPhone's live view (#255). The demo
/// watch sends one snapshot with a mark 420 m away at 040° true, on the port layline (as an
/// older watch app would mirror it), so the card goes stale about 10 s later. The iPhone never
/// shows the layline: only the watch knows when its hold on the wind ends (Sol re-check of
/// #306, cd49748 3).
final class PhoneWindwardMarkUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testMirroredMarkCardThenStale() throws {
        let app = launchDemoApp(extraArguments: [
            "-demoWatchMirror", "-demoWatchMirrorAfter", "1", "-demoWatchMark", "-app.appearance", "light",
        ])
        let card = element("live.mark", in: app)
        XCTAssertTrue(card.waitForExistence(timeout: 15))
        // The readings go stale 10 s after the watch's one snapshot, which a slow machine can
        // spend on a few queries (#415). So read the whole app once and check that reading.
        let live = try app.snapshot()
        func shown(_ identifier: String) -> XCUIElementSnapshot? { live.firstMatch { $0.identifier == identifier } }
        let distance = try XCTUnwrap(shown("mark.distance"))
        let value = distance.value as? String ?? ""
        // Course-relative wording, never "of the bow" (as back to launch).
        XCTAssertTrue(value.contains("40 degrees right of your course"), "distance: \(value)")
        XCTAssertEqual(
            shown("mark.bearing")?.value as? String, "40 degrees true, arrow relative to your course")
        XCTAssertNotNil(shown("mark.laylinesOnWatch"))
        XCTAssertNil(shown("mark.layline"))
        XCTAssertNil(live.firstMatch { $0.label == "Port layline" })
        XCTAssertNotNil(shown("mark.notForNavigation"))
        attachScreenshot("windward mark")

        // No newer snapshot arrives, so the readings are withdrawn rather than left looking live.
        XCTAssertTrue(element("mark.stale", in: app).waitForExistence(timeout: 20))
        XCTAssertFalse(element("mark.distance", in: app).exists)
        XCTAssertTrue(element("mark.notForNavigation", in: app).exists)
    }
}
