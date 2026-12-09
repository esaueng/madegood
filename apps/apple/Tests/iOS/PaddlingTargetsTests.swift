import Foundation
import WaterKit
import XCTest

@testable import MadeGood

/// Paddling targets in the app (#250): the live tracker and the watch mirror's readings.
final class PaddlingTargetsTests: XCTestCase {
    func testNoTargetsForOtherSportsOrWhenOff() {
        var settings = SportSettings.standard(for: .sailing)
        settings.targetStrokeRate = TargetRange(lower: 58, upper: 64)
        XCTAssertTrue(LiveTargets(settings: settings, sport: .sailing).isEmpty)
        XCTAssertTrue(LiveTargets(settings: .standard(for: .kayak), sport: .kayak).isEmpty)
    }

    func testDepartureWinsOverReturnOnTheSameUpdate() {
        var settings = SportSettings.standard(for: .kayak)
        settings.targetStrokeRate = TargetRange(lower: 58, upper: 64)
        settings.targetSpeed = TargetRange(lower: 2, upper: 2.5)
        var targets = LiveTargets(settings: settings, sport: .kayak)
        // Stroke rate low, speed high, both from the start: settle 10 s, hold 5 s.
        var cues: [TargetCue] = []
        for t in 0...20 {
            if let cue = targets.update(strokeRate: 50, speed: 3, at: Double(t), active: true) { cues.append(cue) }
        }
        XCTAssertEqual(cues, [.low])
        XCTAssertEqual(targets.zones, LiveTargets.Zones(strokeRate: .low, speed: .high))
        // The stroke rate comes back while the speed drops: the speed's departure plays.
        cues = []
        for t in 21...40 {
            if let cue = targets.update(strokeRate: 61, speed: 1.5, at: Double(t), active: true) { cues.append(cue) }
        }
        XCTAssertEqual(cues, [.low])
        XCTAssertEqual(targets.zones, LiveTargets.Zones(strokeRate: .inRange, speed: .low))
        // Paused: no zones.
        _ = targets.update(strokeRate: 61, speed: 1.5, at: 41, active: false)
        XCTAssertEqual(targets.zones, LiveTargets.Zones())
    }

    func testReadingsCarryTargetsAndOlderSnapshotsDecode() throws {
        let readings = LiveReadings(nil, targets: LiveTargets.Zones(strokeRate: .high, speed: .inRange))
        let decoded = try JSONDecoder().decode(LiveReadings.self, from: JSONEncoder().encode(readings))
        XCTAssertEqual(decoded.strokeRateTarget, .high)
        XCTAssertEqual(decoded.speedTarget, .inRange)

        // A watch build before targets sends neither field.
        var json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(LiveReadings(nil))) as? [String: Any])
        json.removeValue(forKey: "strokeRateTarget")
        json.removeValue(forKey: "speedTarget")
        let older = try JSONDecoder().decode(LiveReadings.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(older.strokeRateTarget)
        XCTAssertNil(older.speedTarget)
    }
}
