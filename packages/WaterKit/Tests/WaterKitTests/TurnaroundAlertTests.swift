import Foundation
import Testing

@testable import WaterKit

/// The turnaround alert (docs/metrics.md "Turnaround alert"): the twelve regression scenarios
/// from issue #273 (auto-pause off unless noted), the repeat rules, and property tests that the
/// alert fails early, never late.
@Suite struct TurnaroundAlertTests {
    /// A fake origin in open water, as the demo uses (no real location).
    static let launch = (lat: 10.0, lon: -30.0)
    static let thirtyMinutes = 1800.0

    /// One second of a synthetic outing: the true speed over (t − 1, t] along `bearing`, the
    /// Doppler reading at t (nil: untrusted), and whether the user has paused by hand.
    struct Second {
        var speed: Double
        var reading: Double?
        var paused = false
        var bearing = 90.0

        static func moving(_ speed: Double, reading: Double? = nil) -> Second {
            Second(speed: speed, reading: reading ?? speed)
        }
        static func still(reading: Double = 0) -> Second { Second(speed: 0, reading: reading) }
    }

    static func moving(_ speed: Double, _ seconds: Int) -> [Second] {
        Array(repeating: .moving(speed), count: seconds)
    }
    static func still(_ seconds: Int, reading: (Int) -> Double = { _ in 0 }) -> [Second] {
        (0..<seconds).map { .still(reading: reading($0)) }
    }

    /// The true track: the position and distance to launch at each whole second (t = 0 is
    /// launch).
    struct Track {
        var points: [(lat: Double, lon: Double)]
        var distances: [Double]

        init(_ seconds: [Second]) {
            var point = TurnaroundAlertTests.launch
            points = [point]
            distances = [0]
            for second in seconds {
                if second.speed > 0 {
                    point = Geo.destination(
                        lat: point.lat, lon: point.lon, bearing: second.bearing, distance: second.speed)
                }
                points.append(point)
                distances.append(
                    Geo.distance(
                        lat1: point.lat, lon1: point.lon, lat2: TurnaroundAlertTests.launch.lat,
                        lon2: TurnaroundAlertTests.launch.lon))
            }
        }
    }

    struct Run {
        /// Session times the alert fired.
        var alerts: [Double] = []
        /// The status after each check, by whole second.
        var statuses: [Int: TurnaroundAlert.Status] = [:]
        /// Whole seconds a fix was fed.
        var fixTimes: [Int] = []
        var first: Double? { alerts.first }
    }

    /// Feeds the outing to an alert: a fix at each second `hasFix` keeps (always at t = 0),
    /// with the engine's moving time as it counts it (nothing for a step that touches a
    /// manual pause, and nothing for one longer than the gap limit), and a check after each
    /// fix and each second when `ticks` (fix times only otherwise).
    static func simulate(
        _ seconds: [Second], budget: Double = thirtyMinutes, config: TurnaroundAlert.Config = .init(),
        hasFix: (Int) -> Bool = { _ in true }, ticks: Bool = true,
        dismissAt: Int? = nil, suppressedAt: (Int) -> Bool = { _ in false }
    ) -> Run {
        let track = Track(seconds)
        var alert = TurnaroundAlert(budget: budget, config: config)!
        var run = Run()
        var movingTime = 0.0
        var previousFix = 0
        for t in 0...seconds.count {
            let second = t == 0 ? Second.still() : seconds[t - 1]
            if t == 0 || hasFix(t) {
                if t > 0 {
                    let dt = t - previousFix
                    let touchesPause = (previousFix...t).contains { $0 > 0 && seconds[$0 - 1].paused }
                    if dt <= 5, !touchesPause { movingTime += Double(dt) }
                }
                let point = track.points[t]
                alert.ingest(
                    GPSFix(
                        t: Double(t), latitude: point.lat, longitude: point.lon, horizontalAccuracy: 5,
                        speed: second.reading ?? -1, speedAccuracy: second.reading == nil ? nil : 0.3,
                        course: second.bearing, courseAccuracy: 5),
                    pauseState: second.paused ? .manuallyPaused : .moving, movingTime: movingTime)
                previousFix = t
                run.fixTimes.append(t)
            } else if !ticks {
                continue
            }
            if t == dismissAt { alert.dismiss() }
            if alert.check(at: Double(t), suppressed: suppressedAt(t)) { run.alerts.append(Double(t)) }
            run.statuses[t] = alert.status(at: Double(t))
        }
        return run
    }

