import Synchronization
import WaterKit
import XCTest

@testable import MadeGood

/// Regression tests for the PR #59 review: live strokes use one monotonic clock (device
/// uptime), and a manual pause stops counting.
final class LiveStrokesTests: XCTestCase {
    final class Uptime: Sendable {
        let value = Mutex(0.0)
        func set(_ t: Double) { value.withLock { $0 = t } }
        func read() -> Double { value.withLock { $0 } }
    }

    let startUptime = 1_000.0

    func motion(seconds: Double, rate: Double = 60) -> [MotionSample] {
        var simulator = PaddleMotionSimulator(sport: .sup, segments: [.init(duration: seconds, strokeRate: rate)])
        simulator.seed = 5
        return simulator.generate().samples
    }

    func feed(_ samples: [MotionSample], offset: Double = 0, to strokes: LiveStrokes, clock: Uptime) {
        for sample in samples {
            let ts = startUptime + offset + sample.t
            strokes.ingest(
                RawFormat.MotionLine(
                    ts: ts, userAcceleration: sample.userAcceleration, gravity: sample.gravity,
                    rotationRate: sample.rotationRate, attitude: sample.attitude))
            clock.set(ts)
        }
    }

    /// Finding 5: the recorder checked freshness against wall time while peaks were on
    /// uptime, so a forward clock correction blanked the rate. The snapshot now reads only
    /// uptime; the wall clock is not an input.
    func testRateUsesUptimeNotTheWallClock() throws {
        let clock = Uptime()
        let strokes = LiveStrokes(sport: .sup, startMono: startUptime, now: clock.read)
        feed(motion(seconds: 60), to: strokes, clock: clock)
        let rate = try XCTUnwrap(strokes.snapshot().strokeRate)
        XCTAssertEqual(rate, 60, accuracy: 2)
        // Paddling stops: the rate blanks on uptime alone.
        clock.set(clock.read() + 15)
        XCTAssertNil(strokes.snapshot().strokeRate)
        XCTAssertGreaterThan(strokes.snapshot().strokeCount, 50)
    }

    /// Finding 2: strokes during a manual pause are not counted.
    func testManualPauseStopsCounting() {
        let clock = Uptime()
        let strokes = LiveStrokes(sport: .sup, startMono: startUptime, now: clock.read)
        let samples = motion(seconds: 90)
        feed(samples.filter { $0.t < 30 }, to: strokes, clock: clock)
        strokes.userEvent(.pause)
        feed(samples.filter { $0.t >= 30 && $0.t < 40 }, to: strokes, clock: clock)
        let paused = strokes.snapshot().strokeCount
        strokes.userEvent(.resume)
        feed(samples.filter { $0.t >= 40 }, to: strokes, clock: clock)
        // About 30 strokes before the pause (the last may finish just after it), none during
        // it, and about 50 after.
        XCTAssertEqual(Double(paused), 30, accuracy: 2)
        XCTAssertEqual(Double(strokes.snapshot().strokeCount - paused), 50, accuracy: 2)
    }

    /// The live count kept strokes in auto-pauses and vehicle legs, which session detail
    /// leaves out. Intervals use the same monotonic elapsed time as motion.
    func testCountLeavesOutAutoPausedIntervalsOnTheSessionClock() {
        let clock = Uptime()
        let strokes = LiveStrokes(sport: .sup, startMono: startUptime, now: clock.read)
        feed(motion(seconds: 90), to: strokes, clock: clock)
        let all = strokes.snapshot().strokeCount
        XCTAssertEqual(Double(all - strokes.snapshot(excluding: [20...40]).strokeCount), 20, accuracy: 2)
        XCTAssertEqual(Double(all - strokes.snapshot(excluding: [70...80]).strokeCount), 10, accuracy: 2)
        XCTAssertEqual(Double(strokes.snapshot(excluding: [30...Double.infinity]).strokeCount), 30, accuracy: 2)
    }

    /// The final motion bin was never closed live, so a stroke confirmed in it was missing
    /// from the watch's summary; session detail closes it (review of PR #173).
    func testFinishCountsWhatSessionDetailCounts() {
        let samples = motion(seconds: 60)
        for end in stride(from: 30.0, through: 31.0, by: 0.04) {
            let clock = Uptime()
            let strokes = LiveStrokes(sport: .sup, startMono: startUptime, now: clock.read)
            let cut = samples.filter { $0.t < end }
            feed(cut, to: strokes, clock: clock)
            strokes.finish()
            XCTAssertEqual(
                strokes.snapshot().strokeCount, StrokeAnalysis.detect(motion: cut, sport: .sup).strokes.count,
                "ending at \(end) s")
        }
    }

