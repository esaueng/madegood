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

    /// Review finding 3: speed low for 4 s, then a pause and resume between two recorder
    /// ticks. The ticks only saw `.moving`, so the hold carried over the pause and the low
    /// haptic played on the first tick after it. Any pause the engine reports between
    /// ticks now restarts the settle time.
    func testPauseBetweenTicksRestartsTheSettle() {
        var settings = SportSettings.standard(for: .kayak)
        settings.targetSpeed = TargetRange(lower: 2, upper: 2.5)
        func lowFor4sThenPause(observePause: Bool) -> (cues: [Int: TargetCue], targets: LiveTargets) {
            var targets = LiveTargets(settings: settings, sport: .kayak)
            var cues: [Int: TargetCue] = [:]
            // Settled at 10 s, low from then on: the hold would end at 15 s.
            for t in 0...14 {
                if let cue = targets.update(strokeRate: nil, speed: 1.5, at: Double(t), active: true) { cues[t] = cue }
            }
            if observePause {
                // The engine's samples between the ticks: paused, then moving again.
                targets.observe(.manuallyPaused)
                targets.observe(.moving)
            }
            for t in 15...35 {
                if let cue = targets.update(strokeRate: nil, speed: 1.5, at: Double(t), active: true) { cues[t] = cue }
            }
            return (cues, targets)
        }
        // What the ticks alone showed: the cue right after the pause.
        XCTAssertEqual(lowFor4sThenPause(observePause: false).cues, [15: .low])
        // With the pause seen: the tick at 15 s is inactive, then 10 s settle and 5 s hold.
        XCTAssertEqual(lowFor4sThenPause(observePause: true).cues, [31: .low])

        // A back-dated auto-pause (a new interval) interrupts too.
        var targets = LiveTargets(settings: settings, sport: .kayak)
        targets.observe(pauseIntervals: 0)
        for t in 0...14 { _ = targets.update(strokeRate: nil, speed: 1.5, at: Double(t), active: true) }
        targets.observe(pauseIntervals: 1)
        XCTAssertNil(targets.update(strokeRate: nil, speed: 1.5, at: 15, active: true))
        XCTAssertEqual(targets.zones, LiveTargets.Zones())
    }
}
