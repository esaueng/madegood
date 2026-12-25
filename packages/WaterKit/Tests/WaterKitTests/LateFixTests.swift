import Foundation
import Testing

@testable import WaterKit

/// A GPS fix reaches the engine up to a second or two after it was measured, so a pause,
/// resume or lap tapped meanwhile gets there first (#230, #271). The live engine must then
/// say what the replay says, which reads the same samples in time order (docs/metrics.md
/// "GPS cleaning"). Synthetic routes head east from (0, 0).
@Suite struct LateFixTests {
    private static func fix(_ t: Double, metres: Double, speed: Double?, course: Double = 90) -> GPSFix {
        let point = Geo.destination(lat: 0, lon: 0, bearing: 90, distance: metres)
        return GPSFix(
            t: t, latitude: point.lat, longitude: point.lon, horizontalAccuracy: 5, speed: speed, course: course,
            courseAccuracy: 5)
    }

    /// 1 Hz fixes from 0 to `end`, the boat's speed at each from `speed`, m/s.
    private static func route(to end: Int, speed: (Double) -> Double) -> [GPSFix] {
        var metres = 0.0
        return (0...end).map { second in
            let t = Double(second)
            if second > 0 { metres += (speed(t - 1) + speed(t)) / 2 }
            return fix(t, metres: metres, speed: speed(t))
        }
    }

    /// The samples in the order the engine gets them: `events` at their own times, and each
    /// fix `delay(t)` after its own, never overtaking the fix before it.
    private static func arrivals(_ fixes: [GPSFix], _ events: [SessionEvent], delay: (Double) -> Double) -> [Sample] {
        var last = 0.0
        var arriving: [(at: Double, sample: Sample)] = events.map { ($0.t, .event($0)) }
        for fix in fixes {
            last = max(last, fix.t + delay(fix.t))
            arriving.append((last, .gps(fix)))
        }
        return arriving.sorted { $0.at < $1.at }.map(\.sample)
    }

    private static func live(_ sport: Sport, _ samples: [Sample]) -> SessionEngine {
        var engine = SessionEngine(sport: sport)
        for sample in samples { engine.ingest(sample) }
        return engine
    }

    private static func replay(_ sport: Sport, _ samples: [Sample], activity: PaddlingActivity? = nil) -> SessionReplay
    {
        var track = Track(sessionId: UUID(), sport: sport, startedAt: Date(timeIntervalSince1970: 0), gps: [])
        for sample in samples {
            switch sample {
            case .gps(let fix): track.gps.append(fix)
            case .hr(let reading): track.hr.append(reading)
            case .event(let event): track.events.append(event)
            default: break
            }
        }
        return SessionReplay(track: track, activity: activity)
    }

