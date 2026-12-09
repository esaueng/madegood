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

    func testReadingsCarryTheEstimateAndTheMargin() throws {
        let alert = try XCTUnwrap(TurnaroundAlert(budget: 3600))
        let readings = BackToLaunchReadings(estimate(), elapsed: 1200, alert: alert)
        XCTAssertEqual(readings.distance, 2400)
        XCTAssertEqual(readings.budget, 3600)
        XCTAssertEqual(readings.margin, 900)
        XCTAssertEqual(readings.basis, "outbound")
        XCTAssertNil(BackToLaunchReadings(estimate(), elapsed: 1200, alert: nil).margin)
    }

    func testText() throws {
        let alert = try XCTUnwrap(TurnaroundAlert(budget: 3600))
        let readings = BackToLaunchReadings(estimate(), elapsed: 1200, alert: alert)
        XCTAssertEqual(BackToLaunchText.bearing(readings), "Launch · 270° true")
        XCTAssertEqual(BackToLaunchText.timeHome(readings), "Home in 25 min")
        XCTAssertEqual(BackToLaunchText.basis(readings), "Guess: 80% of your speed so far")
        XCTAssertEqual(BackToLaunchText.turnaround(readings, turnedBack: false), "Turn back in 15 min")
        XCTAssertEqual(BackToLaunchText.turnaround(readings, turnedBack: true), "Turn back now")
        var spent = readings
        spent.margin = -5
        XCTAssertEqual(BackToLaunchText.turnaround(spent, turnedBack: false), "Turn back now")
        XCTAssertNil(
            BackToLaunchText.turnaround(BackToLaunchReadings(estimate(), elapsed: 0, alert: nil), turnedBack: false))
        // No current reading: no instruction, whatever the alert did.
        XCTAssertNil(BackToLaunchText.turnaround(nil, turnedBack: true))

        let relative = BackToLaunchReadings(estimate(bearing: 359.6, courseRelative: true), elapsed: 0, alert: nil)
        XCTAssertEqual(BackToLaunchText.bearing(relative), "Launch · 0°")
        let unknown = BackToLaunchReadings(estimate(timeHome: nil, basis: nil), elapsed: 0, alert: nil)
        XCTAssertEqual(BackToLaunchText.timeHome(unknown), "Home time not known yet")
        XCTAssertNil(BackToLaunchText.basis(unknown))
        // No travel counted yet: the conservative guess, marked as rough.
        let rough = BackToLaunchReadings(estimate(timeHome: 270, basis: .conservative), elapsed: 0, alert: nil)
        XCTAssertEqual(BackToLaunchText.timeHome(rough), "Home in ~4 min")
        XCTAssertEqual(BackToLaunchText.basis(rough), "Rough guess at a slow pace")
        let home = BackToLaunchReadings(estimate(distance: 10, bearing: nil, timeHome: 0), elapsed: 0, alert: nil)
        XCTAssertEqual(BackToLaunchText.bearing(home), "At launch")
        XCTAssertEqual(BackToLaunchText.timeHome(home), "At launch")

        XCTAssertEqual(BackToLaunchText.budget(minutes: nil), "Off")
        XCTAssertEqual(BackToLaunchText.budget(minutes: 90), "1 h 30 min")
    }

    /// Review regressions (#268): back within 50 m of launch after the budget, both screens
    /// said "At launch" and "Turn back now"; and with 10 min left at launch they said "Turn
    /// back in 10 min". At launch there is nowhere to turn back to: neither message.
    func testNoTurnaroundMessageAtLaunch() throws {
        let alert = try XCTUnwrap(TurnaroundAlert(budget: 3600))
        let home = estimate(distance: 10, bearing: nil, timeHome: 0)
        XCTAssertNil(BackToLaunchText.turnaround(BackToLaunchReadings(home, elapsed: 3660, alert: alert), turnedBack: false))
        XCTAssertNil(BackToLaunchText.turnaround(BackToLaunchReadings(home, elapsed: 1200, alert: alert), turnedBack: true))
        XCTAssertNil(BackToLaunchText.turnaround(BackToLaunchReadings(home, elapsed: 3000, alert: alert), turnedBack: false))
        // Out on the water, both still show.
        let out = estimate(distance: 600, bearing: 90, timeHome: nil)
        XCTAssertEqual(
            BackToLaunchText.turnaround(BackToLaunchReadings(out, elapsed: 3000, alert: alert), turnedBack: false),
            "Turn back in 10 min")
        XCTAssertEqual(
            BackToLaunchText.turnaround(BackToLaunchReadings(out, elapsed: 3000, alert: alert), turnedBack: true),
            "Turn back now")
        XCTAssertTrue(BackToLaunchText.isDue(margin: -1, turnedBack: false))
        XCTAssertTrue(BackToLaunchText.isDue(margin: nil, turnedBack: true))
        XCTAssertFalse(BackToLaunchText.isDue(margin: nil, turnedBack: false))
    }

    /// Review regression (#268): a mirrored card kept its last bearing and time home forever
    /// when snapshots stopped. The fix's age at sending plus the snapshot's age must stay
    /// within 10 s.
    func testMirroredReadingsExpireWithTheSnapshot() throws {
        var readings = BackToLaunchReadings(estimate(), elapsed: 1202, alert: nil)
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

    /// The mirror carries the readings and the alert; a snapshot from an older watch app
    /// (neither field) still decodes, and a basis this build does not know is just not shown.
    func testMirrorRoundTripAndOlderPayloads() throws {
        let alert = try XCTUnwrap(TurnaroundAlert(budget: 3600))
        var readings = LiveReadings(nil)
        readings.backToLaunch = BackToLaunchReadings(estimate(), elapsed: 1200, alert: alert)
        readings.turnedBack = true
        let snapshot = WorkoutMirrorSnapshot(
            sessionID: UUID(), sequence: 1, sport: .kayak, sentAt: Date(timeIntervalSince1970: 0), readings: readings)
        let data = try JSONEncoder().encode(snapshot)
        let decoded = try JSONDecoder().decode(WorkoutMirrorSnapshot.self, from: data)
        XCTAssertEqual(decoded.readings, readings)

        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var fields = try XCTUnwrap(object["readings"] as? [String: Any])
        fields["backToLaunch"] = nil
        fields["turnedBack"] = nil
        object["readings"] = fields
        let older = try JSONDecoder().decode(
            WorkoutMirrorSnapshot.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(older.readings.backToLaunch)
        XCTAssertNil(older.readings.turnedBack)

        var newer = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(readings.backToLaunch)) as? [String: Any])
        newer["basis"] = "tideTable"
        let future = try JSONDecoder().decode(
            BackToLaunchReadings.self, from: JSONSerialization.data(withJSONObject: newer))
        XCTAssertNil(BackToLaunchText.basis(future))
    }
}
