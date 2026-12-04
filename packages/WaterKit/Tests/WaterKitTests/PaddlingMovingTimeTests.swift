import Foundation
import Testing

@testable import WaterKit

/// What counts as paddling (docs/metrics.md "Moving time and auto-pause", "Portage",
/// "Strokes", "Heart rate"). Regression tests for the paddling metrics review: strokes below
/// the pause speed were thrown away (F4), a portage on foot counted as paddling (F3), the
/// boat rolling in swell counted as strokes (F5), and average heart rate included rests (F8).
/// They run on session detail's path (`SessionSelection`, `StrokeAnalysis`), with synthetic
/// wrist motion; `PaddlingActivityParityTests` checks the live path gives the same.
@Suite struct PaddlingMovingTimeTests {
    static func relativeError(_ value: Int, _ truth: Int) -> Double {
        abs(Double(value - truth)) / Double(max(truth, 1))
    }

    /// F4: a canoeist paddles steadily at 60 spm for 3 minutes, the last 2 against a current,
    /// making 0.3 m/s over ground, then stops. Every stroke counts, and so does the time.
    static func upstream() -> (RawSession, MotionScene) {
        var scene = MotionScene(sport: .canoe)
        scene.paddle(180)
        scene.rest(60)
        let session = RawSession.synthetic(
            sport: .canoe, duration: 240,
            speed: { t in
                t < 60 ? 1.5 : t < 180 ? 0.3 : 0
            }, motion: scene.motion)
        return (session, scene)
    }

    @Test func strokesBelowThePauseSpeedCount() throws {
        let (session, scene) = Self.upstream()
        let selection = try SessionSelection(session: session)
        let analysis = StrokeAnalysis(session: session, selection: selection)
        let truth = scene.trueStrokes(in: 0..<240)
        #expect(truth >= 175)
        // Before: auto-paused 10 s into the upstream leg, dated back to 60 s: 60 strokes.
        #expect(Self.relativeError(analysis.strokeCount, truth) <= 0.03, "\(analysis.strokeCount) of \(truth)")
        #expect(analysis.averageStrokeRate.map { abs($0 - 60) <= 2 } == true)
        // Paused once the paddling stops, back to the first slow fix after the last stroke.
        let last = try #require(scene.cycleTimes.last)
        let pauses = selection.replay.events.filter { $0.type == .pause && $0.data?["auto"] == .bool(true) }
        #expect(pauses.count == 1)
        #expect(pauses.first.map { $0.t >= last && $0.t <= last + 1.5 } == true)
        #expect(abs(selection.replay.metrics.movingTime - last) <= 2)
        #expect(abs(selection.replay.metrics.distance - (60 * 1.5 + (last - 60) * 0.3)) <= 2)
    }

    /// F4, resuming: a kayaker rests (auto-paused), then paddles upstream at 0.3 m/s. The
    /// session resumes on the stroke rhythm, back to its first stroke.
    @Test func aStrokeRhythmResumesBelowTheResumeSpeed() throws {
        var scene = MotionScene(sport: .kayak)
        scene.paddle(60)
        scene.rest(60)
        let restart = scene.end
        scene.paddle(120)
        let session = RawSession.synthetic(
            sport: .kayak, duration: 240,
            speed: { t in
                t < 60 ? 2 : t < 120 ? 0 : 0.3
            }, motion: scene.motion)
        let selection = try SessionSelection(session: session)
        let analysis = StrokeAnalysis(session: session, selection: selection)
        let truth = scene.trueStrokes(in: 0..<240)
        #expect(Self.relativeError(analysis.strokeCount, truth) <= 0.03, "\(analysis.strokeCount) of \(truth)")
        let events = selection.replay.events.filter { $0.data?["auto"] == .bool(true) }
        #expect(events.map(\.type) == [.pause, .resume])
        // Dated back to the fix before the rhythm's first detected cycle.
        let detected = StrokeAnalysis.detect(session: session).cycles
        let firstStroke = try #require(detected.first { $0.t >= restart }?.t)
        #expect(firstStroke - restart < 2.5)
        #expect(events.last.map { $0.t <= firstStroke && $0.t >= firstStroke - 1 } == true)
        let moving = 60 + (240 - 1 - firstStroke)
        #expect(abs(selection.replay.metrics.movingTime - moving) <= 2)
    }