    /// The moving-pace reference: the expected times in issue #273 come from it. The factor ×
    /// the mean true speed over the seconds under way, away from launch, in the trailing window
    /// (rests left out), or the last such mean when the window has none; due at the first
    /// second where t + distance / that reaches the budget. It never predicts a rest.
    static func movingPace(
        _ seconds: [Second], budget: Double = thirtyMinutes, config: TurnaroundAlert.Config = .init()
    ) -> (due: [Int: Bool], first: Int?) {
        let track = Track(seconds)
        var due: [Int: Bool] = [:]
        var first: Int?
        var lastMean: Double?
        for t in 1...seconds.count {
            let start = max(1, t - Int(config.window) + 1)
            var time = 0.0
            var distance = 0.0
            for s in start...t where track.distances[s] > config.atLaunchRadius && seconds[s - 1].speed > 0 {
                time += 1
                distance += seconds[s - 1].speed
            }
            if time > 0 { lastMean = distance / time }
            guard track.distances[t] > config.atLaunchRadius, let mean = lastMean else {
                due[t] = false
                continue
            }
            let isDue = Double(t) + track.distances[t] / (config.factor * mean) >= budget
            due[t] = isDue
            if isDue, first == nil { first = t }
        }
        return (due, first)
    }

    static func mmss(_ t: Double?) -> String {
        guard let t else { return "never" }
        return String(format: "%d:%02d", Int(t) / 60, Int(t) % 60)
    }

    // MARK: The twelve scenarios (#273)

    /// 1. 190 m at 1 m/s, then still: the moving-pace reference alerts at about 26 min. The rest
    /// counts as stopped, so this alerts earlier, at 11:04, and keeps a time home all along.
    @Test func scenario01StillAfter190Metres() throws {
        let outing = Self.moving(1, 190) + Self.still(1700)
        let run = Self.simulate(outing)
        let reference = try #require(Self.movingPace(outing).first)
        #expect(abs(Double(reference) - 1562) <= 2)  // "about 26 min"
        let first = try #require(run.first)
        #expect(first <= Double(reference))
        #expect(abs(first - 664) <= 2)
        // Every check away from launch had a time home.
        #expect(run.statuses.values.filter { !$0.isAtLaunch }.allSatisfy { $0.timeHome != nil })
    }

    /// 2. A manual pause between fixes (fix at 56 s, resume at 60.9 s, next fix at 61 s)
    /// credits no paused time, through the real engine.
    @Test func scenario02APauseBetweenFixesCreditsNoPausedTime() throws {
        var profile = SportProfile.standard(for: .kayak)
        profile.autoPause.enabled = false
        var engine = SessionEngine(profile: profile)
        var alert = try #require(TurnaroundAlert(budget: Self.thirtyMinutes))
        var point = Self.launch
        func feed(_ t: Double, speed: Double) {
            let fix = GPSFix(
                t: t, latitude: point.lat, longitude: point.lon, horizontalAccuracy: 5, speed: speed,
                speedAccuracy: 0.3, course: 90, courseAccuracy: 5)
            let before = engine.snapshot.acceptedFixes
            engine.ingest(.gps(fix))
            if engine.snapshot.acceptedFixes > before {
                alert.ingest(fix, pauseState: engine.snapshot.pauseState, movingTime: engine.snapshot.movingTime)
            }
        }
        feed(0, speed: 2)
        for t in 1...56 {
            point = Geo.destination(lat: point.lat, lon: point.lon, bearing: 90, distance: 2)
            feed(Double(t), speed: 2)
        }
        let before = try #require(alert.returnSpeed(at: 56))
        engine.ingest(.event(SessionEvent(t: 56.1, type: .pause)))
        engine.ingest(.event(SessionEvent(t: 60.9, type: .resume)))
        point = Geo.destination(lat: point.lat, lon: point.lon, bearing: 90, distance: 2)
        feed(61, speed: 2)
        let after = try #require(alert.returnSpeed(at: 61))
        // Away from 25 s (50 m). Before: 31 s away, all credited at 2 m/s, × 0.8.
        #expect(abs(before - 1.6) < 1e-9)
        // After: the 5 s step across the pause counts as stopped: 31 × 2 / 36 × 0.8.
        #expect(abs(after - 0.8 * 62 / 36) < 1e-9)
    }

