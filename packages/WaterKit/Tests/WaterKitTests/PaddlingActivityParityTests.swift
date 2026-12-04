import Foundation
import Testing

@testable import WaterKit

/// Runs a recording the way the watch and iPhone do live (`LiveStrokes` and the recorder):
/// motion goes to the activity builder as it arrives, `motionLead` seconds ahead of the
/// GPS (negative: behind), and before each fix the evidence found since the last one is
/// handed to the engine. Heart rate and user events go to the engine in time order.
struct LiveRun {
    var engine: SessionEngine
    var builder: PaddlingActivity.Builder
    /// Live stroke count after each fix, by whole second.
    var counts: [Int: Int] = [:]

    init(session: RawSession, profile: SportProfile? = nil, motionLead: Double = 0.5) {
        let sport = session.meta.sport
        engine = SessionEngine(profile: profile ?? .standard(for: sport))
        builder = PaddlingActivity.Builder(sport: sport)
        var handed = (cycles: 0, steps: 0)
        var motion = session.motion[...]
        let userEvents = session.events.filter { $0.data?["auto"] != .bool(true) }
        var others: [(t: Double, order: Int, sample: Sample)] = []
        others += session.hr.map { ($0.t, 1, .hr($0)) }
        others += userEvents.map { ($0.t, 2, .event($0)) }
        others.sort { $0.t != $1.t ? $0.t < $1.t : $0.order < $1.order }
        var other = others[...]
        // The user's pause and resume reach the detector on the motion clock as they reach
        // the engine on wall time (`LiveStrokes.userEvent`), whichever stream is ahead.
        var detectorEvents = userEvents.filter { $0.type == .pause || $0.type == .resume }[...]
        for fix in session.gps {
            while let sample = motion.first, sample.t <= fix.t + motionLead {
                while let event = detectorEvents.first, event.t <= sample.t {
                    builder.ingest(event)
                    detectorEvents = detectorEvents.dropFirst()
                }
                builder.ingest(sample)
                motion = motion.dropFirst()
            }
            // At equal times the replay takes the fix first, then heart rate, then events.
            while let event = other.first, event.t < fix.t {
                engine.ingest(event.sample)
                other = other.dropFirst()
            }
            let activity = builder.activity
            engine.ingest(
                activity: PaddlingActivity(
                    cycles: Array(activity.cycles[handed.cycles...]), steps: Array(activity.steps[handed.steps...])))
            handed = (activity.cycles.count, activity.steps.count)
            engine.ingest(.gps(fix))
            counts[Int(fix.t.rounded(.down))] = liveCount
        }
        for sample in motion {
            while let event = detectorEvents.first, event.t <= sample.t {
                builder.ingest(event)
                detectorEvents = detectorEvents.dropFirst()
            }
            builder.ingest(sample)
        }
        for event in detectorEvents { builder.ingest(event) }
        if let last = session.motion.last { builder.finish(after: last) }
        for event in other { engine.ingest(event.sample) }
    }

    var liveCount: Int {
        let detector = builder.detector
        return StrokeAnalysis.strokeCount(
            cycles: builder.admittedCycles, strokesPerCycle: detector.strokesPerCycle,
            excluding: engine.autoPausedIntervals, isPaused: { detector.isPaused(at: $0) })
    }
}

/// Live (watch and iPhone) and session detail must agree on what counts as paddling: the
/// engine applies motion evidence only once it is `evidenceDelay` behind a fix, so the
/// replay, given the whole recording's evidence at once, makes the decisions the live
/// engine made as motion arrived, a little ahead of or behind GPS.
@Suite struct PaddlingActivityParityTests {
    static func scenes() -> [(name: String, session: RawSession)] {
        var upstream = MotionScene(sport: .canoe)
        upstream.paddle(60)
        upstream.rest(60)
        upstream.paddle(120)
        upstream.rest(40)
        var portage = MotionScene(sport: .kayak)
        portage.paddle(120)
        let landed = portage.end
        portage.walk(200)
        let launched = portage.end
        portage.paddle(100)
        var swell = MotionScene(sport: .canoe)
        swell.paddle(90)
        let drifting = swell.end
        swell.swell(100, frequency: 0.4, rotation: 0.8, heave: 2)
        swell.paddle(60)
        let hr = stride(from: 0.0, to: 480, by: 3).map {
            HRSample(t: $0, bpm: 100 + $0.truncatingRemainder(dividingBy: 50))
        }
        return [
            (
                "upstream",
                RawSession.synthetic(
                    sport: .canoe, duration: 280, speed: { t in t < 60 ? 1.5 : t < 120 ? 0 : t < 240 ? 0.3 : 0 },
                    motion: upstream.motion, hr: hr.filter { $0.t < 280 },
                    events: [SessionEvent(t: 150, type: .pause), SessionEvent(t: 170, type: .resume)])
            ),
            (
                "portage",
                RawSession.synthetic(
                    sport: .kayak, duration: 420, speed: { t in t < landed ? 2 : t < launched ? 1.3 : 2 },
                    motion: portage.motion, hr: hr.filter { $0.t < 420 })
            ),
            (
                "swell",
                RawSession.synthetic(
                    sport: .canoe, duration: 250, speed: { t in t < drifting ? 1.5 : t < drifting + 100 ? 0.3 : 1.5 },
                    motion: swell.motion, hr: hr.filter { $0.t < 250 })
            ),
        ]
    }