    /// F3: a kayaker lands and carries the boat for 5 minutes at 1.3 m/s (above the resume
    /// speed), arms swinging and feet striking, then paddles on. The walk is a portage: no
    /// strokes, moving time or distance.
    @Test func aPortageOnFootIsNotPaddling() throws {
        var scene = MotionScene(sport: .kayak)
        scene.paddle(120)
        let landed = scene.end
        scene.walk(300)
        let launched = scene.end
        scene.paddle(120)
        let session = RawSession.synthetic(
            sport: .kayak, duration: 540,
            speed: { t in
                t < landed ? 2 : t < launched ? 1.3 : 2
            }, motion: scene.motion)
        let selection = try SessionSelection(session: session)
        let analysis = StrokeAnalysis(session: session, selection: selection)
        let truth = scene.trueStrokes(in: 0..<540)
        // Before: 280 more "strokes" from the arm swing, 300 s more moving time and 390 m more.
        #expect(Self.relativeError(analysis.strokeCount, truth) <= 0.03, "\(analysis.strokeCount) of \(truth)")
        let paddled = landed + (540 - 1 - launched)
        #expect(abs(selection.replay.metrics.movingTime - paddled) <= 5)
        #expect(abs(selection.replay.metrics.distance - 2 * paddled) <= 10)
        let portage = selection.replay.events.filter { $0.data?["portage"] == .bool(true) }
        #expect(portage.map(\.type) == [.pause])
        #expect(portage.first.map { abs($0.t - landed) <= 1.5 } == true)
    }

    /// F3, after an auto-pause: the boat slows at 10 s and auto-pauses (back to 10 s); the
    /// paddler lands, walks from 15.25 s and reaches walking speed at 30 s. Confirming the
    /// portage must not restore the totals the auto-pause removed, also when a fast start
    /// to the walk (2.6 m/s at 28 and 29 s) resumes the session at the same fix.
    @Test(arguments: [false, true]) func aPortageAfterAnAutoPauseKeepsItsTotals(fastStart: Bool) throws {
        let strikes = stride(from: 15.25, to: 120, by: 0.5).map { PaddlingActivity.Step(t: $0, knownAt: $0 + 0.1) }
        let session = RawSession.synthetic(
            sport: .kayak, duration: 120,
            speed: { t in
                t < 10 ? 1.5 : fastStart && (t == 28 || t == 29) ? 2.6 : t < 30 ? 0.3 : 1.3
            }, motion: [])
        let replay = try SessionSelection(session: session, activity: PaddlingActivity(steps: strikes)).replay
        #expect(replay.portageIntervals.count == 1)
        #expect(replay.events.first { $0.type == .pause }.map { $0.t == 10 } == true)
        // Before: 15 s and 16.5 m, from the checkpoint taken before the pause was confirmed.
        #expect(replay.metrics.movingTime == 10)
        #expect(abs(replay.metrics.distance - 15) < 1e-6)
    }

