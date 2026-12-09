import Foundation
import WaterKit
import XCTest

@testable import MadeGood

final class BackToLaunchReadingsTests: XCTestCase {
    private func estimate(
        distance: Double = 2400, bearing: Double? = 270, timeHome: Double? = 1500,
        basis: ReturnToLaunch.Basis? = .outbound, courseRelative: Bool = false
    ) -> ReturnToLaunch.Estimate {
        ReturnToLaunch.Estimate(
            t: 1200, distance: distance, isAtLaunch: bearing == nil, bearing: bearing, arrow: bearing,
            isCourseRelative: courseRelative, speedTowardLaunch: nil, returnSpeed: 1.6, basis: basis,
            timeHome: timeHome, isObserved: true)
    }

    func testReadingsCarryTheEstimate() {
        let readings = BackToLaunchReadings(estimate(), elapsed: 1203)
        XCTAssertEqual(readings.distance, 2400)
        XCTAssertEqual(readings.bearing, 270)
        XCTAssertEqual(readings.timeHome, 1500)
        XCTAssertEqual(readings.basis, "outbound")
        XCTAssertEqual(readings.fixAge, 3)
    }

    func testText() {
        let readings = BackToLaunchReadings(estimate(), elapsed: 1200)
        XCTAssertEqual(BackToLaunchText.bearing(readings), "Launch · 270° true")
        XCTAssertEqual(BackToLaunchText.timeHome(readings), "Home in 25 min")
        XCTAssertEqual(BackToLaunchText.basis(readings), "Guess: 80% of your speed so far")

        let relative = BackToLaunchReadings(estimate(bearing: 359.6, courseRelative: true), elapsed: 1200)
        XCTAssertEqual(BackToLaunchText.bearing(relative), "Launch · 0°")
        let unknown = BackToLaunchReadings(estimate(timeHome: nil, basis: nil), elapsed: 1200)
        XCTAssertEqual(BackToLaunchText.timeHome(unknown), "Home time not known yet")
        XCTAssertNil(BackToLaunchText.basis(unknown))
        // No travel counted yet: the conservative guess, marked as rough.
        let rough = BackToLaunchReadings(estimate(timeHome: 270, basis: .conservative), elapsed: 1200)
        XCTAssertEqual(BackToLaunchText.timeHome(rough), "Home in ~4 min")
        XCTAssertEqual(BackToLaunchText.basis(rough), "Rough guess at a slow pace")
        let home = BackToLaunchReadings(estimate(distance: 10, bearing: nil, timeHome: 0), elapsed: 1200)
        XCTAssertEqual(BackToLaunchText.bearing(home), "At launch")
        XCTAssertEqual(BackToLaunchText.timeHome(home), "At launch")
    }

    /// Review regression (#268): a mirrored card kept its last bearing and time home forever
    /// when snapshots stopped. The fix's age at sending plus the snapshot's age must stay
    /// within 10 s.
    func testMirroredReadingsExpireWithTheSnapshot() throws {
        var readings = BackToLaunchReadings(estimate(), elapsed: 1202)
        XCTAssertEqual(readings.fixAge, 2)
        XCTAssertTrue(readings.isFresh(readingsAge: 0))
        XCTAssertTrue(readings.isFresh(readingsAge: 8))
        XCTAssertFalse(readings.isFresh(readingsAge: 8.5))
        XCTAssertFalse(readings.isFresh(readingsAge: 3600))
        // An older watch app sends no fix age: the snapshot's age alone counts.
        readings.fixAge = nil
        XCTAssertTrue(readings.isFresh(readingsAge: 10))
        XCTAssertFalse(readings.isFresh(readingsAge: 10.5))
    }

    /// The mirror carries the readings; a snapshot from an older watch app (no field) still
    /// decodes, and a basis this build does not know is just not shown.
    func testMirrorRoundTripAndOlderPayloads() throws {
        var readings = LiveReadings(nil)
        readings.backToLaunch = BackToLaunchReadings(estimate(), elapsed: 1200)
        let snapshot = WorkoutMirrorSnapshot(
            sessionID: UUID(), sequence: 1, sport: .kayak, sentAt: Date(timeIntervalSince1970: 0), readings: readings)
        let data = try JSONEncoder().encode(snapshot)
        let decoded = try JSONDecoder().decode(WorkoutMirrorSnapshot.self, from: data)
        XCTAssertEqual(decoded.readings, readings)

        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var fields = try XCTUnwrap(object["readings"] as? [String: Any])
        fields["backToLaunch"] = nil
        object["readings"] = fields
        let older = try JSONDecoder().decode(
            WorkoutMirrorSnapshot.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(older.readings.backToLaunch)

        var newer = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(readings.backToLaunch)) as? [String: Any])
        newer["basis"] = "tideTable"
        let future = try JSONDecoder().decode(
            BackToLaunchReadings.self, from: JSONSerialization.data(withJSONObject: newer))
        XCTAssertNil(BackToLaunchText.basis(future))
    }
}
