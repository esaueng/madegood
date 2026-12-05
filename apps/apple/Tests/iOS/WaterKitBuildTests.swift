import WaterKit
import XCTest

/// The apps build WaterKit optimized in Debug as well as Release (apps/apple/Tuist/Package.swift).
/// Unoptimized, the stroke analysis of the 35 min demo kayak took about 6.5 s on a Mac instead
/// of 0.15 s. On CI, History's totals then arrived after the UI tests stopped waiting
/// (HistoryFiltersUITests, PhoneStatisticsUITests, PhoneConfirmationCardsUITests and
/// PhoneSessionUITests failed on main after #178).
final class WaterKitBuildTests: XCTestCase {
    func testWaterKitIsOptimized() {
        XCTAssertTrue(WaterKitBuild.isOptimized, "WaterKit was built without optimization; see Tuist/Package.swift")
    }
}