    /// F3, after a resume dated back: auto-paused back to 10 s, the stroke rhythm from
    /// 10.5 s (found late, at 20.5 s) resumes back to 10 s; the paddler lands, walks from
    /// 18.25 s and reaches walking speed at 30 s. The portage keeps the paddling to 18 s.
    @Test func aPortageAfterAResumeDatedBackKeepsThePaddling() throws {
        let cycles = stride(from: 10.5, through: 18, by: 1).map {
            PaddlingActivity.Cycle(t: $0, period: $0 == 10.5 ? nil : 1, knownAt: 20.5)
        }
        let strikes = stride(from: 18.25, to: 60, by: 0.5).map { PaddlingActivity.Step(t: $0, knownAt: $0 + 0.1) }
        let session = RawSession.synthetic(
            sport: .kayak, duration: 60, speed: { t in t < 10 ? 1.5 : t < 30 ? 0.3 : 1.3 }, motion: [])
        let replay = try SessionSelection(
            session: session, activity: PaddlingActivity(cycles: cycles, steps: strikes)
        ).replay
        let auto = replay.events.filter { $0.data?["auto"] == .bool(true) }
        #expect(auto.map(\.t).prefix(2) == [10, 10])
        #expect(replay.portageIntervals.map(\.lowerBound) == [18])
        // Before: 10 s, from the checkpoint at 18 s taken while paused.
        #expect(replay.metrics.movingTime == 18)
        #expect(abs(replay.metrics.distance - (10 * 1.5 + 8 * 0.3)) < 1e-6)
    }

    /// F3 then F5, a recording that starts with a carry: the arm swing before the walk is
    /// confirmed must not become the gate's reference either.
    @Test func aCarryAtTheStartDoesNotRaiseTheStrokeGate() throws {
        var scene = MotionScene(sport: .canoe)
        scene.walk(15, swing: 5)
        let launched = scene.end
        scene.paddle(120, amplitude: 0.4)
        let session = RawSession.synthetic(
            sport: .canoe, duration: 135, speed: { t in t < launched ? 1.3 : 0.3 }, motion: scene.motion)
        let selection = try SessionSelection(session: session)
        let analysis = StrokeAnalysis(session: session, selection: selection)
        let truth = scene.trueStrokes(in: (launched + 6)..<135)
        // Before: none counted after the launch.
        let after = analysis.strokes.filter { $0.t >= launched + 6 }.count
        #expect(Self.relativeError(after, truth) <= 0.03, "\(after) of \(truth)")
    }

    /// F3 then F5, a carry whose first steps are uneven (0.44 and 0.68 s in turn), so the
    /// walk is found only about 20 s in: it is dated back over those steps, and their arm
    /// swings leave the gate's reference too.
    @Test func aCarryFoundLateDoesNotRaiseTheStrokeGate() throws {
        var scene = MotionScene(sport: .canoe)
        scene.paddle(60)
        let landed = scene.end
        scene.walk(60, swing: 5, gaps: Array(repeating: [0.44, 0.68], count: 18).flatMap { $0 } + [0.68])
        let launched = scene.end
        scene.paddle(120, amplitude: 0.4)
        let session = RawSession.synthetic(
            sport: .canoe, duration: 240,
            speed: { t in
                t < landed ? 1.5 : t < launched ? 1.3 : 0.3
            }, motion: scene.motion)
        let selection = try SessionSelection(session: session)
        // Dated back over the uneven steps, to the landing.
        #expect(selection.replay.portageIntervals.first.map { abs($0.lowerBound - landed) <= 1.5 } == true)
        let analysis = StrokeAnalysis(session: session, selection: selection)
        let truth = scene.trueStrokes(in: (launched + 6)..<240)
        let after = analysis.strokes.filter { $0.t >= launched + 6 }.count
        #expect(Self.relativeError(after, truth) <= 0.03, "\(after) of \(truth)")
    }