    /// 3. A steady 0.4 m/s SUP alerts at about 13:20 (distance 0.4 t over 0.32 m/s).
    @Test func scenario03SteadySUP() throws {
        let run = Self.simulate(Self.moving(0.4, 1800))
        let first = try #require(run.first)
        #expect(abs(first - 800) <= 2)
        #expect(first <= Double(try #require(Self.movingPace(Self.moving(0.4, 1800)).first)))
    }

    /// 4. Still after 64 m at 0.4 m/s, Doppler alternating 0.10 / 0.21 m/s: no later than 26:40.
    @Test func scenario04JitterAfterASlowPaddle() throws {
        let outing = Self.moving(0.4, 160) + Self.still(1700) { $0.isMultiple(of: 2) ? 0.10 : 0.21 }
        let run = Self.simulate(outing)
        let first = try #require(run.first)
        #expect(first <= 1600)
        // The time home never shrinks below what it was when the paddler stopped.
        let atStop = try #require(run.statuses[160]?.timeHome)
        #expect((161...outing.count).allSatisfy { (run.statuses[$0]?.timeHome ?? 0) >= atStop - 1e-9 })
    }

    static func stopAndGo(cycles: Int, startStill: Bool = false) -> [Second] {
        let cycle = Self.moving(0.30, 12) + Self.moving(0.10, 20)
        let still = Self.moving(0.10, 20) + Self.moving(0.30, 12)
        return Array((0..<cycles).map { _ in startStill ? still : cycle }.joined())
    }

    /// 5. Stop-and-go, 12 s at 0.30 m/s then 20 s at 0.10 m/s: no later than 26:15, or 25:30
    /// starting from the still part.
    @Test func scenario05StopAndGo() throws {
        let fromPaddling = try #require(Self.simulate(Self.stopAndGo(cycles: 60)).first)
        #expect(fromPaddling <= 26 * 60 + 15)
        let fromStill = try #require(Self.simulate(Self.stopAndGo(cycles: 60, startStill: true)).first)
        #expect(fromStill <= 25 * 60 + 30)
    }

    /// 6. A 5 s push-off at 2 m/s, then that stop-and-go: no later than 23:10.
    @Test func scenario06PushOffThenStopAndGo() throws {
        let first = try #require(Self.simulate(Self.moving(2, 5) + Self.stopAndGo(cycles: 60)).first)
        #expect(first <= 23 * 60 + 10)
    }

    /// Fixes every `interval` s through a real engine (auto-pause on, as the sport has it).
    static func throughTheEngine(
        speed: Double, interval: Double, duration: Double, untrustedUntil: Double = -1,
        budget: Double = thirtyMinutes, sport: Sport = .kayak
    ) -> [Double] {
        var engine = SessionEngine(sport: sport)
        var alert = TurnaroundAlert(budget: budget)!
        var point = launch
        var alerts: [Double] = []
        var t = 0.0
        while t <= duration {
            let trusted = t > untrustedUntil
            let fix = GPSFix(
                t: t, latitude: point.lat, longitude: point.lon, horizontalAccuracy: 5,
                speed: trusted ? speed : -1, speedAccuracy: trusted ? 0.3 : nil, course: 0, courseAccuracy: 5)
            let before = engine.snapshot.acceptedFixes
            engine.ingest(.gps(fix))
            if engine.snapshot.acceptedFixes > before {
                alert.ingest(fix, pauseState: engine.snapshot.pauseState, movingTime: engine.snapshot.movingTime)
            }
            if alert.check(at: t) { alerts.append(t) }
            t += interval
            point = Geo.destination(lat: point.lat, lon: point.lon, bearing: 0, distance: speed * interval)
        }
        return alerts
    }

