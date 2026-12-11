import XCTest

/// History → Personal records, on the synthetic history library (#249): each sport's
/// personal bests, and each one opens the session that set it.
final class PhoneRecordsUITests: XCTestCase {
    @MainActor
    func testRecordsOpenTheSessionThatSetThem() {
        continueAfterFailure = false
        let app = launchDemoHistory(extraArguments: ["-demoOmitMapKit"])
        app.tabBars.buttons["History"].tap()
        XCTAssertTrue(app.buttons["session.row"].firstMatch.waitForExistence(timeout: 15))
        app.buttons["history.records"].tap()

        // The newest session is sailing: no entered wind, so no VMG record, but a longest session.
        let caption = element("records.caption", in: app)
        XCTAssertTrue(caption.waitForExistence(timeout: 15))
        XCTAssertTrue(caption.label.hasPrefix("Personal bests from 1 session"), caption.label)
        XCTAssertTrue(caption.label.contains("Not certified"))
        XCTAssertTrue(element("records.row.upwindVMG", in: app).label.contains("No record yet"))
        XCTAssertTrue(app.buttons["records.row.movingTime"].exists)
        attachScreenshot("records sailing")

        // The kayak session's fastest 500 m and 1 km; it never paddled 5 km without a stop.
        // The pill inside the filter row (the row itself is wider than the pill).
        app.buttons["records.sportFilter"].buttons.firstMatch.tap()
        app.buttons["Kayak"].firstMatch.tap()
        let fastest500 = app.buttons["records.row.paddle500m"]
        XCTAssertTrue(fastest500.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["records.row.paddle1km"].exists)
        XCTAssertTrue(element("records.row.paddle5km", in: app).label.contains("No record yet"))
        attachScreenshot("records kayak")

        // The record matches what its session shows.
        let value = fastest500.label
        fastest500.tap()
        let tile = element("stat.distanceBest.500", in: app)
        scrollTo(tile, in: app, column: 0.1)
        let shown = tile.label.components(separatedBy: ", ").last ?? ""
        XCTAssertFalse(shown.isEmpty)
        XCTAssertTrue(value.contains(shown), "record \(value) vs session \(tile.label)")
    }
}