    /// F3: the paddle knocking the boat once a second for 45 s registers as foot strikes,
    /// then the paddler lands and carries. The knocks are too far apart to be steps, so the
    /// walk is not dated back over them, and the paddling before it still counts.
    @Test func paddleKnocksBeforeAPortageAreNotPartOfIt() throws {
        var scene = MotionScene(sport: .canoe)
        scene.paddle(45)
        let landed = scene.end
        scene.knock(at: Array(stride(from: 0.5, to: landed, by: 1)))
        scene.walk(60)
        let launched = scene.end
        scene.paddle(60)
        let session = RawSession.synthetic(
            sport: .canoe, duration: 165,
            speed: { t in
                t < landed ? 1.5 : t < launched ? 1.3 : 1.5
            }, motion: scene.motion)
        let selection = try SessionSelection(session: session)
        let portage = try #require(selection.replay.portageIntervals.first)
        // Before: dated back over the knocks to 14 s, leaving out 34 s of paddling.
        #expect(portage.lowerBound >= landed - 1.5, "\(portage), landed \(landed)")
        #expect(abs(selection.replay.metrics.movingTime - (landed + 164 - launched)) <= 5)
    }

    /// F3 then F5: a carry whose arm swings outnumber the gate's 30-lobe window before the
    /// walk is found (uneven first steps), then drifting in swell. Forgetting the swings
    /// falls back to the paddling before the carry, so the swell is still left out.
    @Test func aLateWalkLeavesThePaddlingReferenceForTheSwell() throws {
        var scene = MotionScene(sport: .canoe)
        scene.paddle(60)
        let landed = scene.end
        scene.walk(60, cadence: 2.2, swing: 5, gaps: Array(repeating: [0.44, 0.68], count: 20).flatMap { $0 } + [0.5])
        let launched = scene.end
        scene.swell(120, frequency: 0.4, rotation: 0.8, heave: 2.0)
        let session = RawSession.synthetic(
            sport: .canoe, duration: 240,
            speed: { t in
                t < landed ? 1.5 : t < launched ? 1.3 : 0.6
            }, motion: scene.motion)
        let selection = try SessionSelection(session: session)
        #expect(selection.replay.portageIntervals.first.map { abs($0.lowerBound - landed) <= 1.5 } == true)
        let analysis = StrokeAnalysis(session: session, selection: selection)
        // Before: the swell counted as strokes once the forgotten swings left the gate empty.
        let swell = analysis.strokes.filter { $0.t >= launched + 2 }.count
        #expect(swell <= 1, "\(swell) strokes in the swell")
    }

    /// F3 then F5: a portage with a big arm swing must not raise the swell gate's reference
    /// for the gentler paddling after it, upstream at 0.3 m/s.
    @Test func aPortageDoesNotRaiseTheStrokeGate() throws {
        var scene = MotionScene(sport: .canoe)
        scene.paddle(120)
        let landed = scene.end
        scene.walk(120, swing: 5)
        let launched = scene.end
        scene.paddle(120, amplitude: 0.4)
        let session = RawSession.synthetic(
            sport: .canoe, duration: 360,
            speed: { t in
                t < landed ? 1.5 : t < launched ? 1.3 : 0.3
            }, motion: scene.motion)
        let selection = try SessionSelection(session: session)
        let analysis = StrokeAnalysis(session: session, selection: selection)
        let portage = try #require(selection.replay.portageIntervals.first)
        #expect(portage.upperBound - launched <= 4)
        // From 6 s after the launch: the detector itself takes a few strokes to settle after
        // the big swing. Before: none of the strokes after the portage counted, nor their time.
        let truth = scene.trueStrokes(in: (launched + 6)..<360)
        let after = analysis.strokes.filter { $0.t >= launched + 6 }.count
        #expect(Self.relativeError(after, truth) <= 0.03, "\(after) of \(truth)")
        #expect(abs(selection.replay.metrics.movingTime - (landed + 359 - launched)) <= 5)
    }

    /// F3, carrying with little arm swing: the wrist then locks onto the step rhythm.
    @Test func aCarryWithoutArmSwingIsAPortageToo() throws {
        var scene = MotionScene(sport: .canoe)
        scene.paddle(120)
        let landed = scene.end
        scene.walk(180, swing: 0.3)
        let launched = scene.end
        scene.paddle(120)
        let session = RawSession.synthetic(
            sport: .canoe, duration: 420,
            speed: { t in
                t < landed ? 1.5 : t < launched ? 1.4 : 1.5
            }, motion: scene.motion)
        let selection = try SessionSelection(session: session)
        let analysis = StrokeAnalysis(session: session, selection: selection)
        let truth = scene.trueStrokes(in: 0..<420)
        #expect(Self.relativeError(analysis.strokeCount, truth) <= 0.03, "\(analysis.strokeCount) of \(truth)")
        #expect(abs(selection.replay.metrics.movingTime - (landed + 419 - launched)) <= 5)
    }

