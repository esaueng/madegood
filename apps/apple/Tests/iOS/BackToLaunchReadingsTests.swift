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
        let nbsp = "\u{00A0}"
        let readings = BackToLaunchReadings(estimate(), elapsed: 1200)
        XCTAssertEqual(BackToLaunchText.bearing(readings), "Launch · 270°\(nbsp)true")
        XCTAssertEqual(BackToLaunchText.arrowMode(readings), "Arrow points from north")
        XCTAssertEqual(BackToLaunchText.arrowMode(readings, short: true), "Arrow: north up")
        XCTAssertEqual(BackToLaunchText.timeHome(readings), "Home in 25\(nbsp)min")
        XCTAssertEqual(BackToLaunchText.timeHomeValue(readings), "25\(nbsp)min")
        XCTAssertEqual(BackToLaunchText.basis(readings), "Estimate: 80% of your speed out")
        XCTAssertFalse(BackToLaunchText.isRough(readings))

        let unknown = BackToLaunchReadings(estimate(timeHome: nil, basis: nil), elapsed: 1200)
        XCTAssertEqual(BackToLaunchText.timeHome(unknown), "Time home not known yet")
        XCTAssertNil(BackToLaunchText.timeHomeValue(unknown))
        XCTAssertNil(BackToLaunchText.basis(unknown))
        let back = BackToLaunchReadings(estimate(basis: .returnTravel), elapsed: 1200)
        XCTAssertEqual(BackToLaunchText.basis(back), "From your speed toward launch")
        // No travel counted yet: the conservative guess, marked as rough and rounded up.
        let rough = BackToLaunchReadings(estimate(timeHome: 270, basis: .conservative), elapsed: 1200)
        XCTAssertTrue(BackToLaunchText.isRough(rough))
        XCTAssertEqual(BackToLaunchText.timeHome(rough), "Home in ~5\(nbsp)min")
        XCTAssertEqual(BackToLaunchText.basis(rough), "Assumes a slow pace")
    }

    /// Design review BTL-1 / X-5: the number is always degrees true, even while the arrow
    /// turns with the course; only the arrow-mode line changes.
    func testBearingAlwaysSaysTrue() {
        let relative = BackToLaunchReadings(estimate(bearing: 359.6, courseRelative: true), elapsed: 1200)
        XCTAssertEqual(BackToLaunchText.bearing(relative), "Launch · 0°\u{00A0}true")
        XCTAssertEqual(BackToLaunchText.bearingValue(relative), "0°\u{00A0}true")
        XCTAssertEqual(BackToLaunchText.arrowMode(relative), "Arrow relative to your course")
        XCTAssertEqual(BackToLaunchText.arrowMode(relative, short: true), "Arrow: your course")
        XCTAssertEqual(
            BackToLaunchText.spokenBearing(relative), "0 degrees true, arrow relative to your course")
    }

    /// Design review BTL-8 / X-13: "Near launch" once; no time home, basis or bearing value.
    func testAtLaunchIsSaidOnce() {
        let home = BackToLaunchReadings(estimate(distance: 32, bearing: nil, timeHome: 0), elapsed: 1200)
        XCTAssertEqual(BackToLaunchText.bearing(home), "Near launch")
        XCTAssertNil(BackToLaunchText.bearingValue(home))
        XCTAssertNil(BackToLaunchText.arrowMode(home))
        XCTAssertNil(BackToLaunchText.timeHome(home))
        XCTAssertNil(BackToLaunchText.timeHomeValue(home))
        XCTAssertNil(BackToLaunchText.basis(home))
        XCTAssertNil(BackToLaunchText.spokenTimeHome(home))
        let metric = LiveDisplay(speed: .kilometresPerHour, distance: .metric)
        XCTAssertEqual(
            BackToLaunchText.spokenDistance(home, display: metric, showsDirection: true), "32 meters from launch")
    }

    /// Design review BTL-13: a rough time is rounded up, never down: to 5 min under an
    /// hour, 15 min under 10 h, and whole hours beyond.
    func testRoughTimeHomeRoundsUp() {
        let cases: [(Double, Double)] = [
            (1, 300), (270, 300), (300, 300), (301, 600), (3599, 3600), (3600, 3600), (3601, 4500),
            (6420, 7200), (35_999, 36_000), (36_000, 36_000), (118_980, 122_400),
        ]
        for (seconds, expected) in cases {
            let rounded = BackToLaunchText.roughTimeHome(seconds)
            XCTAssertEqual(rounded, expected, "\(seconds) s")
            XCTAssertGreaterThanOrEqual(rounded, seconds, "never shorter")
        }
        // 23.8 km at 0.2 m/s was "~33 h 3 min": now "~34 h".
        let far = BackToLaunchReadings(
            estimate(distance: 23_800, timeHome: 118_980, basis: .conservative), elapsed: 1200)
        XCTAssertEqual(BackToLaunchText.timeHome(far), "Home in ~34\u{00A0}h")
        // Only the rough basis is rounded.
        let measured = BackToLaunchReadings(estimate(timeHome: 6420, basis: .outbound), elapsed: 1200)
        XCTAssertEqual(BackToLaunchText.timeHomeValue(measured), "1\u{00A0}h\u{00A0}47\u{00A0}min")
    }

    /// Design review BTL-4 / X-6: VoiceOver gets where launch is relative to the boat, units
    /// in full, and "about" for "~", never "tilde".
    func testSpokenText() {
        let nautical = LiveDisplay(speed: .knots, distance: .nauticalMiles)
        let port = BackToLaunchReadings(
            ReturnToLaunch.Estimate(
                t: 1200, distance: 2352, isAtLaunch: false, bearing: 271, arrow: 320, isCourseRelative: true,
                speedTowardLaunch: nil, returnSpeed: 0.2, basis: .conservative, timeHome: 870, isObserved: true),
            elapsed: 1200)
        XCTAssertEqual(
            BackToLaunchText.spokenDistance(port, display: nautical, showsDirection: true),
            "1.27 nautical miles, launch 40 degrees left of your course")
        XCTAssertEqual(
            BackToLaunchText.spokenTimeHome(port), "about 15 minutes, rough guess, assumes a slow pace")
        XCTAssertFalse(BackToLaunchText.spokenTimeHome(port)!.contains("~"))

        let northUp = BackToLaunchReadings(estimate(), elapsed: 1200)
        let metric = LiveDisplay(speed: .kilometresPerHour, distance: .metric)
        XCTAssertEqual(
            BackToLaunchText.spokenDistance(northUp, display: metric, showsDirection: true), "2.40 kilometers")
        XCTAssertEqual(BackToLaunchText.spokenBearing(northUp), "270 degrees true, arrow points from north")
        XCTAssertEqual(
            BackToLaunchText.spokenTimeHome(northUp), "25 minutes, estimate: 80% of your speed out")
        XCTAssertEqual(BackToLaunchText.spokenDuration(6420), "1 hour 47 minutes")
        XCTAssertEqual(BackToLaunchText.spokenDuration(7200), "2 hours")

    }

    /// Sol review of #287: the arrow is relative to the course over ground, not the bow (the
    /// app has no heading). A boat pointing north while drifting east, with launch due west,
    /// has launch to port, but the words said "astern". Speak direction relative to the
    /// course, never in bow terms, on back to launch and man overboard.
    func testSpokenDirectionIsRelativeToTheCourseNotTheBow() {
        XCTAssertEqual(BackToLaunchText.relativeDirection(arrow: 0), "ahead, along your course")
        XCTAssertEqual(BackToLaunchText.relativeDirection(arrow: 180), "behind you, relative to your course")
        XCTAssertEqual(BackToLaunchText.relativeDirection(arrow: 90), "90 degrees right of your course")
        XCTAssertEqual(BackToLaunchText.relativeDirection(arrow: -120), "120 degrees left of your course")
        XCTAssertEqual(
            ManOverboardNotes.arrowLabel(bearing: 270, arrow: 180, isCourseRelative: true),
            "Mark behind you, relative to your course")
        XCTAssertEqual(
            ManOverboardNotes.arrowLabel(bearing: 270, arrow: 320, isCourseRelative: true),
            "Mark 40 degrees left of your course")
        XCTAssertEqual(
            ManOverboardNotes.arrowLabel(bearing: 270.4, arrow: 270.4, isCourseRelative: false),
            "Mark bears 270 degrees true")

        let display = LiveDisplay(speed: .knots, distance: .nauticalMiles)
        let bowTerms = ["port", "starboard", "astern", "stern", "bow", "dead ahead", "abeam"]
        for arrow in stride(from: 0.0, to: 360, by: 5) {
            let launch = BackToLaunchReadings(
                ReturnToLaunch.Estimate(
                    t: 1200, distance: 2400, isAtLaunch: false, bearing: 270, arrow: arrow, isCourseRelative: true,
                    speedTowardLaunch: nil, returnSpeed: 1, basis: .outbound, timeHome: 1500, isObserved: true),
                elapsed: 1200)
            let spoken = [
                BackToLaunchText.spokenDistance(launch, display: display, showsDirection: true),
                ManOverboardNotes.arrowLabel(bearing: 270, arrow: arrow, isCourseRelative: true),
            ]
            for words in spoken {
                XCTAssertTrue(words.contains("your course"), "\(arrow)°: \(words)")
                for term in bowTerms {
                    XCTAssertFalse(words.lowercased().contains(term), "\(arrow)°: \(words)")
                }
            }
        }
    }

    /// Sol review of #287: in Always On the watch hides the arrow and bearing ("Raise wrist
    /// for direction"), but VoiceOver on the distance still spoke the cached direction.
    /// No direction words while the luminance is reduced; at launch there is none anyway.
    func testAlwaysOnSpeaksNoDirection() {
        let metric = LiveDisplay(speed: .kilometresPerHour, distance: .metric)
        let moving = BackToLaunchReadings(estimate(bearing: 270, courseRelative: true), elapsed: 1200)
        XCTAssertTrue(BackToLaunchText.showsDirection(moving, isLuminanceReduced: false))
        XCTAssertFalse(BackToLaunchText.showsDirection(moving, isLuminanceReduced: true))
        let dimmed = BackToLaunchText.spokenDistance(
            moving, display: metric,
            showsDirection: BackToLaunchText.showsDirection(moving, isLuminanceReduced: true))
        XCTAssertEqual(dimmed, "2.40 kilometers")
        XCTAssertFalse(dimmed.contains("launch"), dimmed)
        XCTAssertFalse(dimmed.contains("course"), dimmed)
        XCTAssertEqual(
            BackToLaunchText.spokenDistance(moving, display: metric, showsDirection: true),
            "2.40 kilometers, launch 90 degrees left of your course")

        let home = BackToLaunchReadings(estimate(distance: 32, bearing: nil, timeHome: 0), elapsed: 1200)
        XCTAssertTrue(BackToLaunchText.showsDirection(home, isLuminanceReduced: true))
        XCTAssertEqual(
            BackToLaunchText.spokenDistance(home, display: metric, showsDirection: false), "32 meters from launch")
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
