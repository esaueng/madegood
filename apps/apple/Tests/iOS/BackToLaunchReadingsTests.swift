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

    /// Re-check 5 regression (#268): the watch mirrored the readings from its last screen
    /// update, whose fix age was cached there. The mirror sends on its own schedule, so a fix
    /// 9.8 s old at the update went out as 9.8 s when it was 10.7 s old. The age is now taken
    /// at sending, on the session clock: at 110.7 s the fix from 100 s is too old to send.
    func testTheMirrorAgesTheFixWhenItSends() throws {
        var tracker = ReturnToLaunch()
        tracker.ingest(
            GPSFix(t: 0, latitude: 10, longitude: -30, horizontalAccuracy: 5, speed: 0, speedAccuracy: 0.3),
            pauseState: .moving, movingTime: 0)
        let out = Geo.destination(lat: 10, lon: -30, bearing: 90, distance: 500)
        tracker.ingest(
            GPSFix(
                t: 100, latitude: out.lat, longitude: out.lon, horizontalAccuracy: 5, speed: 2, speedAccuracy: 0.3,
                course: 90, courseAccuracy: 5),
            pauseState: .moving, movingTime: 100)
        // The screen last updated at 109.8 s.
        var engine = SessionEngine(sport: .kayak)
        engine.advance(to: 109.8)
        let metrics = engine.snapshot
        func sent(at sessionTime: Double) -> BackToLaunchReadings? {
            LiveReadings.mirrored(
                metrics, strokes: nil, targets: nil, returnToLaunch: tracker, sessionTime: sessionTime
            ).backToLaunch
        }
        let atUpdate = try XCTUnwrap(sent(at: 109.8))
        XCTAssertEqual(try XCTUnwrap(atUpdate.fixAge), 9.8, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(sent(at: 105)?.fixAge), 5, accuracy: 1e-9)
        XCTAssertNil(sent(at: 110.7))
        let none = LiveReadings.mirrored(nil, strokes: nil, targets: nil, returnToLaunch: nil, sessionTime: 1)
        XCTAssertNil(none.backToLaunch)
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