    /// F5: after paddling, a canoe drifts for 2 minutes at 0.6 m/s (moving, by GPS) in swell
    /// or chop. The rolling boat moves the wrist in a regular rhythm, but far less than a
    /// stroke does.
    @Test(arguments: [(0.3, 0.5, 1.5), (0.4, 0.8, 2.0), (0.8, 0.4, 1.0)])
    func swellAndChopAreNotStrokes(frequency: Double, rotation: Double, heave: Double) throws {
        var scene = MotionScene(sport: .canoe)
        scene.paddle(120)
        let drifting = scene.end
        scene.swell(120, frequency: frequency, rotation: rotation, heave: heave)
        let session = RawSession.synthetic(
            sport: .canoe, duration: 240,
            speed: { t in
                t < drifting ? 1.5 : 0.6
            }, motion: scene.motion)
        let selection = try SessionSelection(session: session)
        #expect(selection.replay.autoPausedIntervals.isEmpty)
        let analysis = StrokeAnalysis(session: session, selection: selection)
        // Before: 35, 48 and 96 strokes in the three drifts.
        #expect(analysis.strokes.filter { $0.t >= drifting + 2 }.count <= 1)
        let truth = scene.trueStrokes(in: 0..<240)
        #expect(Self.relativeError(analysis.strokeCount, truth) <= 0.03, "\(analysis.strokeCount) of \(truth)")
    }