    @Test(arguments: [0.5, 0.0, -0.5])
    func liveMatchesSessionDetail(motionLead: Double) throws {
        for (name, session) in Self.scenes() {
            let selection = try SessionSelection(session: session)
            let detail = StrokeAnalysis(session: session, selection: selection)
            let live = LiveRun(session: session, motionLead: motionLead)
            let metrics = live.engine.snapshot
            let replay = selection.replay.metrics
            #expect(metrics.movingTime == replay.movingTime, "\(name) \(motionLead)")
            #expect(metrics.distance == replay.distance, "\(name) \(motionLead)")
            #expect(metrics.heartRateAverage == replay.heartRateAverage, "\(name) \(motionLead)")
            #expect(metrics.heartRateMax == replay.heartRateMax, "\(name) \(motionLead)")
            #expect(
                live.engine.generatedEvents == selection.replay.events.filter { $0.data?["auto"] == .bool(true) },
                "\(name) \(motionLead)")
            #expect(live.engine.autoPausedIntervals == selection.replay.autoPausedIntervals, "\(name) \(motionLead)")
            #expect(live.liveCount == detail.strokeCount, "\(name) \(motionLead)")
        }
    }

    /// The scenes do exercise the rules: a resume on a rhythm below 0.8 m/s, a portage, and
    /// a manual pause.
    @Test func scenesUseTheRules() throws {
        let scenes = Self.scenes()
        let upstream = try SessionSelection(session: scenes[0].session).replay
        #expect(upstream.events.contains { $0.type == .resume && $0.data?["auto"] == .bool(true) })
        let portage = try SessionSelection(session: scenes[1].session).replay
        #expect(portage.portageIntervals.count == 1)
    }

    /// Without motion (an older phone recording, or motion off), moving time is as before:
    /// GPS alone.
    @Test func withoutMotionMovingTimeFollowsGPS() throws {
        let (session, _) = PaddlingMovingTimeTests.upstream()
        var withoutMotion = session
        withoutMotion.motion = []
        let replay = try SessionSelection(session: withoutMotion).replay
        #expect(replay.autoPausedIntervals == [60...Double.infinity])
        #expect(replay.metrics.movingTime == 60)
    }

    /// A trim cuts the evidence with the samples: no rhythm runs across a cut.
    @Test func aTrimKeepsTheEvidenceOnTheReplayClock() throws {
        let (session, scene) = PaddlingMovingTimeTests.upstream()
        let trim = try SessionTrim(retaining: [10...100, 130...239])
        let selection = try SessionSelection(session: session, trim: trim)
        let analysis = StrokeAnalysis(session: session, selection: selection)
        let truth = scene.cycleTimes.filter { (10...100).contains($0) || (130...239).contains($0) }.count
        #expect(abs(analysis.strokeCount - truth) <= 4, "\(analysis.strokeCount) of \(truth)")
    }

    /// Uneven steps before a walk is found (gaps of 0.40 and 0.72 s in turn, the first too
    /// short for a step, the second a slow step measured to the detector's 40 ms bin) are
    /// part of it.
    @Test func aWalkIsDatedBackOverUnevenSteps() {
        var walking = WalkingRhythm(rules: PaddlingActivity.Rules())
        var t = 0.0
        for index in 0..<40 {
            walking.add(PaddlingActivity.Step(t: t, knownAt: t))
            t += index % 2 == 0 ? 0.4 : 0.72
        }
        #expect(walking.walkingSince(at: t) == nil)
        for _ in 0..<8 {
            walking.add(PaddlingActivity.Step(t: t, knownAt: t))
            t += 0.68
        }
        #expect(walking.walkingSince(at: t - 0.68) == 0)
    }

    /// Jolts a second apart before a walk (the paddle knocking the boat) are not steps: the
    /// walk is not dated back over them.
    @Test func aWalkIsNotDatedBackOverPaddleKnocks() {
        var walking = WalkingRhythm(rules: PaddlingActivity.Rules())
        for t in 0..<45 { walking.add(PaddlingActivity.Step(t: Double(t), knownAt: Double(t))) }
        var t = 45.0
        for _ in 0..<8 {
            walking.add(PaddlingActivity.Step(t: t, knownAt: t))
            t += 0.55
        }
        // Not even the last knock, a missed strike's gap before the first step. Before: 0,
        // the first knock.
        #expect(walking.walkingSince(at: t - 0.55) == 45)
    }

    /// Strikes that keep a run going over missed strikes (gaps of 0.44, 1.00, 0.70 and
    /// 1.00 s in turn, the knocks and jolts of paddling) are not steps leading into a walk
    /// either.
    @Test func aWalkIsNotDatedBackOverMissedStrikes() {
        var walking = WalkingRhythm(rules: PaddlingActivity.Rules())
        let gaps = [0.44, 1.00, 0.70, 1.00]
        var t = 0.0
        for index in 0..<64 {
            walking.add(PaddlingActivity.Step(t: t, knownAt: t))
            t += gaps[index % gaps.count]
        }
        #expect(walking.walkingSince(at: t) == nil)
        let regular = t
        for _ in 0..<8 {
            walking.add(PaddlingActivity.Step(t: t, knownAt: t))
            t += 0.55
        }
        // Before: 30 s earlier, the run's first strike within the look-back.
        #expect(walking.walkingSince(at: t - 0.55) == regular)
    }

    /// However long the uneven steps or irregular strikes before a walk go on, it is dated
    /// back at most `walkingLookback` before its regular strikes.
    @Test func aWalkIsDatedBackAtMostItsLookback() {
        let rules = PaddlingActivity.Rules()
        for gaps in [[0.40, 0.70], [0.45, 0.70]] {
            var walking = WalkingRhythm(rules: rules)
            var t = 0.0
            for index in 0..<120 {
                walking.add(PaddlingActivity.Step(t: t, knownAt: t))
                t += gaps[index % 2]
            }
            #expect(walking.walkingSince(at: t) == nil)
            let regular = t
            for _ in 0..<8 {
                walking.add(PaddlingActivity.Step(t: t, knownAt: t))
                t += 0.55
            }
            // Before: 0, the first strike, 66 s earlier.
            let start = walking.walkingSince(at: t - 0.55)
            #expect(start.map { $0 >= regular - rules.walkingLookback - 1e-9 && $0 < regular } == true, "\(gaps)")
        }
    }

    /// Missed strikes do not keep a walk going: after a walk, jolts a double step apart (the
    /// wrist knocking the boat while paddling on) end it within two of them.
    @Test func missedStrikesDoNotKeepAWalkGoing() {
        var walking = WalkingRhythm(rules: PaddlingActivity.Rules())
        var t = 0.0
        for _ in 0..<8 {
            walking.add(PaddlingActivity.Step(t: t, knownAt: t))
            t += 0.5
        }
        #expect(walking.walkingSince(at: t) == 0)
        // One missed strike keeps it.
        t += 0.5
        walking.add(PaddlingActivity.Step(t: t, knownAt: t))
        #expect(walking.walkingSince(at: t) == 0)
        // Before: every jolt a second apart refreshed the walk, to the end of the session.
        for _ in 0..<60 {
            t += 1
            walking.add(PaddlingActivity.Step(t: t, knownAt: t))
        }
        #expect(walking.walkingSince(at: t) == nil)
    }

    /// A walk found late takes everything since its first strike out of the gate's
    /// reference.
    @Test func theStrokeGateForgetsAWalkFoundLate() {
        var gate = StrokeGate()
        for t in stride(from: 0.0, to: 25, by: 1) { gate.learn(peak: 2, at: t) }
        for t in stride(from: 25.0, to: 45, by: 1) { gate.learn(peak: 10, at: t) }
        #expect(gate.threshold(at: 45) == 0.35 * 10)
        gate.forget(from: 25)
        #expect(gate.threshold(at: 45) == 0.35 * 2)
    }

    /// More swings than the 30-lobe window before the walk is found still leave the earlier
    /// strokes to fall back on once they are forgotten.
    @Test func theStrokeGateFallsBackPastAFullWindowOfSwings() {
        var gate = StrokeGate()
        for t in stride(from: 0.0, to: 40, by: 1) { gate.learn(peak: 2, at: t) }
        for t in stride(from: 40.0, to: 100, by: 0.5) { gate.learn(peak: 10, at: t) }
        #expect(gate.threshold(at: 100) == 0.35 * 10)
        gate.forget(from: 40)
        // Before: nil, the reference was empty and every cycle counted.
        #expect(gate.threshold(at: 100) == 0.35 * 2)
    }
}