    /// 7. Good fixes every 6 s, longer than the engine's 5 s gap limit: the alert still fires,
    /// under way (bridged by the engine) and paddling slowly (not bridged), and no later than
    /// at 1 Hz.
    @Test func scenario07ASixSecondCadenceStillFires() throws {
        for speed in [2.0, 0.4] {
            let six = try #require(Self.throughTheEngine(speed: speed, interval: 6, duration: 1800).first)
            let one = try #require(Self.throughTheEngine(speed: speed, interval: 1, duration: 1800).first)
            #expect(six <= one)
            // Each reading stands for at most 5 s of each 6 s step: 5/6 of the speed.
            #expect(six >= 600)
        }
    }

    /// 8. A steady 0.10 m/s out and back: no later than 15:00, and turning at the alert gets
    /// home within the budget.
    @Test func scenario08SteadySlowestOutAndBack() throws {
        let first = try #require(Self.simulate(Self.moving(0.10, 1800)).first)
        #expect(first <= 900)
        let out = Self.Track(Self.moving(0.10, Int(first))).distances.last ?? 0
        #expect(first + out / 0.10 <= Self.thirtyMinutes)
    }

    /// 9. Seeded random 0–0.3 m/s jitter at rest: the estimate persists and does not grow
    /// optimistic.
    @Test func scenario09RandomJitterAtRest() throws {
        for seed: UInt64 in [1, 7, 42, 273, 2026] {
            var random = SeededGenerator(state: seed)
            let outing = Self.moving(0.4, 160) + Self.still(1700) { _ in Double.random(in: 0...0.3, using: &random) }
            let run = Self.simulate(outing)
            let atStop = try #require(run.statuses[160]?.timeHome)
            for t in 161...outing.count {
                let status = try #require(run.statuses[t])
                let timeHome = try #require(status.timeHome)
                #expect(timeHome >= atStop - 1e-9)
            }
            #expect(try #require(run.first) <= 1600)
        }
    }