    /// Everything both report: totals, speeds, runs, laps, counts, heart rate, and the
    /// automatic pauses and events. Bit for bit.
    private static func expectAgreement(
        _ engine: SessionEngine, _ replay: SessionReplay, _ note: Comment? = nil,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        var (live, detail) = (engine.snapshot, replay.metrics)
        // The replay leaves live sailing out, and nothing is settled for good before the stop.
        (live.sailing, detail.sailing) = (nil, nil)
        (live.settled, detail.settled) = (nil, nil)
        #expect(live == detail, note, sourceLocation: sourceLocation)
        #expect(engine.autoPausedIntervals == replay.autoPausedIntervals, note, sourceLocation: sourceLocation)
        #expect(
            engine.generatedEvents.sorted { $0.t < $1.t } == replay.events.filter { $0.data?["auto"] == .bool(true) },
            note, sourceLocation: sourceLocation)
    }

    // MARK: Pause

    /// #230: 8 m/s, Pause at 16.4 s, and the fix from 16 s comes after it.
    @Test func aFixFromBeforeThePauseCounts() {
        let fixes = Self.route(to: 30) { _ in 8 }
        let events = [SessionEvent(t: 16.4, type: .pause)]
        let samples = Self.arrivals(fixes, events) { _ in 0.6 }
        let engine = Self.live(.motorboating, samples)
        #expect(engine.snapshot.movingTime == 16)
        #expect(abs(engine.snapshot.distance - 128) < 1e-3)
        #expect(engine.snapshot.rejectedFixes == 0)
        #expect(engine.snapshot.pauseState == .manuallyPaused)
        Self.expectAgreement(engine, Self.replay(.motorboating, samples))
    }

    /// The pause takes effect at the tap, not when the late fix comes.
    @Test func thePauseDoesNotWaitForTheFix() {
        var engine = Self.live(.motorboating, Self.route(to: 15) { _ in 8 }.map(Sample.gps))
        engine.ingest(.event(SessionEvent(t: 16.4, type: .pause)))
        #expect(engine.snapshot.pauseState == .manuallyPaused)
        #expect(engine.snapshot.movingTime == 15)
        engine.ingest(.gps(Self.fix(16, metres: 128, speed: 8)))
        #expect(engine.snapshot.pauseState == .manuallyPaused)
        #expect(engine.snapshot.movingTime == 16)
        #expect(engine.snapshot.elapsed == 16.4)
    }

    @Test func severalLateFixesFromBeforeThePauseCount() {
        let fixes = Self.route(to: 30) { 6 + $0 / 10 }
        let events = [SessionEvent(t: 16.4, type: .pause), SessionEvent(t: 25.2, type: .resume)]
        let samples = Self.arrivals(fixes, events) { _ in 4.1 }
        let engine = Self.live(.motorboating, samples)
        // 0–16 s and 26–30 s.
        #expect(engine.snapshot.movingTime == 20)
        Self.expectAgreement(engine, Self.replay(.motorboating, samples))
    }

    /// The replay reads a fix before an event at the same time.
    @Test func aFixAtTheTimeOfTheEventComesBeforeIt() {
        let fixes = Self.route(to: 30) { 6 + $0 / 10 }
        let events = [SessionEvent(t: 16, type: .pause), SessionEvent(t: 22, type: .resume)]
        let samples = Self.arrivals(fixes, events) { _ in 0.5 }
        let paused = samples.filter { $0.t < 22 }
        #expect(Self.live(.motorboating, paused).snapshot.movingTime == 16)
        let engine = Self.live(.motorboating, samples)
        // 0–16 s and, from the first fix after the resume, 23–30 s.
        #expect(engine.snapshot.movingTime == 23)
        Self.expectAgreement(engine, Self.replay(.motorboating, samples))
    }

    /// #271: a windsurfer stops at 16 s and pauses at 17 s; the fixes that show the stop come
    /// after the pause. The runs, which the run callouts speak, must be session detail's.
    @Test func runsAgreeWhenTheStopComesAfterThePause() throws {
        // A run, a stop at 40 s, a short run, and its stop just before the pause.
        let fixes = Self.route(to: 90) { t in
            switch t {
            case ..<40: 9
            case ..<44: 0.4
            case ..<60: 10
            case ..<64: 0.4
            default: 9
            }
        }
        let events = [SessionEvent(t: 63.2, type: .pause), SessionEvent(t: 70.2, type: .resume)]
        for delay in [0.4, 1.4, 2.4, 3.4, 9.4] {
            let samples = Self.arrivals(fixes, events) { _ in delay }
            let engine = Self.live(.windsurfing, samples)
            let replay = Self.replay(.windsurfing, samples)
            #expect(try #require(replay.metrics.speedCategories).runs.count == 2)
            Self.expectAgreement(engine, replay, "delay \(delay)")
        }
    }

    // MARK: Resume

    /// The reverse case: Resume overtakes the fixes from the end of the pause. They stay
    /// paused, and the first fix after the resume starts afresh.
    @Test func fixesFromThePauseStayPausedAfterTheResume() {
        let fixes = Self.route(to: 30) { $0 <= 10 || $0 >= 20 ? 8 : 15 }
        let events = [SessionEvent(t: 10.5, type: .pause), SessionEvent(t: 20.5, type: .resume)]
        let samples = Self.arrivals(fixes, events) { $0 > 15 ? 3.2 : 0 }
        let engine = Self.live(.motorboating, samples)
        // 0–10 s and 21–30 s.
        #expect(engine.snapshot.movingTime == 19)
        #expect(engine.snapshot.maxSpeed2s == 8)
        Self.expectAgreement(engine, Self.replay(.motorboating, samples))
    }

    /// Pause and Resume both overtake the same fixes, some from before, in and after the pause.
    @Test func aPauseAndAResumeCanBothOvertakeFixes() {
        let fixes = Self.route(to: 30) { _ in 8 }
        let events = [
            SessionEvent(t: 10.5, type: .pause), SessionEvent(t: 12.5, type: .resume),
            SessionEvent(t: 13.2, type: .lap),
            SessionEvent(t: 15.5, type: .pause), SessionEvent(t: 15.8, type: .resume),
        ]
        let samples = Self.arrivals(fixes, events) { $0 > 8 && $0 < 20 ? 7.7 : 0.3 }
        let engine = Self.live(.motorboating, samples)
        // 0–10, 13–15 and 16–30 s.
        #expect(engine.snapshot.movingTime == 26)
        #expect(engine.snapshot.laps.map(\.end) == [13.2])
        Self.expectAgreement(engine, Self.replay(.motorboating, samples))
    }

    // MARK: What a late fix decides

    /// The fix that confirms an auto-pause comes after a manual pause: it is dated back all
    /// the same, and recorded.
    @Test func aLateFixCanConfirmAnAutoPause() {
        let fixes = Self.route(to: 40) { $0 < 10 ? 1.5 : 0.1 }
        let events = [SessionEvent(t: 20.3, type: .pause)]
        let samples = Self.arrivals(fixes, events) { _ in 0.7 }
        let engine = Self.live(.kayak, samples)
        #expect(engine.snapshot.movingTime == 10)
        #expect(engine.generatedEvents.map(\.t) == [10])
        Self.expectAgreement(engine, Self.replay(.kayak, samples))
    }

    /// Until the next fix, a late one can still date an auto-pause back over time already
    /// counted, so a pause settles nothing (`SettledTotals`).
    @Test func aPauseSettlesNothingALateFixCanTakeBack() throws {
        var profile = SportProfile.standard(for: .kayak)
        profile.transport = nil
        profile.activity = nil
        var engine = SessionEngine(profile: profile)
        let fixes = Self.route(to: 30) { $0 < 10 ? 1.5 : 0.1 }
        for fix in fixes[...19] { engine.ingest(.gps(fix)) }
        engine.ingest(.event(SessionEvent(t: 20.3, type: .pause)))
        let settled = try #require(engine.snapshot.settled)
        engine.ingest(.gps(fixes[20]))
        #expect(engine.snapshot.movingTime == 10)
        #expect(settled.movingTime <= engine.snapshot.movingTime)
        #expect(settled.distance <= engine.snapshot.distance)
    }

    /// Motion found while the pause waits for its late fixes is there when they come.
    @Test func motionEvidenceAfterThePauseReachesALateFix() {
        // Paddling upstream: below the pause speed from 10 s, on a stroke rhythm from 12 s.
        let fixes = Self.route(to: 40) { $0 < 10 ? 1.5 : 0.3 }
        let cycles = (12...40).map {
            PaddlingActivity.Cycle(t: Double($0), period: $0 == 12 ? nil : 1, knownAt: Double($0) + 0.5)
        }
        let events = [SessionEvent(t: 17.2, type: .pause), SessionEvent(t: 30.2, type: .resume)]
        let samples = Self.arrivals(fixes, events) { $0 > 14 && $0 < 18 ? 7 : 0 }
        var engine = SessionEngine(sport: .canoe)
        var handed = 0
        // As the recorder hands it over: what the motion shows by each sample's arrival.
        var now = 0.0
        for sample in samples {
            now = max(now, sample.t)
            let new = cycles[handed...].prefix { $0.knownAt <= now }
            handed += new.count
            engine.ingest(activity: PaddlingActivity(cycles: Array(new)))
            engine.ingest(sample)
        }
        #expect(engine.snapshot.movingTime == 26)
        Self.expectAgreement(engine, Self.replay(.canoe, samples, activity: PaddlingActivity(cycles: cycles)))
    }

    /// A late fix that is not after the last one is out of order among the fixes themselves:
    /// it counts for nothing, and does not push the GPS filter toward a new anchor.
    @Test func aRepeatedFixAfterThePauseChangesNothing() {
        var engine = Self.live(.motorboating, Self.route(to: 15) { _ in 8 }.map(Sample.gps))
        engine.ingest(.event(SessionEvent(t: 15.4, type: .pause)))
        for _ in 0..<6 { engine.ingest(.gps(Self.fix(15, metres: 120, speed: 8))) }
        engine.ingest(.event(SessionEvent(t: 15.6, type: .resume)))
        for t in 16...18 { engine.ingest(.gps(Self.fix(Double(t), metres: 8 * Double(t), speed: 8))) }
        #expect(engine.snapshot.movingTime == 17)
        #expect(engine.snapshot.rejectedFixes == 6)
    }

    // MARK: Without GPS

    /// Heart rate goes on for hours after a tap with no fix: the samples kept for a late fix
    /// stay few, and a tap later on can still be overtaken.
    @Test func samplesKeptForALateFixStayFewWithoutGPS() {
        let start = Self.route(to: 15) { _ in 8 }
        for tap in [EventType.lap, .pause] {
            var samples = start.map(Sample.gps) + [.event(SessionEvent(t: 15.4, type: tap))]
            samples += (16...7_200).map { .hr(HRSample(t: Double($0), bpm: 120)) }
            var engine = SessionEngine(sport: .motorboating)
            var most = 0
            for sample in samples {
                engine.ingest(sample)
                most = max(most, engine.samplesKeptForALateFix)
            }
            #expect(most > 200 && most <= 301)
            #expect(engine.samplesKeptForALateFix == 0)

            // GPS is back; the fix from 7,203 s comes after the tap at 7,203.4 s.
            samples += (7_201...7_202).map { .gps(Self.fix(Double($0), metres: 8 * Double($0), speed: 8)) }
            samples += [
                .event(SessionEvent(t: 7_203.4, type: .resume)),
                .gps(Self.fix(7_203, metres: 8 * 7_203, speed: 8)),
                .gps(Self.fix(7_204, metres: 8 * 7_204, speed: 8)),
            ]
            Self.expectAgreement(
                Self.live(.motorboating, samples), Self.replay(.motorboating, samples), "\(tap)")
        }
    }

    /// From the review of #438: an old tap going must not take one just made with it. The lap
    /// at 15.4 s is too old at 315.5 s, the pause at 315.2 s is not.
    @Test func anOldTapDoesNotTakeARecentOneWithIt() {
        let start = Self.route(to: 15) { _ in 8 }.map(Sample.gps)
        let heartRate = (16...315).map { Sample.hr(HRSample(t: Double($0), bpm: 120)) }
        let late = [315, 316].map { Sample.gps(Self.fix(Double($0), metres: 8 * Double($0), speed: 8)) }
        for next in [Sample.hr(HRSample(t: 315.5, bpm: 120)), .event(SessionEvent(t: 315.5, type: .lap))] {
            let samples =
                start + [.event(SessionEvent(t: 15.4, type: .lap))] + heartRate
                + [.event(SessionEvent(t: 315.2, type: .pause)), next] + late
            let engine = Self.live(.motorboating, samples)
            #expect(engine.snapshot.movingTime == 315)
            Self.expectAgreement(engine, Self.replay(.motorboating, samples), "\(next)")
        }
    }

    /// Readings that repeat an old time are dropped by the session clock.
    @Test func readingsWithAnOldTimeDoNotPileUp() {
        var engine = Self.live(.motorboating, Self.route(to: 15) { _ in 8 }.map(Sample.gps))
        engine.ingest(.event(SessionEvent(t: 15.4, type: .pause)))
        for t in 16...2_000 {
            engine.advance(to: Double(t))
            engine.ingest(.hr(HRSample(t: 16, bpm: 120)))
        }
        #expect(engine.samplesKeptForALateFix == 0)
    }

    /// Seeded sessions with GPS outages and taps at any time in them, on either side of the
    /// limit, each overtaking the fixes of the last seconds before it.
    @Test func seededOutagesAgree() {
        var random = SplitMix(state: 438)
        for seed in 0..<60 {
            let sport = Sport.allCases[seed % Sport.allCases.count]
            let all = Self.route(to: 1_500) { _ in sport.isPaddling ? 2 : 9 }
            var gpsFrom = 20.0
            var fixes = Array(all[...20])
            while let back = Optional(gpsFrom + Double.random(in: 200...500, using: &random)), back < 1_450 {
                fixes += all[Int(back)...Int(back) + 20]
                gpsFrom = (back + 20).rounded(.down)
            }
            var events: [SessionEvent] = []
            var t = 0.0
            while true {
                t += Double.random(in: 0.2...150, using: &random)
                guard t < 1_490 else { break }
                events.append(
                    SessionEvent(t: t, type: [.pause, .resume, .resume, .lap].randomElement(using: &random)!))
            }
            let delays = all.map { _ in Double.random(in: 0...5, using: &random) }
            var samples = Self.arrivals(fixes, events) { delays[Int($0)] }
            for t in stride(from: 1_490, through: 5, by: -5) {
                let index = samples.firstIndex { $0.t > Double(t) } ?? samples.endIndex
                samples.insert(.hr(HRSample(t: Double(t) - 0.5, bpm: 100 + Double(t % 40))), at: index)
            }
            samples.append(.event(SessionEvent(t: 1_510, type: .stop)))
            Self.expectAgreement(Self.live(sport, samples), Self.replay(sport, samples), "seed \(seed), \(sport)")
        }
    }

    // MARK: Any order

    /// Seeded sessions of every sport: fixes up to 6 s late, still in their own order, among
    /// pauses, resumes, laps, marks and heart rate, some at the very time of a fix.
    @Test func seededSessionsAgree() {
        var random = SplitMix(state: 230)
        for seed in 0..<300 {
            let sport = Sport.allCases[seed % Sport.allCases.count]
            let cruise = sport.isPaddling ? 2.0 : 9.0
            var speeds: [Double] = []
            while speeds.count < 151 {
                let speed = [0.1, cruise, cruise * 1.2, sport.isPaddling ? 10 : 0.4].randomElement(using: &random)!
                speeds += Array(repeating: speed, count: Int.random(in: 5...30, using: &random))
            }
            let fixes = Self.route(to: 150) { speeds[Int($0)] }
            var events: [SessionEvent] = []
            var t = 0.0
            while true {
                t += Double.random(in: 0.2...25, using: &random)
                if Bool.random(using: &random) { t.round() }
                guard t < 150 else { break }
                events.append(
                    SessionEvent(
                        t: t, type: [.pause, .pause, .resume, .resume, .lap, .mark].randomElement(using: &random)!))
            }
            let delays = fixes.map { _ in Double.random(in: 0...6, using: &random) }
            var samples = Self.arrivals(fixes, events) { delays[Int($0)] }
            for t in stride(from: 150, through: 5, by: -5) {
                let index = samples.firstIndex { $0.t > Double(t) } ?? samples.endIndex
                samples.insert(.hr(HRSample(t: Double(t) - 0.5, bpm: 100 + Double(t % 40))), at: index)
            }
            samples.append(.event(SessionEvent(t: 157, type: .stop)))
            Self.expectAgreement(Self.live(sport, samples), Self.replay(sport, samples), "seed \(seed), \(sport)")
        }
    }

    private struct SplitMix: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }
}
