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

    /// Re-check finding 2: a Pause and Resume pressed while a fix waits for motion
    /// (`FixHold`) both queue behind it. On the next tick the published state is `.moving`
    /// again and no auto-pause was added, so a pending cue played as if nothing happened.
    /// Driven as `SessionRecorder` drives it: a real engine fed through a `FixHold`, the
    /// published state with queued events, and `LiveTargets.tick` once a second. The press
    /// now reaches the targets as it happens (`SessionRecorder.userEvent`).
    func testPausePressedWhileAFixIsHeldRestartsTheSettle() throws {
        var settings = SportSettings.standard(for: .kayak)
        settings.targetSpeed = TargetRange(lower: 2, upper: 2.5)
        enum Held {
            case fix(GPSFix)
            case event(SessionEvent)
        }
        var along = 0.0
        let fixes = (0...60).map { second -> GPSFix in
            if second > 0 { along += 1.5 }
            return GPSFix(
                t: Double(second), latitude: 10, longitude: -30 + along / 109_640, horizontalAccuracy: 5, speed: 1.5,
                course: 90)
        }

        /// The cues by tick; at `pressAt` the motion lags the fix, which is held, and the user
        /// presses Pause then Resume behind it.
        func run(pressAt: Int?, pressReachesTargets: Bool) -> [Int: TargetCue] {
            var engine = SessionEngine(sport: .kayak)
            var hold = FixHold<Held>()
            var targets = LiveTargets(settings: settings, sport: .kayak)
            var cues: [Int: TargetCue] = [:]
            for second in 0...60 {
                let t = Double(second)
                hold.hold(.fix(fixes[second]), at: t)
                let lagging = second == pressAt
                for item in hold.release(motionTime: lagging ? t - 5 : t, now: t) {
                    switch item {
                    case .fix(let fix): engine.ingest(.gps(fix))
                    case .event(let event): engine.ingest(.event(event))
                    }
                    targets.observe(engine.snapshot.pauseState)  // As `ingestNow`.
                }
                if lagging {
                    XCTAssertFalse(hold.isEmpty, "the fix should be held")
                    for (offset, type) in [(0.2, EventType.pause), (0.4, .resume)] {
                        // As `SessionRecorder.ingest`: the event waits behind the held fix.
                        let event = SessionEvent(t: t + offset, type: type)
                        hold.hold(.event(event), at: event.t, waitsForMotion: false)
                        if pressReachesTargets { targets.userEvent(type) }
                    }
                }
                // As `tick`: advance, publish with queued events, then judge.
                engine.advance(to: t + 0.5)
                var published = engine.snapshot
                let queued = hold.items.compactMap { item -> EventType? in
                    if case .event(let event) = item { event.type } else { nil }
                }
                published.pauseState = published.pauseState.after(queued: queued)
                if lagging { XCTAssertEqual(published.pauseState, .moving) }
                if let cue = targets.tick(
                    metrics: published, strokeRate: nil, pauseIntervals: engine.autoPausedIntervals.count,
                    isRecording: true)
                {
                    cues[second] = cue
                }
            }
            return cues
        }

        // Without a pause: the low cue is due at one tick.
        let due = run(pressAt: nil, pressReachesTargets: false)
        XCTAssertEqual(due.count, 1)
        let cueTick = try XCTUnwrap(due.first { $0.value == .low }?.key)
        // The press at that tick, seen only through the engine: the cue still played then.
        XCTAssertEqual(run(pressAt: cueTick, pressReachesTargets: false)[cueTick], .low)
        // The press reaching the targets: no cue then; it waits for a full settle and hold.
        let fixed = run(pressAt: cueTick, pressReachesTargets: true)
        XCTAssertNil(fixed[cueTick])
        let next = try XCTUnwrap(fixed.keys.min())
        XCTAssertGreaterThanOrEqual(next, cueTick + 15)
        XCTAssertEqual(fixed[next], .low)
    }
}