    /// 10. A sustained 0.26 m/s bias at rest only makes the alert earlier than the moving-pace
    /// reference, and the time home only longer than when the boat stopped.
    @Test func scenario10BiasAtRest() throws {
        for travel in [Self.moving(1, 190), Self.moving(0.4, 160)] {
            let outing = travel + Self.still(1700) { _ in 0.26 }
            let run = Self.simulate(outing)
            let reference = try #require(Self.movingPace(outing).first)
            #expect(try #require(run.first) <= Double(reference))
            let atStop = try #require(run.statuses[travel.count]?.timeHome)
            #expect(
                (travel.count...outing.count).allSatisfy { (run.statuses[$0]?.timeHome ?? 0) >= atStop - 1e-9 })
        }
    }

    /// 11. A motorboat at 10 m/s with unusable Doppler for the first 40 s: no near-immediate
    /// alert (the time before the first trusted reading is left out), and still one by the
    /// moving-pace time.
    @Test func scenario11MotorboatWithoutDopplerAtFirst() throws {
        let alerts = Self.throughTheEngine(speed: 10, interval: 1, duration: 1800, untrustedUntil: 40, sport: .motorboating)
        let first = try #require(alerts.first)
        #expect(first >= 600)
        #expect(first <= 800 + 1)
    }

    /// 12. No nuisance alert in the first 15 min of a slow start on a 30 min budget: ten
    /// minutes rigging at launch with jitter, or five minutes at 0.2 m/s, before paddling on.
    @Test func scenario12NoNuisanceOnASlowStart() throws {
        var random = SeededGenerator(state: 12)
        let rigging =
            Self.still(600) { _ in Double.random(in: 0...0.3, using: &random) } + Self.moving(0.4, 1200)
        let slow = Self.moving(0.2, 300) + Self.moving(1, 1500)
        for outing in [rigging, slow] {
            let run = Self.simulate(outing)
            let first = try #require(run.first)
            #expect(first >= 900)
            #expect(first <= Double(try #require(Self.movingPace(outing).first)))
        }
    }

    // MARK: Repeats, dismissal and heading home

    /// While over budget the alert repeats every 5 min.
    @Test func repeatsWhileOverBudget() throws {
        let run = Self.simulate(Self.moving(1, 190) + Self.still(1700))
        let first = try #require(run.first)
        #expect(run.alerts == stride(from: first, through: 1890, by: 300).map { $0 })
    }

    /// A dismissal stops the repeats while the margin stays short.
    @Test func dismissalStopsTheRepeats() throws {
        let run = Self.simulate(Self.moving(1, 190) + Self.still(1700), dismissAt: 700)
        #expect(run.alerts.count == 1)
    }

    /// A dismissal holds until the margin recovers to 5 min, then the alert can fire again.
    @Test func aDismissalRearmsWhenTheMarginRecovers() throws {
        var alert = try #require(TurnaroundAlert(budget: 3600))
        var point = Self.launch
        func fix(_ t: Int, speed: Double) {
            point = Geo.destination(lat: point.lat, lon: point.lon, bearing: 90, distance: speed)
            alert.ingest(
                GPSFix(
                    t: Double(t), latitude: point.lat, longitude: point.lon, horizontalAccuracy: 5, speed: speed,
                    speedAccuracy: 0.3),
                pauseState: .moving, movingTime: Double(t))
        }
        alert.ingest(
            GPSFix(t: 0, latitude: point.lat, longitude: point.lon, horizontalAccuracy: 5, speed: 0, speedAccuracy: 0.3),
            pauseState: .moving, movingTime: 0)
        var fired: [Int] = []
        // 200 m out, then a 15 min rest: due. Dismissed at once.
        for t in 1...200 { fix(t, speed: 1) }
        for t in 201...1100 {
            fix(t, speed: 0)
            if alert.check(at: Double(t)) { fired.append(t) }
            if fired.count == 1, !alert.isDismissed { alert.dismiss() }
        }
        #expect(fired.count == 1)
        // Paddling on fast refills the mean: the margin recovers past 5 min, then falls again
        // as the distance grows.
        for t in 1101...3600 {
            fix(t, speed: 3)
            if alert.check(at: Double(t)) { fired.append(t) }
        }
        #expect(fired.count >= 2)
        #expect(!alert.isDismissed)
    }

    /// Clearly heading home (50 m closer than at the last alert) skips the repeat; stalling
    /// brings it back.
    @Test func headingHomeSkipsTheRepeat() throws {
        // 190 m out, a long rest (due), then back at 0.2 m/s: 60 m per 5 min.
        let back = (0..<600).map { _ in Second(speed: 0.2, reading: 0.2, bearing: 270) }
        let outing = Self.moving(1, 190) + Self.still(500) + back
        let run = Self.simulate(outing)
        let first = try #require(run.first)
        #expect(first < 690)
        let later = run.alerts.filter { $0 > 690 + 1 }
        // Within the first 5 min of heading back it may repeat once (less than 50 m closed);
        // after that it is quiet.
        #expect(later.allSatisfy { $0 <= 690 + 300 })
        // Stalling while still over budget brings the repeats back.
        let stall = Self.simulate(Self.moving(1, 190) + Self.still(500) + Array(back.prefix(120)) + Self.still(900))
        #expect(stall.alerts.filter { $0 > 690 + 300 }.count >= 2)
    }

    /// Something more urgent (a man-overboard mark) holds the alert back without using up a
    /// repeat; it fires at the first check after.
    @Test func suppressedChecksHoldTheAlertBack() throws {
        let run = Self.simulate(Self.moving(1, 190) + Self.still(1700), suppressedAt: { $0 < 900 })
        #expect(run.first == 900)
    }

    /// Back at launch there is no alert, and a dismissal ends: the next outing alerts again.
    @Test func backAtLaunchEndsTheOuting() throws {
        let home = (0..<200).map { _ in Second(speed: 1, reading: 1, bearing: 270) }
        let outing =
            Self.moving(1, 190) + Self.still(600) + home + Self.still(300) + Self.moving(1, 190)
            + Self.still(1700)
        let run = Self.simulate(outing, budget: 7200, dismissAt: 700)
        let atLaunch = run.statuses.filter { $0.key > 990 && $0.key < 1290 }
        #expect(atLaunch.values.allSatisfy { $0.isAtLaunch && !$0.isDue })
        #expect(run.alerts.contains { $0 > 1290 })
    }

    /// Off without a budget; a budget not positive and finite is off.
    @Test func offWithoutABudget() {
        #expect(TurnaroundAlert(budget: nil) == nil)
        #expect(TurnaroundAlert(budget: 0) == nil)
        #expect(TurnaroundAlert(budget: -60) == nil)
        #expect(TurnaroundAlert(budget: .infinity) == nil)
        #expect(TurnaroundAlert(budget: .nan) == nil)
    }

    /// Without any fix the boat could be anywhere: the alert fires at the budget.
    @Test func withoutAFixItFiresAtTheBudget() throws {
        var alert = try #require(TurnaroundAlert(budget: 600))
        let early = alert.check(at: 599)
        let atBudget = alert.check(at: 600)
        #expect(!early)
        #expect(atBudget)
    }

    /// When fixes stop away from launch, the time since the last one counts as stopped and
    /// the distance carries on at the last reading: the alert still fires.
    @Test func lostFixesStillAlert() throws {
        let outing = Self.moving(1, 300) + Self.moving(1, 1500)
        let run = Self.simulate(outing, hasFix: { $0 <= 300 })
        let first = try #require(run.first)
        let full = try #require(Self.simulate(outing).first)
        #expect(first <= full)
    }

    /// Invalid and out-of-order fixes are ignored.
    @Test func invalidFixesAreIgnored() throws {
        var alert = try #require(TurnaroundAlert(budget: 600))
        alert.ingest(GPSFix(t: 10, latitude: 10, longitude: 20, horizontalAccuracy: 5), pauseState: .moving, movingTime: 0)
        alert.ingest(GPSFix(t: 5, latitude: 11, longitude: 20, horizontalAccuracy: 5), pauseState: .moving, movingTime: 0)
        alert.ingest(GPSFix(t: 11, latitude: .nan, longitude: 20), pauseState: .moving, movingTime: 1)
        alert.ingest(GPSFix(t: 12, latitude: 95, longitude: 20), pauseState: .moving, movingTime: 2)
        #expect(alert.status(at: 12).isAtLaunch)
    }

    // MARK: Fails early: property tests

    /// A random outing: legs under way (0.3–3 m/s, 60–600 s, a random heading) and rests
    /// (10–600 s) whose Doppler reads 0, a steady 0.26 m/s bias, or 0–0.3 m/s jitter.
    /// Some seconds are paused by hand, and some readings are untrusted.
    static func randomOuting(_ random: inout SeededGenerator, duration: Int = 5400) -> [Second] {
        var seconds: [Second] = []
        var heading = Double.random(in: 0..<360, using: &random)
        while seconds.count < duration {
            if Bool.random(using: &random) {
                let speed = Double.random(in: 0.3...3, using: &random)
                heading = (heading + Double.random(in: -60...60, using: &random)).truncatingRemainder(dividingBy: 360)
                for _ in 0..<Int.random(in: 60...600, using: &random) {
                    seconds.append(Second(speed: speed, reading: speed, bearing: heading))
                }
            } else {
                let kind = Int.random(in: 0..<3, using: &random)
                for _ in 0..<Int.random(in: 10...600, using: &random) {
                    let reading =
                        switch kind {
                        case 0: 0.0
                        case 1: 0.26
                        default: Double.random(in: 0...0.3, using: &random)
                        }
                    seconds.append(Second(speed: 0, reading: reading, bearing: heading))
                }
            }
        }
        seconds = Array(seconds.prefix(duration))
        // Manual pauses of 10–300 s, and untrusted readings.
        for _ in 0..<Int.random(in: 0...4, using: &random) {
            let start = Int.random(in: 0..<duration, using: &random)
            for i in start..<min(duration, start + Int.random(in: 10...300, using: &random)) { seconds[i].paused = true }
        }
        for i in seconds.indices where Double.random(in: 0..<1, using: &random) < 0.03 { seconds[i].reading = nil }
        return seconds
    }

    /// Fix times: 1 Hz, or a cadence of 1–6 s, with gaps of 6–45 s.
    static func randomFixes(_ random: inout SeededGenerator, duration: Int) -> Set<Int> {
        let cadence = Int.random(in: 1...6, using: &random)
        var times = Set(stride(from: 0, through: duration, by: cadence))
        for _ in 0..<Int.random(in: 0...20, using: &random) {
            let start = Int.random(in: 1..<duration, using: &random)
            for t in start..<min(duration, start + Int.random(in: 6...45, using: &random)) { times.remove(t) }
        }
        return times
    }

    /// Losing speed information never makes the alert later. For the same fixes, an outing
    /// with readings lowered or made untrusted, seconds paused, and each reading standing for
    /// at most 5 s is due at every fix where the same outing with full information (every
    /// reading as recorded, nothing paused, each reading standing for its whole step) is due,
    /// so it alerts no later. Random jitter, bias, gaps and cadences; 60 seeds.
    @Test func losingInformationOnlyMakesItEarlier() throws {
        var full = TurnaroundAlert.Config()
        full.maxStepCredit = .infinity
        for seed: UInt64 in 1...60 {
            var random = SeededGenerator(state: seed)
            let duration = 5400
            let outing = Self.randomOuting(&random, duration: duration)
            let fixes = Self.randomFixes(&random, duration: duration)
            let budget = Double.random(in: 1200...7200, using: &random)
            var reference = outing
            for i in reference.indices {
                reference[i].paused = false
                if reference[i].reading == nil { reference[i].reading = reference[i].speed }
            }
            var degraded = outing
            for i in degraded.indices where Double.random(in: 0..<1, using: &random) < 0.1 {
                degraded[i].reading = degraded[i].reading.map { $0 * Double.random(in: 0..<1, using: &random) }
            }
            let ideal = Self.simulate(reference, budget: budget, config: full, hasFix: fixes.contains, ticks: false)
            let less = Self.simulate(degraded, budget: budget, hasFix: fixes.contains, ticks: false)
            for t in ideal.fixTimes {
                let a = try #require(less.statuses[t])
                let b = try #require(ideal.statuses[t])
                if b.isDue { #expect(a.isDue, "seed \(seed) t \(t)") }
            }
            if let reference = ideal.first { #expect((less.first ?? .infinity) <= reference, "seed \(seed)") }
            // Checking every second as well only adds chances to fire.
            let ticking = Self.simulate(degraded, budget: budget, hasFix: fixes.contains)
            if let fixOnly = less.first { #expect((ticking.first ?? .infinity) <= fixOnly, "seed \(seed)") }
        }
    }

    /// Rests, jitter and bias at rest never make the alert later than the moving-pace
    /// reference (which leaves rests out), as long as a reading at rest is no faster than the
    /// slowest travel (0.3 m/s here). At every fix where the reference is due this is due.
    /// Random outings, pauses, untrusted readings and gaps at 1 Hz; 60 seeds.
    @Test func restsNoiseAndBiasOnlyMakeItEarlierThanTheMovingPace() throws {
        for seed: UInt64 in 1001...1060 {
            var random = SeededGenerator(state: seed)
            let duration = 5400
            let outing = Self.randomOuting(&random, duration: duration)
            var fixes = Set(0...duration)
            for _ in 0..<Int.random(in: 0...20, using: &random) {
                let start = Int.random(in: 1..<duration, using: &random)
                for t in start..<min(duration, start + Int.random(in: 6...45, using: &random)) { fixes.remove(t) }
            }
            let budget = Double.random(in: 1200...7200, using: &random)
            let reference = Self.movingPace(outing, budget: budget)
            let run = Self.simulate(outing, budget: budget, hasFix: fixes.contains)
            for t in run.fixTimes where t > 0 && reference.due[t] == true {
                #expect(run.statuses[t]?.isDue == true, "seed \(seed) t \(t)")
            }
            if let due = run.fixTimes.first(where: { reference.due[$0] == true }) {
                #expect((run.first ?? .infinity) <= Double(due), "seed \(seed)")
            }
        }
    }

    /// A small deterministic generator (SplitMix64) for seeded tests.
    struct SeededGenerator: RandomNumberGenerator {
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
