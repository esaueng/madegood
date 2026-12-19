import XCTest

@testable import MadeGood

final class VoyageLaunchDelegateTests: XCTestCase {
    @MainActor
    func testReplayDemoDoesNotResumeAnActiveVoyage() {
        VoyageLaunchDelegate.restoreActiveLeg(isReplayDemo: true) {
            XCTFail("Replay demos must leave the Voyage library closed")
        }
    }

    @MainActor
    func testNormalLaunchResumesAnActiveVoyage() {
        // Voyages are in Debug and Release builds, so a normal launch recovers the leg in both.
        var recoveryCount = 0
        VoyageLaunchDelegate.restoreActiveLeg(isReplayDemo: false) {
            recoveryCount += 1
        }
        XCTAssertEqual(recoveryCount, 1)
    }
}