    /// Review of #178: the first axis waits for a full 3 s window, so a session shorter than
    /// that counted no strokes live. `finish()` settles the axis from what there is.
    func testFinishCountsStrokesInASessionShorterThanTheAxisWindow() {
        let clock = Uptime()
        let strokes = LiveStrokes(sport: .sup, startMono: startUptime, now: clock.read)
        let samples = motion(seconds: 2.5, rate: 50)
        XCTAssertLessThan(samples.last?.t ?? 0, 3)
        feed(samples, to: strokes, clock: clock)
        XCTAssertEqual(strokes.snapshot().strokeCount, 0)
        strokes.finish()
        let detail = StrokeAnalysis.detect(motion: samples, sport: .sup).strokes.count
        XCTAssertGreaterThan(detail, 0)
        XCTAssertEqual(strokes.snapshot().strokeCount, detail)
    }

    /// Paddling upstream at 0.3 m/s over ground (below the 0.4 m/s pause speed) keeps the
    /// session moving on its stroke rhythm (docs/metrics.md "Moving time and auto-pause"). The
    /// recorder hands the engine `takeActivity()` before each fix; the live moving time,
    /// events and count must equal session detail's, which replays the whole recording's
    /// evidence at once.
    func testStrokeRhythmMovingTimeMatchesSessionDetail() throws {
        // Motion runs a little ahead of GPS, as it does on the watch.
        try checkStrokeRhythmMatchesSessionDetail(motionLead: 0.5)
    }

    /// Re-check of #178: the boat drifts at 0.3 m/s from 5 s, and the motion is a canoeist's
    /// three seconds at 80 spm from 20 s; the fixes go on to the stop at 27 s. The detector
    /// finds those 3 cycles only when `finish()` settles its axis, and `stop()` called it
    /// after the fixes held behind the motion had gone to the engine, so live never resumed
    /// (5 s moving) while session detail did (12 s). `RecorderStop.run` now finishes the
    /// motion first, so its evidence reaches the engine before those fixes.
    @MainActor
    func testStopFinishesTheMotionBeforeTheHeldFixes() async throws {
        var simulator = PaddleMotionSimulator(sport: .canoe, segments: [.init(duration: 3, strokeRate: 80)])
        simulator.sampleRate = 50
        simulator.startTime = 20
        simulator.seed = 1
        let samples = simulator.generate().samples.filter { $0.t < 23 }
        let speed: (Double) -> Double = { t in t < 5 ? 1.5 : 0.3 }
        var along = 0.0
        let fixes = (0...27).map { second -> GPSFix in
            let t = Double(second)
            if second > 0 { along += speed(t - 1) }
            return GPSFix(
                t: t, latitude: 10, longitude: -30 + along / 109_640, horizontalAccuracy: 5, speed: speed(t), course: 90
            )
        }
        let stop = SessionEvent(t: 27, type: .stop)

        let clock = Uptime()
        let strokes = LiveStrokes(sport: .canoe, startMono: startUptime, now: clock.read)
        var engine = SessionEngine(sport: .canoe)
        var motion = samples[...]
        var hold = FixHold<GPSFix>()
        // As `SessionRecorder.releaseFixes` and `applyFix`.
        func release(now: Double, force: Bool) {
            for fix in hold.release(motionTime: strokes.motionTime ?? -.infinity, now: now, force: force) {
                engine.ingest(activity: strokes.takeActivity())
                engine.ingest(.gps(fix))
            }
        }
        for fix in fixes {
            let delivered = motion.prefix { $0.t <= fix.t + 0.5 }
            feed(Array(delivered), to: strokes, clock: clock)
            motion = motion.dropFirst(delivered.count)
            hold.hold(fix, at: fix.t)
            release(now: fix.t, force: false)
        }
        XCTAssertFalse(hold.isEmpty)
        _ = await RecorderStop.run(
            finishMotion: { strokes.finish() }, releaseHeld: { release(now: stop.t, force: true) },
            automaticPauses: { engine.autoPausedIntervals }, stopWorkout: { _ in true }, ingestDelivered: {},
            ingestStop: { engine.ingest(.event(stop)) })

        let meta = RawFormat.Meta(
            sessionId: UUID(), sport: .canoe, startedAt: 0, endedAt: 27,
            device: .init(kind: "watch", model: "Watch0,0", os: "watchOS 26.0"), app: .init(version: "0", build: "0"),
            requestedRates: [:])
        let selection = try SessionSelection(
            session: RawSession(meta: meta, gps: fixes, motion: samples, events: [stop]))
        XCTAssertEqual(selection.replay.metrics.movingTime, 12)
        XCTAssertEqual(engine.snapshot.movingTime, selection.replay.metrics.movingTime)
        XCTAssertEqual(engine.generatedEvents, selection.replay.events.filter { $0.data?["auto"] == .bool(true) })
        XCTAssertEqual(engine.snapshot.distance, selection.replay.metrics.distance, accuracy: 1e-9)
    }