    /// Paddling that gets gentler, at 40 % of the first strokes' wrist motion, still counts.
    @Test func gentlerPaddlingStillCounts() throws {
        for sport in [Sport.kayak, .canoe] {
            var scene = MotionScene(sport: sport)
            scene.paddle(120, strokeRate: 70)
            scene.paddle(120, strokeRate: 40, amplitude: 0.4)
            let session = RawSession.synthetic(sport: sport, duration: 240, speed: { _ in 1.5 }, motion: scene.motion)
            let analysis = StrokeAnalysis(session: session, selection: try SessionSelection(session: session))
            let truth = scene.trueStrokes(in: 0..<240)
            #expect(
                Self.relativeError(analysis.strokeCount, truth) <= 0.03, "\(sport): \(analysis.strokeCount) of \(truth)"
            )
        }
    }

    /// Steady paddling at walking speed with racing and touring rates is never a portage.
    @Test func paddlingIsNotWalking() throws {
        for (sport, rate) in [(Sport.kayak, 60.0), (.kayak, 120), (.canoe, 50), (.canoe, 90), (.sup, 60)] {
            var scene = MotionScene(sport: sport)
            scene.paddle(300, strokeRate: rate)
            let session = RawSession.synthetic(sport: sport, duration: 300, speed: { _ in 1.3 }, motion: scene.motion)
            let selection = try SessionSelection(session: session)
            #expect(selection.replay.transportIntervals.isEmpty, "\(sport) \(rate)")
            #expect(selection.replay.metrics.movingTime == 299)
        }
    }

    /// F8: an hour paddling at 140 bpm, then a 30-minute lunch, paused by hand, at 75 bpm
    /// with one reading of 150 as the paddler climbs out. Average and max are over moving
    /// time, as time in zones is; before, the average was 118 and the max 150.
    @Test func heartRateLeavesOutManualPauses() throws {
        let hr = stride(from: 0.0, to: 5_400, by: 5).map { t in
            HRSample(t: t, bpm: t < 3_600 ? 140 : t == 3_700 ? 150 : 75)
        }
        let session = RawSession.synthetic(
            sport: .canoe, duration: 5_400, speed: { t in t < 3_600 ? 1.5 : 0 }, motion: [], hr: hr,
            events: [SessionEvent(t: 3_600, type: .pause)])
        let metrics = try SessionSelection(session: session).replay.metrics
        #expect(metrics.heartRateAverage == 140)
        #expect(metrics.heartRateMax == 140)
    }

    /// F8, stopping while paused by hand: a reading at the stop is in the pause too.
    @Test func heartRateLeavesOutAReadingAtAStopInAPause() throws {
        let hr = [HRSample(t: 30, bpm: 140), HRSample(t: 90, bpm: 75), HRSample(t: 120, bpm: 180)]
        let session = RawSession.synthetic(
            sport: .canoe, duration: 121, speed: { t in t < 60 ? 1.5 : 0 }, motion: [], hr: hr,
            events: [SessionEvent(t: 60, type: .pause), SessionEvent(t: 120, type: .stop)])
        let metrics = try SessionSelection(session: session).replay.metrics
        // Before: 160 and 180.
        #expect(metrics.heartRateAverage == 140)
        #expect(metrics.heartRateMax == 140)
    }

    /// F8: a portage ends (auto-pause off) at the fix where the session stops; the reading
    /// at the stop is moving, not in the leg.
    @Test func heartRateKeepsAReadingAtAStopAfterAResume() throws {
        var profile = SportProfile.standard(for: .kayak)
        profile.autoPause.enabled = false
        let strikes = stride(from: 2.25, to: 14.5, by: 0.5).map { PaddlingActivity.Step(t: $0, knownAt: $0 + 0.1) }
        let session = RawSession.synthetic(
            sport: .kayak, duration: 18, speed: { _ in 1.3 }, motion: [],
            hr: [HRSample(t: 1, bpm: 140), HRSample(t: 17, bpm: 180)], events: [SessionEvent(t: 17, type: .stop)])
        let replay = try SessionSelection(session: session, profile: profile, activity: PaddlingActivity(steps: strikes))
            .replay
        #expect(replay.portageIntervals.map(\.upperBound) == [17])
        #expect(replay.metrics.heartRateAverage == 160)
        #expect(replay.metrics.heartRateMax == 180)
    }

    /// F8, with auto-pause: readings in a confirmed auto-pause are out, from where it is
    /// dated back to, and readings in a resume dated back are in.
    @Test func heartRateLeavesOutAutoPauses() throws {
        let hr = stride(from: 0.0, to: 600, by: 2).map { t in
            HRSample(t: t, bpm: t < 200 ? 140 : t < 400 ? 80 : 150)
        }
        let session = RawSession.synthetic(
            sport: .kayak, duration: 600, speed: { t in t < 200 || t >= 400 ? 2 : 0 }, motion: [], hr: hr)
        let replay = try SessionSelection(session: session).replay
        #expect(replay.autoPausedIntervals == [200...399])
        let expected = (100.0 * 140 + 100 * 150) / 200
        #expect(replay.metrics.heartRateAverage.map { abs($0 - expected) < 1e-9 } == true)
        #expect(replay.metrics.heartRateMax == 150)
    }

    // MARK: - Stroke rhythm and GPS gaps (#223: a hold never spans a gap; its time is unknown)

    /// Steady cycles every second from `from` through `through`, each known 0.1 s later.
    static func cycles(from: Double, through: Double) -> [PaddlingActivity.Cycle] {
        stride(from: from, through: through, by: 1).map { (t: Double) -> PaddlingActivity.Cycle in
            PaddlingActivity.Cycle(t: t, period: t == from ? nil : 1, knownAt: t + 0.1)
        }
    }

    /// Paddling slowly on a steady rhythm until 30 s, then GPS is lost from 32 to 38 s
    /// while drifting at 0.3 m/s. The pause hold after the rhythm restarts at the first
    /// fix after the gap, so it is not confirmed across the gap and is dated back only to
    /// that fix.
    @Test func aStrokeRhythmsPauseHoldDoesNotSpanAGPSGap() throws {
        var session = RawSession.synthetic(
            sport: .canoe, duration: 70, speed: { (t: Double) -> Double in t < 10 ? 1.5 : 0.3 }, motion: [])
        session.gps.removeAll { (fix: GPSFix) -> Bool in fix.t >= 32 && fix.t <= 38 }
        let replay = try SessionSelection(
            session: session, activity: PaddlingActivity(cycles: Self.cycles(from: 5, through: 30))
        ).replay
        let pauses = replay.events.filter { $0.type == .pause && $0.data?["auto"] == .bool(true) }
        // Before: dated back to 29 s, the first slow fix after the last stroke known then,
        // confirmed at 39 s by a hold that spanned the gap.
        #expect(pauses.map(\.t) == [39])
        #expect(replay.metrics.movingTime == 31)
    }

    /// Auto-paused while drifting, then GPS is lost from 41 to 49 s. The paddler starts
    /// paddling at 44 s (in the gap) or at 39.25 s (just before it, confirmed only after
    /// it). Either way the rhythm resumes the session at the first fix after the gap, not
    /// in or before it, so the pauses, the moving time and heart rate agree.
    @Test(arguments: [44, 39.25]) func aStrokeRhythmResumesAfterAGPSGap(rhythmStart: Double) throws {
        var session = RawSession.synthetic(
            sport: .canoe, duration: 60, speed: { (t: Double) -> Double in t < 10 ? 1.5 : 0.3 }, motion: [],
            hr: [HRSample(t: 5, bpm: 100), HRSample(t: 45, bpm: 200), HRSample(t: 55, bpm: 120)])
        session.gps.removeAll { (fix: GPSFix) -> Bool in fix.t >= 41 && fix.t <= 49 }
        let replay = try SessionSelection(
            session: session, activity: PaddlingActivity(cycles: Self.cycles(from: rhythmStart, through: 59))
        ).replay
        let auto = replay.events.filter { $0.data?["auto"] == .bool(true) }
        // Before: resumed at 44 s, in the gap, or at 39 s, before it.
        #expect(auto.map(\.type) == [.pause, .resume])
        #expect(auto.map(\.t) == [10, 50])
        #expect(replay.metrics.movingTime == 10 + 9)
        // The reading at 45 s is in the pause.
        #expect(replay.metrics.heartRateAverage == 110)
    }

    /// As above, but the boat sets off at 1.2 m/s at 40 s and the gap to 50 s is bridged
    /// (both ends under way, a straight line). A rhythm that began in it or just before it
    /// still resumes at its end: a resume is never dated back across a gap, as a speed
    /// resume is not.
    @Test(arguments: [44, 39.25]) func aStrokeRhythmResumesAfterABridgedGap(rhythmStart: Double) throws {
        var session = RawSession.synthetic(
            sport: .canoe, duration: 60, speed: { (t: Double) -> Double in t < 10 ? 1.5 : t < 40 ? 0.3 : 1.2 },
            motion: [])
        session.gps.removeAll { (fix: GPSFix) -> Bool in fix.t >= 41 && fix.t <= 49 }
        let replay = try SessionSelection(
            session: session, activity: PaddlingActivity(cycles: Self.cycles(from: rhythmStart, through: 59))
        ).replay
        let auto = replay.events.filter { $0.data?["auto"] == .bool(true) }
        // Before: resumed at 40 s or 39 s, crediting the whole gap.
        #expect(auto.map(\.t) == [10, 50])
        #expect(replay.metrics.movingTime == 10 + 9)
    }

    /// Auto-paused while drifting; from 40 s the fixes have no Doppler speed, and the
    /// paddler starts paddling at 44 s. The rhythm resume credits those intervals as time
    /// without speed (#227's `noSpeedTime`), as moving time with an unknown speed does.
    @Test func aStrokeRhythmResumeCreditsTimeWithoutSpeed() throws {
        var session = RawSession.synthetic(
            sport: .canoe, duration: 60, speed: { (t: Double) -> Double in t < 10 ? 1.5 : 0.3 }, motion: [])
        for index in session.gps.indices where session.gps[index].t >= 40 { session.gps[index].speed = nil }
        let replay = try SessionSelection(
            session: session, activity: PaddlingActivity(cycles: Self.cycles(from: 44, through: 59))
        ).replay
        #expect(replay.events.filter { $0.data?["auto"] == .bool(true) }.map(\.t) == [10, 44])
        #expect(replay.metrics.movingTime == 10 + 15)
        #expect(replay.metrics.noSpeedTime == 15)
        #expect(replay.metrics.underWayTime == 9)
    }

    /// Eight foot strikes 0.5 s apart end the motion at 3.80 s, the eighth in the last
    /// 40 ms bin, and the fixes carry on at walking speed through 5.5 s. Finishing closes
    /// the foot-strike detector's last bin as it closes the stroke detector's, so the eighth
    /// strike counts (known at the middle of the next bin, 3.86 s) and the walk is a portage.
    /// Before: the bin stayed open, 7 strikes counted, and all 5.5 s were moving time.
    @Test func finishingCountsAFootStrikeInTheLastBin() throws {
        let (motion, strikes) = Self.walkEndingInAStrike()
        #expect(strikes.count == 8)
        let fixes = stride(from: 0.0, through: 5.5, by: 0.5).map { (t: Double) -> GPSFix in
            let point = Geo.destination(lat: 10, lon: -30, bearing: 90, distance: 1.3 * t)
            return GPSFix(
                t: t, latitude: point.lat, longitude: point.lon, horizontalAccuracy: 5, speed: 1.3, course: 90)
        }
        var session = RawSession.synthetic(
            sport: .canoe, duration: 6, speed: { (_: Double) -> Double in 1.3 }, motion: [])
        session.gps = fixes
        session.motion = motion

        let steps = StrokeAnalysis.detect(session: session).activity.steps
        #expect(steps.count == 8)
        let last = try #require(steps.last)
        #expect(abs(last.t - strikes[7]) <= 0.1)
        #expect(abs(last.knownAt - 3.86) < 1e-9)

        let replay = try SessionSelection(session: session).replay
        #expect(replay.portageIntervals == [0...5.5])
        #expect(replay.metrics.movingTime == 0)
    }

    /// Re-check: the last foot strike's `knownAt` came from the stroke detector's bin width,
    /// which is configurable, not the foot-strike detector's own 40 ms bins.
    @Test func aLastFootStrikeIsKnownOnItsOwnBins() throws {
        let (motion, _) = Self.walkEndingInAStrike()
        var config = StrokeDetector.Config()
        config.binInterval = 0.05
        var builder = PaddlingActivity.Builder(sport: .canoe, config: config)
        for sample in motion { builder.ingest(sample) }
        builder.finish(after: try #require(motion.last))
        #expect(builder.activity.steps.count == 8)
        // Before: 3.875, the middle of the stroke detector's next 50 ms bin.
        #expect(abs((builder.activity.steps.last?.knownAt ?? 0) - 3.86) < 1e-9)
    }

    /// Eight foot strikes 0.5 s apart, the eighth in the last 40 ms bin; the motion ends at
    /// 3.80 s. Returns the motion and the strike times.
    static func walkEndingInAStrike() -> (motion: [MotionSample], strikes: [Double]) {
        let walk = ActivityMotion.walking(from: 0.04, duration: 3.78, cadence: 2.0, swing: 0.3, gaps: [0.5])
        return (walk.samples.filter { (sample: MotionSample) -> Bool in sample.t <= 3.81 }, walk.strikes)
    }
}
