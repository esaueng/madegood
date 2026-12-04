import XCTest
import WaterKit

@testable import MadeGood

final class MotorboatStatsTests: XCTestCase {
    private func recording(
        _ id: UUID = UUID(), sport: Sport = .motorboating, start: Double, distance: Double?
    ) -> MotorboatStats.Recording {
        MotorboatStats.Recording(
            sessionId: id, sport: sport, startedAt: start,
            folder: URL(fileURLWithPath: "/tmp/\(id.uuidString.lowercased())"), distance: distance)
    }

    /// Review regression: a phone recording's partial distance could be in the saved
    /// trips (the library reloads when a watch recording arrives) and was counted again
    /// on top of the live trip.
    func testLiveLogLeavesOutTheActiveAndInProgressRecordings() {
        let active = UUID()
        let writing = recording(start: 300, distance: 700)
        let recordings = [
            recording(start: 100, distance: 1852),
            recording(active, start: 200, distance: 500),
            writing,
            recording(sport: .kayak, start: 50, distance: 9000),
            recording(start: 60, distance: nil),
        ]
        let saved = MotorboatStats.savedTrips(recordings, excluding: active) { $0 == writing.folder }
        XCTAssertEqual(saved, [NauticalLog.Trip(startedAt: 100, distance: 1852)])
        XCTAssertEqual(NauticalLog(trip: 500, saved: saved).total, 2352)
    }

    /// Review regression: "Log to date" ordered trips by the trimmed start, so trimming A
    /// (started 10:00) to begin at 10:10 made B (started 10:05) lose A.
    func testLogToDateUsesOriginalRecordingStarts() {
        // A's original start is 36_000 (10:00); its trim is irrelevant to the log.
        let a = recording(start: 36_000, distance: 1852)
        let b = recording(start: 36_300, distance: 926)
        let saved = MotorboatStats.savedTrips([a, b], excluding: nil) { _ in false }
        let logB = NauticalLog(savedTrip: NauticalLog.Trip(startedAt: 36_300, distance: 926), all: saved)
        XCTAssertEqual(logB.total, 1852 + 926)
        let logA = NauticalLog(savedTrip: NauticalLog.Trip(startedAt: 36_000, distance: 1852), all: saved)
        XCTAssertEqual(logA.total, 1852)
    }

    /// Review regression: time with no Doppler speed was charged at the idle rate; the
    /// estimate now charges it at the higher burn rate and the screens say how much.
    func testTheFuelNoteNamesTimeWithoutSpeed() throws {
        let model = FuelModel(burnRate: 24, idleBurnRate: 2)
        let estimate = try XCTUnwrap(model.estimate(underWayTime: 0, movingTime: 600, noSpeedTime: 600))
        XCTAssertEqual(estimate.litres, 4, accuracy: 1e-9)
        XCTAssertEqual(
            MotorboatStats.noSpeedNote(estimate), "Includes 10 min without GPS speed, counted at the higher burn rate.")
        XCTAssertNil(MotorboatStats.noSpeedNote(model.estimate(underWayTime: 600, movingTime: 600)))
        XCTAssertNil(MotorboatStats.noSpeedNote(nil))
    }

    /// Older watch builds send no time-without-speed; it decodes as nil.
    func testLiveReadingsCarryTimeWithoutSpeed() throws {
        var engine = SessionEngine(sport: .motorboating)
        for second in 0...4 {
            let point = Geo.destination(lat: 0, lon: 0, bearing: 90, distance: Double(second) * 5)
            let fix = GPSFix(t: Double(second), latitude: point.lat, longitude: point.lon, horizontalAccuracy: 5)
            engine.ingest(.gps(fix))
        }
        let readings = LiveReadings(engine.snapshot)
        XCTAssertEqual(readings.noSpeedTime, 4)
        var json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(readings)) as? [String: Any])
        json.removeValue(forKey: "noSpeedTime")
        let old = try JSONDecoder().decode(LiveReadings.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(old.noSpeedTime)
    }
}
