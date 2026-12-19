import XCTest

/// Voyages ship in Debug and Release builds (TestFlight 1.1); #138 hid them in Release for 1.0.
final class PhoneVoyagesAvailabilityUITests: XCTestCase {
    @MainActor func testVoyagesTabIsInEveryBuild() {
        let tabs = launchDemoApp().tabBars
        XCTAssertTrue(tabs.buttons["Record"].waitForExistence(timeout: 10))
        XCTAssertTrue(tabs.buttons["Voyages"].exists)
    }
}