    /// Review of the paddling metrics PR: motion evidence delivered after the fix it is for
    /// (a late motion callback). The boat slows to 0.3 m/s at 10 s; paddling starts at 16 s
    /// and its rhythm is confirmed at 18.6 s, in time for the fix at 20 s, which would
    /// otherwise auto-pause back to 10 s. Delivered 1.5 s late, it reached the live engine
    /// after that fix: paused, then resumed back to 16 s, 6 s short of session detail.
    func testLateMotionEvidenceStillMatchesSessionDetail() throws {
        try checkLateMotionEvidence(pauseAt: nil)
    }

    /// Re-check of that fix: a manual pause at 20.1 s, while the fix at 20 s waits for the
    /// motion, forced it through without the rhythm (10 s live against 20 s). The pause now
    /// waits behind it, as the recorder queues events behind held fixes.
    func testAPauseWaitsBehindAHeldFix() throws {
        try checkLateMotionEvidence(pauseAt: 20.1)
    }

    private enum Held: Equatable {
        case fix(Double)
        case event(Double)
    }

    private func checkLateMotionEvidence(pauseAt: Double?) throws {
        let speed: (Double) -> Double = { t in t < 10 ? 1.5 : 0.3 }
        var along = 0.0
        let fixes = (0..<60).map { second -> GPSFix in
            let t = Double(second)
            if second > 0 { along += speed(t - 1) }
            return GPSFix(
                t: t, latitude: 10, longitude: -30 + along / 109_640, horizontalAccuracy: 5, speed: speed(t), course: 90
            )
        }
        let cycles = stride(from: 16.0, to: 60, by: 1).map {
            PaddlingActivity.Cycle(t: $0, period: $0 == 16 ? nil : 1, knownAt: $0 + 0.6)
        }
        let pause = pauseAt.map { SessionEvent(t: $0, type: .pause) }
        let replay = SessionReplay(
            track: Track(sessionId: UUID(), sport: .canoe, startedAt: Date(), gps: fixes, events: pause.map { [$0] } ?? []),
            activity: PaddlingActivity(cycles: cycles))
        XCTAssertTrue(replay.events.filter { $0.data?["auto"] == .bool(true) }.isEmpty)

        let lag = 1.5
        var engine = SessionEngine(sport: .canoe)
        var hold = FixHold<Held>()
        var delivered = 0
        func apply(_ released: [Held]) {
            for item in released {
                switch item {
                case .fix(let t): engine.ingest(.gps(fixes[Int(t)]))
                case .event: if let pause { engine.ingest(.event(pause)) }
                }
            }
        }
        for fix in fixes {
            // What the motion callbacks have delivered by the time this fix arrives.
            let motionTime = fix.t - lag
            let new = cycles[delivered...].prefix { $0.knownAt <= motionTime }
            delivered += new.count
            engine.ingest(activity: PaddlingActivity(cycles: Array(new)))
            hold.hold(.fix(fix.t), at: fix.t)
            apply(hold.release(motionTime: motionTime, now: fix.t))
            // The pause arrives just after this fix: behind it when it is held.
            if let pause, pause.t > fix.t, pause.t < fix.t + 1 {
                if hold.isEmpty {
                    engine.ingest(.event(pause))
                } else {
                    hold.hold(.event(pause.t), at: pause.t, waitsForMotion: false)
                }
            }
        }
        engine.ingest(activity: PaddlingActivity(cycles: Array(cycles[delivered...])))
        apply(hold.release(motionTime: 60, now: 60, force: true))

        XCTAssertEqual(engine.generatedEvents, replay.events.filter { $0.data?["auto"] == .bool(true) })
        XCTAssertEqual(engine.snapshot.movingTime, replay.metrics.movingTime)
        XCTAssertEqual(engine.snapshot.distance, replay.metrics.distance, accuracy: 1e-9)
    }

    /// Re-check: a pause held behind a fix still showed Pause, so a second tap meant to
    /// resume queued another pause. The shown state follows the last held tap.
    func testHeldPauseAndResumeAreShownAtOnce() {
        XCTAssertEqual(LiveMetrics.PauseState.moving.after(queued: [.pause]), .manuallyPaused)
        XCTAssertEqual(LiveMetrics.PauseState.autoPaused.after(queued: [.lap, .pause]), .manuallyPaused)
        XCTAssertEqual(LiveMetrics.PauseState.moving.after(queued: [.pause, .resume]), .moving)
        XCTAssertEqual(LiveMetrics.PauseState.manuallyPaused.after(queued: [.resume, .mob]), .moving)
        // Re-check: Resume tapped while auto-paused still showed Resume.
        XCTAssertEqual(LiveMetrics.PauseState.autoPaused.after(queued: [.resume]), .moving)
        XCTAssertEqual(LiveMetrics.PauseState.autoPaused.after(queued: [.lap]), .autoPaused)
    }

    func testFixHoldWaitsForMotionAtMostMaxWait() {
        var hold = FixHold<Int>()
        hold.hold(1, at: 10)
        hold.hold(2, at: 11)
        XCTAssertEqual(hold.release(motionTime: 8.9, now: 11), [])
        XCTAssertEqual(hold.release(motionTime: 9, now: 11), [1])
        XCTAssertEqual(hold.release(motionTime: 9, now: 14), [2])
        hold.hold(3, at: 15)
        XCTAssertEqual(hold.release(motionTime: 0, now: 15, force: true), [3])
        XCTAssertTrue(hold.isEmpty)
        // An event behind a held fix leaves with it, not before it.
        hold.hold(4, at: 16)
        hold.hold(5, at: 16.1, waitsForMotion: false)
        XCTAssertEqual(hold.release(motionTime: 0, now: 16.2), [])
        XCTAssertEqual(hold.release(motionTime: 15, now: 16.5), [4, 5])
    }

    /// A canoeist paddles upstream (0.3 m/s) through `LiveStrokes` and the engine, with motion
    /// delivered `motionLead` s ahead of (or behind) each fix, as `SessionRecorder` passes it.
    private func checkStrokeRhythmMatchesSessionDetail(motionLead: Double) throws {
        var simulator = PaddleMotionSimulator(
            sport: .canoe, segments: [.init(duration: 180, strokeRate: 60), .init(duration: 60, strokeRate: 0)])
        simulator.sampleRate = 50
        simulator.seed = 9
        let samples = simulator.generate().samples.filter { $0.t < 239 }
        let speed: (Double) -> Double = { t in t < 60 ? 1.5 : t < 180 ? 0.3 : 0 }
        var along = 0.0
        let fixes = (0..<240).map { second -> GPSFix in
            let t = Double(second)
            if second > 0 { along += speed(t - 1) }
            return GPSFix(
                t: t, latitude: 10, longitude: -30 + along / 109_640, horizontalAccuracy: 5, speed: speed(t), course: 90
            )
        }

        let clock = Uptime()
        let strokes = LiveStrokes(sport: .canoe, startMono: startUptime, now: clock.read)
        var engine = SessionEngine(sport: .canoe)
        var motion = samples[...]
        var hold = FixHold<GPSFix>()
        func apply(_ released: [GPSFix]) {
            for fix in released {
                engine.ingest(activity: strokes.takeActivity())
                engine.ingest(.gps(fix))
            }
        }
        for fix in fixes {
            let delivered = motion.prefix { $0.t <= fix.t + motionLead }
            feed(Array(delivered), to: strokes, clock: clock)
            motion = motion.dropFirst(delivered.count)
            hold.hold(fix, at: fix.t)
            apply(hold.release(motionTime: strokes.motionTime ?? -.infinity, now: fix.t))
        }
        feed(Array(motion), to: strokes, clock: clock)
        apply(hold.release(motionTime: strokes.motionTime ?? -.infinity, now: 240, force: true))
        strokes.finish()

        let meta = RawFormat.Meta(
            sessionId: UUID(), sport: .canoe, startedAt: 0, endedAt: 240,
            device: .init(kind: "watch", model: "Watch0,0", os: "watchOS 26.0"), app: .init(version: "0", build: "0"),
            requestedRates: [:])
        let session = RawSession(meta: meta, gps: fixes, motion: samples)
        let selection = try SessionSelection(session: session)
        let detail = StrokeAnalysis(session: session, selection: selection)

        // Before: auto-paused 10 s into the upstream stretch, dated back to 60 s.
        XCTAssertEqual(selection.replay.metrics.movingTime, 180, accuracy: 2)
        XCTAssertEqual(engine.snapshot.movingTime, selection.replay.metrics.movingTime)
        XCTAssertEqual(engine.generatedEvents, selection.replay.events.filter { $0.data?["auto"] == .bool(true) })
        XCTAssertEqual(strokes.snapshot(excluding: engine.autoPausedIntervals).strokeCount, detail.strokeCount)
        XCTAssertEqual(Double(detail.strokeCount), 180, accuracy: 180 * 0.03)
    }
}
