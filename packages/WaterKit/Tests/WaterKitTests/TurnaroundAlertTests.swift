import Foundation
import Testing

@testable import WaterKit

/// The turnaround alert (docs/metrics.md "Turnaround alert"): the twelve regression scenarios
/// from issue #273 (auto-pause off unless noted), the repeat rules, the half-budget backstop
/// whatever the GPS does, and property tests that the estimate fails early, never late (best
/// effort: tested on these seeds).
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

    /// A point moved `east` and `north` metres (either may be negative).
    static func offset(_ point: (lat: Double, lon: Double), east: Double, north: Double) -> (lat: Double, lon: Double) {
        var moved = point
        if east != 0 {
            moved = Geo.destination(lat: moved.lat, lon: moved.lon, bearing: east > 0 ? 90 : 270, distance: abs(east))
        }
        if north != 0 {
            moved = Geo.destination(lat: moved.lat, lon: moved.lon, bearing: north > 0 ? 0 : 180, distance: abs(north))
        }
        return moved
    }

    /// Feeds the outing to an alert: a fix at each second `hasFix` keeps (always at t = 0),
    /// with the engine's moving time as it counts it (nothing for a step that touches a
    /// manual pause, and nothing for one longer than the gap limit), and a check after each
    /// fix and each second when `ticks` (fix times only otherwise). Each fix reports
    /// `accuracy` and lies `noise(t)` (east, north, m) from the true track. The user dismisses
    /// after the check at `dismissAt`, and after each alert when `dismissEach`, and taps
    /// "Heading back" after the check at `headBackAt`. Without `fixAtStart` the first fix is
    /// the first second `hasFix` keeps.
    static func simulate(
        _ seconds: [Second], budget: Double = thirtyMinutes, config: TurnaroundAlert.Config = .init(),
        hasFix: (Int) -> Bool = { _ in true }, ticks: Bool = true, accuracy: Double = 5,
        noise: ((Int) -> (east: Double, north: Double))? = nil,
        dismissAt: Int? = nil, dismissEach: Bool = false, suppressedAt: (Int) -> Bool = { _ in false },
        fixAtStart: Bool = true, headBackAt: Int? = nil
    ) -> Run {
        let track = Track(seconds)
        var alert = TurnaroundAlert(budget: budget, config: config)!
        var run = Run()
        var movingTime = 0.0
        var previousFix = 0
        for t in 0...seconds.count {
            let second = t == 0 ? Second.still() : seconds[t - 1]
            if t == 0 ? fixAtStart : hasFix(t) {
                if t > 0 {
                    let dt = t - previousFix
                    let touchesPause = (previousFix...t).contains { $0 > 0 && seconds[$0 - 1].paused }
                    if dt <= 5, !touchesPause { movingTime += Double(dt) }
                }
                let shift = noise?(t) ?? (east: 0, north: 0)
                let point = Self.offset(track.points[t], east: shift.east, north: shift.north)
                alert.ingest(
                    GPSFix(
                        t: Double(t), latitude: point.lat, longitude: point.lon, horizontalAccuracy: accuracy,
                        speed: second.reading ?? -1, speedAccuracy: second.reading == nil ? nil : 0.3,
                        course: second.bearing, courseAccuracy: 5),
                    pauseState: second.paused ? .manuallyPaused : .moving, movingTime: movingTime)
                previousFix = t
                run.fixTimes.append(t)
            } else if !ticks {
                continue
            }
            if alert.check(at: Double(t), suppressed: suppressedAt(t)) {
                run.alerts.append(Double(t))
                if dismissEach { alert.dismiss(at: Double(t)) }
            }
            if t == dismissAt { alert.dismiss(at: Double(t)) }
            if t == headBackAt { alert.headBack(at: Double(t)) }
            run.statuses[t] = alert.status(at: Double(t))
        }
        return run
    }

    /// The moving-pace reference: the expected times in issue #273 come from it. The factor ×
    /// the mean true speed over the seconds under way in the trailing window (rests left out),
    /// or the last such mean when the window has none; due away from launch at the first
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
            for s in start...t where seconds[s - 1].speed > 0 {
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
    /// counts as stopped, so this alerts earlier, at 10:50, and keeps a time home all along.
    @Test func scenario01StillAfter190Meters() throws {
        let outing = Self.moving(1, 190) + Self.still(1700)
        let run = Self.simulate(outing)
        let reference = try #require(Self.movingPace(outing).first)
        #expect(abs(Double(reference) - 1562) <= 2)  // "about 26 min"
        let first = try #require(run.first)
        #expect(first <= Double(reference))
        #expect(abs(first - 650) <= 2)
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
        // Before: 56 s, all credited at 2 m/s, × 0.8 (the displacement pace does not apply
        // until 2 min after leaving launch).
        #expect(abs(before - 1.6) < 1e-9)
        // After: the 5 s step across the pause counts as stopped: 112 m over 61 s × 0.8.
        #expect(abs(after - 0.8 * 112 / 61) < 1e-9)
    }

    /// 3. A steady 0.4 m/s SUP alerts at about 12:47: the distance plus 10 m of accuracy over
    /// 0.8 × the displacement pace (240 m in the window less 10 m of accuracy, over 600 s).
    @Test func scenario03SteadySUP() throws {
        let run = Self.simulate(Self.moving(0.4, 1800))
        let first = try #require(run.first)
        #expect(abs(first - 767) <= 2)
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
        var alert = TurnaroundAlert(budget: budget, config: .standard(for: sport))!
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
    /// at 1 Hz. A 6 s step is credited nothing (the boat may have stopped in it unseen), so at
    /// this cadence the alert comes soon after leaving launch.
    @Test func scenario07ASixSecondCadenceStillFires() throws {
        for speed in [2.0, 0.4] {
            let six = try #require(Self.throughTheEngine(speed: speed, interval: 6, duration: 1800).first)
            let one = try #require(Self.throughTheEngine(speed: speed, interval: 1, duration: 1800).first)
            #expect(six <= one)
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
    /// reference, and the time home only longer than when the boat stopped, also after an
    /// approach slower than the bias (the path the fixes support caps the return speed).
    @Test func scenario10BiasAtRest() throws {
        let approaches = [
            Self.moving(1, 190), Self.moving(0.4, 160), Self.moving(0.1, 600), Self.moving(0.05, 1100),
        ]
        for travel in approaches {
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
    /// alert (none fires in the first minute, and the displacement pace waits 2 min after
    /// leaving launch), and still one by the moving-pace time.
    @Test func scenario11MotorboatWithoutDopplerAtFirst() throws {
        let alerts = Self.throughTheEngine(speed: 10, interval: 1, duration: 1800, untrustedUntil: 40, sport: .motorboating)
        let first = try #require(alerts.first)
        #expect(first >= 600)
        #expect(first <= 800 + 1)
    }

    /// 12. No nuisance alert in the first 15 min of a slow start on a 30 min budget: ten
    /// minutes rigging at launch with jitter, or five minutes at 0.2 m/s, before paddling on.
    /// The estimate alone would wait past 15:00 (15:25 and 15:22), so the backstop fires at
    /// exactly 15:00, and nothing before. Also with the first fix 30 s or 60 s late (a cold
    /// receiver).
    static func slowStarts() -> [[Second]] {
        var random = SeededGenerator(state: 12)
        let rigging =
            Self.still(600) { _ in Double.random(in: 0...0.3, using: &random) } + Self.moving(0.4, 1200)
        let slow = Self.moving(0.2, 300) + Self.moving(1, 1500)
        return [rigging, slow]
    }

    @Test func scenario12NoNuisanceOnASlowStart() throws {
        for outing in Self.slowStarts() {
            for late in [0, 30, 60] {
                let run = Self.simulate(outing, hasFix: { $0 >= late }, fixAtStart: late == 0)
                #expect(run.first == 900, "first fix at \(late) s")
                #expect(Double(try #require(Self.movingPace(outing).first)) >= 900)
                #expect((0..<900).allSatisfy { run.statuses[$0]?.isDue == false }, "first fix at \(late) s")
            }
        }
    }

    // MARK: Repeats, snooze and "Heading back"

    /// While due the alert repeats every 2 min.
    @Test func repeatsWhileOverBudget() throws {
        let run = Self.simulate(Self.moving(1, 190) + Self.still(1700))
        let first = try #require(run.first)
        #expect(run.alerts == stride(from: first, through: 1890, by: 120).map { $0 })
    }

    /// A dismissal snoozes the alert for 2 min, then it repeats while due: dismissing each
    /// alert as it fires changes nothing, and one dismissed 30 s after it fired comes back
    /// 2 min after the dismissal.
    @Test func aDismissalSnoozesForTwoMinutes() throws {
        let outing = Self.moving(1, 190) + Self.still(1700)
        let undismissed = Self.simulate(outing)
        let first = try #require(undismissed.first)
        #expect(Self.simulate(outing, dismissEach: true).alerts == undismissed.alerts)
        let late = Self.simulate(outing, dismissAt: Int(first) + 30)
        #expect(late.alerts.prefix(2) == [first, first + 150])
    }

    /// The seconds after a snooze (each alert dismissed as it fires in `snoozed`) at which
    /// the `reference` record is due, but `snoozed` had not fired again: none when a
    /// dismissal never hides an alert the reference supports.
    static func hiddenBySnooze(_ snoozed: Run, reference: Run, until end: Int, snooze: Int = 120) -> [Int] {
        var hidden: [Int] = []
        for (index, alert) in snoozed.alerts.enumerated() {
            let next = index + 1 < snoozed.alerts.count ? Int(snoozed.alerts[index + 1]) : end + 1
            for t in (Int(alert) + snooze)..<max(Int(alert) + snooze, next)
            where reference.statuses[t]?.isDue == true {
                hidden.append(t)
            }
        }
        return hidden
    }

    /// Review of #300 (round 3), 5, and round 4, 2: an early alert from a 2 s fix cadence
    /// (steps longer than 1.5 s are credited nothing), dismissed each time it fires, comes
    /// back by every second at which the 1 Hz record is due, from the end of the snooze: not
    /// 12:19 for a 10:22 alert.
    @Test func dismissingAnEarlyAlertDoesNotSilenceTheDueOne() throws {
        for speed in [0.1, 0.2, 0.4, 1] {
            let outing = Self.moving(speed, 1800)
            let oneHertz = Self.simulate(outing)
            let everyTwo: (Int) -> Bool = { $0.isMultiple(of: 2) }
            let early = try #require(Self.simulate(outing, hasFix: everyTwo).first)
            #expect(early < (oneHertz.first ?? .infinity), "\(speed) m/s")
            let run = Self.simulate(outing, hasFix: everyTwo, dismissEach: true)
            #expect(Self.hiddenBySnooze(run, reference: oneHertz, until: 1800).isEmpty, "\(speed) m/s")
            #expect(run.alerts.count >= 2, "\(speed) m/s")
        }
    }

    /// Review of #300 (round 4), 2: 80 m out in 100 s, then circling at 0.3 m/s and 0.55°/s,
    /// drifting out at 0.02 m/s after 20:00, on a 40 min budget. The fixes from 20:00 to
    /// 20:03 are lost and the alert is dismissed at 20:03. The alert comes back by every
    /// second the continuous record is due from the end of the snooze (from 20:00 on, the
    /// backstop), not silent through 35:00.
    @Test func aDismissalDuringLostFixesDoesNotSilenceIt() throws {
        let outing = Self.circling()
        let continuous = Self.simulate(outing, budget: 2400)
        let run = Self.simulate(outing, budget: 2400, hasFix: { !(1200...1203).contains($0) }, dismissAt: 1203)
        let again = run.alerts.first { $0 > 1203 } ?? .infinity
        let missed = (1323..<min(Int(min(again, 1e9)), outing.count + 1)).filter {
            continuous.statuses[$0]?.isDue == true
        }
        #expect(missed.isEmpty, "first missed \(String(describing: missed.first))")
        #expect(again <= 35 * 60)
    }

    /// 80 m out in 100 s at 0.8 m/s, then circling at 0.3 m/s and 0.55°/s; after 20:00 also
    /// drifting out (east) at 0.02 m/s. Readings are the speed over ground.
    static func circling(duration: Int = 2100) -> [Second] {
        (1...duration).map { t in
            if t <= 100 { return Second(speed: 0.8, reading: 0.8) }
            let heading = (90 + 0.55 * Double(t - 100)) * .pi / 180
            var east = 0.3 * sin(heading)
            let north = 0.3 * cos(heading)
            if t > 1200 { east += 0.02 }
            let speed = (east * east + north * north).squareRoot()
            let bearing = (atan2(east, north) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
            return Second(speed: speed, reading: speed, bearing: bearing)
        }
    }

    /// After any alert, it repeats every 2 min (a dismissal snoozes it for 2 min) until the
    /// user taps "Heading back"; then it is quiet for the rest of the session, still due or
    /// not. Before any alert, "Heading back" does nothing.
    @Test func repeatsUntilHeadingBackThenSilence() throws {
        let outing = Self.moving(1, 190) + Self.still(3400)
        let budget = 3600.0
        let all = Self.simulate(outing, budget: budget)
        let first = try #require(all.first)
        #expect(all.alerts == stride(from: first, through: 3590, by: 120).map { $0 })
        // Dismissed 30 s after the first, then "Heading back" at the third.
        let third = first + 150 + 120
        let run = Self.simulate(outing, budget: budget, dismissAt: Int(first) + 30, headBackAt: Int(third))
        #expect(run.alerts == [first, first + 150, third])
        #expect((Int(third)...outing.count).allSatisfy { run.statuses[$0]?.isDue == true })
        // Tapped before any alert: no effect.
        #expect(Self.simulate(outing, budget: budget, headBackAt: 100).alerts == all.alerts)
    }

    /// Review of #300 (round 5), 2: 1 m/s out for 800 s, dismissed at the first alert, then
    /// back at 0.4 m/s, slower than the 0.8 m/s needed to make the budget: the alert repeats
    /// every 2 min to the end, not quiet through 30:00 with 400 m left. Nothing infers that
    /// the boat is heading home.
    @Test func aSlowReturnStillRepeats() throws {
        let back = (0..<1000).map { _ in Second(speed: 0.4, reading: 0.4, bearing: 270) }
        let outing = Self.moving(1, 800) + back
        let first = try #require(Self.simulate(outing).first)
        #expect(first <= 800)
        let run = Self.simulate(outing, dismissAt: Int(first))
        #expect(run.alerts == stride(from: first, through: Double(outing.count), by: 120).map { $0 })
        #expect(run.alerts.contains { $0 >= 1680 })
    }

    /// Something more urgent (a man-overboard mark) holds the alert back without using up a
    /// repeat; it fires at the first check after.
    @Test func suppressedChecksHoldTheAlertBack() throws {
        let run = Self.simulate(Self.moving(1, 190) + Self.still(1700), suppressedAt: { $0 < 900 })
        #expect(run.first == 900)
    }

    /// Back at launch before any alert the estimate does not fire (before the backstop); once
    /// it has fired, it repeats every 2 min, at launch too, until "Heading back".
    @Test func atLaunchItWaitsButOnceFiredItRepeats() throws {
        func back(_ seconds: Int) -> [Second] {
            (0..<seconds).map { _ in Second(speed: 1, reading: 1, bearing: 270) }
        }
        let outing =
            Self.moving(1, 60) + back(60) + Self.still(600) + Self.moving(1, 190) + Self.still(600) + back(190)
            + Self.still(600)
        let run = Self.simulate(outing, budget: 7200)
        #expect((121...720).allSatisfy { run.statuses[$0]?.isAtLaunch == true && run.statuses[$0]?.isDue == false })
        let first = try #require(run.first)
        #expect(first > 970 && first < 1570)
        #expect(run.statuses[outing.count]?.isAtLaunch == true)
        #expect(run.alerts == stride(from: first, through: Double(outing.count), by: 120).map { $0 })
    }

    /// Review of #300 (round 6), 1: the GPS cannot cancel the repeats. Fixes 6 m from launch
    /// report 25 m of accuracy, so the distance bound passes 50 m and the estimate alerts at
    /// 1:00; from 1:01 they report 5 m, which puts the boat at launch. The alert repeats at
    /// 3:00, 5:00 and on, with no tap, not silent until 15:00.
    @Test func betterAccuracyCannotCancelTheRepeats() throws {
        var alert = try #require(TurnaroundAlert(budget: Self.thirtyMinutes))
        let point = Self.offset(Self.launch, east: 6, north: 0)
        var alerts: [Double] = []
        for t in 0...1000 {
            let at = t == 0 ? Self.launch : point
            alert.ingest(
                GPSFix(
                    t: Double(t), latitude: at.lat, longitude: at.lon, horizontalAccuracy: t <= 60 ? 25 : 5, speed: 0,
                    speedAccuracy: 0.3, course: 0, courseAccuracy: 5),
                pauseState: .moving, movingTime: Double(t))
            if alert.check(at: Double(t)) { alerts.append(Double(t)) }
        }
        #expect(alert.status(at: 1000).isAtLaunch)
        #expect(alerts == stride(from: 60.0, through: 1000, by: 120).map { $0 })
    }

    /// Once the alert has fired it stays due until "Heading back", whatever the GPS does: at
    /// every second after the first alert it is due, and it fires exactly when the 2 min
    /// repeat and any snooze allow, until "Heading back". Random outings and fix losses,
    /// positions off by up to three times their reported accuracy, a dismissal each time or
    /// at a random second, and "Heading back" at a random second or never; 40 seeds.
    @Test func onceFiredItRepeatsUntilHeadingBack() throws {
        for seed: UInt64 in 10001...10040 {
            var random = SeededGenerator(state: seed)
            let duration = 3600
            let outing = Self.propertyOuting(&random, seed: seed, duration: duration)
            let budget = Double(2 * Int.random(in: 900...3600, using: &random))
            let chance = Double.random(in: 0...0.9, using: &random)
            let kept = Set((1...duration).filter { _ in Double.random(in: 0..<1, using: &random) >= chance })
            let reported = Double.random(in: 1...25, using: &random)
            let shifts = Self.randomShifts(&random, seed: seed / 2, count: duration + 1, radius: 3 * reported)
            let dismissEach = seed.isMultiple(of: 3)
            let dismissAt = Int.random(in: 0...duration, using: &random)
            let headBackAt: Int? = seed.isMultiple(of: 4) ? nil : Int.random(in: 0...duration, using: &random)
            let run = Self.simulate(
                outing, budget: budget, hasFix: kept.contains, accuracy: reported, noise: { shifts[$0] },
                dismissAt: dismissEach ? nil : dismissAt, dismissEach: dismissEach, headBackAt: headBackAt)
            guard let first = run.first.map({ Int($0) }) else {
                Issue.record("seed \(seed): no alert by \(duration) s on a \(budget) s budget")
                continue
            }
            #expect((first...duration).allSatisfy { run.statuses[$0]?.isDue == true }, "seed \(seed)")
            // The alerts the rules allow from the first: each 2 min after the last, and not
            // before a snooze ends, until "Heading back".
            var expected = [first]
            var snoozedUntil = dismissEach ? first + 120 : (dismissAt == first ? first + 120 : -1)
            // "Heading back" before the first alert has no effect.
            var t = first + 1
            while t <= duration {
                if let headBackAt, headBackAt >= first, t > headBackAt { break }
                if t >= expected.last! + 120, t >= snoozedUntil {
                    expected.append(t)
                    if dismissEach { snoozedUntil = t + 120 }
                }
                if !dismissEach, t == dismissAt { snoozedUntil = max(snoozedUntil, t + 120) }
                t += 1
            }
            #expect(run.alerts.map { Int($0) } == expected, "seed \(seed)")
        }
    }

    /// Off without a budget; a budget not positive and finite is off.
    @Test func offWithoutABudget() {
        #expect(TurnaroundAlert(budget: nil) == nil)
        #expect(TurnaroundAlert(budget: 0) == nil)
        #expect(TurnaroundAlert(budget: -60) == nil)
        #expect(TurnaroundAlert(budget: .infinity) == nil)
        #expect(TurnaroundAlert(budget: .nan) == nil)
    }

    /// Without any fix the alert fires at the backstop, half the budget.
    @Test func withoutAFixItFiresAtHalfTheBudget() throws {
        var alert = try #require(TurnaroundAlert(budget: 600))
        #expect(alert.backstop == 300)
        let early = alert.check(at: 299)
        let atBackstop = alert.check(at: 300)
        #expect(!early)
        #expect(atBackstop)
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

    /// Review of #300, 1: the last fix at launch reads 0 m/s or has no usable Doppler, then the
    /// paddler leaves at 1 m/s and no fix comes again. The time with no fix may all have been
    /// paddling away, so the alert fires no later than with every fix (about 13:54), not
    /// never.
    @Test func fixesLostAtLaunchStillAlert() throws {
        let outing = Self.still(60) + Self.moving(1, 1740)
        let full = try #require(Self.simulate(outing).first)
        for reading in [0.0, nil] {
            var lost = outing
            lost[59].reading = reading
            let run = Self.simulate(lost, hasFix: { $0 <= 60 })
            let first = try #require(run.first, "reading \(String(describing: reading))")
            #expect(first <= full)
        }
        // A last fix at launch after an outing, with a rest in its window: still alerts.
        let after = Self.moving(1, 190) + Self.still(300) + (0..<200).map { _ in
            Second(speed: 1, reading: 1, bearing: 270)
        } + Self.still(60) + Self.moving(1, 3000)
        let run = Self.simulate(after, budget: 3600, hasFix: { $0 <= 750 })
        #expect(run.alerts.contains { $0 > 750 })
    }

    /// Review of #300, 3: a missing reading at launch never delays the alert. Fixes at 0:00
    /// (launch) and 0:50 (45 m) without Doppler, 108 m at 2:00, then 0.9 m/s at 1 Hz: due as
    /// early as with a trusted zero at launch (1:00, once the first minute has passed: nothing
    /// was credited), not about 13:20.
    @Test func aMissingReadingAtLaunchDoesNotDelayTheStart() throws {
        func run(trustedAtLaunch: Bool) -> Double? {
            var alert = TurnaroundAlert(budget: Self.thirtyMinutes)!
            func fix(_ t: Double, _ distance: Double, _ speed: Double?) {
                let point = Geo.destination(
                    lat: Self.launch.lat, lon: Self.launch.lon, bearing: 90, distance: distance)
                alert.ingest(
                    GPSFix(
                        t: t, latitude: point.lat, longitude: point.lon, horizontalAccuracy: 5, speed: speed ?? -1,
                        speedAccuracy: speed == nil ? nil : 0.3, course: 90, courseAccuracy: 5),
                    pauseState: .moving, movingTime: t)
            }
            fix(0, 0, trustedAtLaunch ? 0 : nil)
            fix(50, 45, nil)
            var first: Double?
            for t in 51...1800 {
                if t >= 120 { fix(Double(t), 108 + 0.9 * Double(t - 120), 0.9) }
                if alert.check(at: Double(t)), first == nil { first = Double(t) }
            }
            return first
        }
        let trusted = try #require(run(trustedAtLaunch: true))
        let missing = try #require(run(trustedAtLaunch: false))
        #expect(trusted == 60)
        #expect(missing <= trusted)
    }

    /// Review of #300, 4: a sparse cadence cannot hide stops. 1 m/s for 2 min, then cycles of
    /// 1 s moving, 3 s stopped, 2 s moving: about 10:44 at 1 Hz. With only each cycle's end
    /// (both ends read 1 m/s) the 6 s steps are credited nothing, so no later than that, not
    /// about 16:15.
    @Test func sparseFixesCannotHideStops() throws {
        let cycle = Self.moving(1, 1) + Self.still(3) + Self.moving(1, 2)
        let outing = Self.moving(1, 120) + Array((0..<280).map { _ in cycle }.joined())
        let full = try #require(Self.simulate(outing).first)
        #expect(abs(full - 644) <= 3)
        let sparse = try #require(Self.simulate(outing, hasFix: { $0 <= 120 || ($0 - 120).isMultiple(of: 6) }).first)
        #expect(sparse <= full)
    }

    /// Review of #300, 5: 60 m out at 0.10 m/s, then still with a trusted 0.26 m/s bias: no
    /// later than the moving pace (17:30), not about 25:12.
    @Test func aBiasFasterThanTheApproach() throws {
        let outing = Self.moving(0.1, 600) + Self.still(1200) { _ in 0.26 }
        let reference = try #require(Self.movingPace(outing).first)
        #expect(abs(Double(reference) - 1050) <= 2)
        let first = try #require(Self.simulate(outing).first)
        #expect(first <= Double(reference))
    }

    /// Review of #300 (round 3), 1: GPS lost near launch keeps the distance already covered.
    /// 49 m out (exact positions), waiting there until 23:20, then out at 0.10 m/s: with
    /// every fix it fires as the boat passes 50 m. With the fixes lost at 23:20 (the last
    /// Doppler reading 0), the 49 m plus what the boat may have covered since puts it past
    /// 50 m at once: no later, not 26:18. On a 60 min budget, so the backstop (30:00) does
    /// not decide it.
    @Test func gpsLostNearLaunchKeepsTheDistanceCovered() throws {
        let outing = Self.moving(1, 49) + Self.still(1400 - 49) + Self.moving(0.1, 400)
        let continuous = try #require(Self.simulate(outing, budget: 3600, accuracy: 0).first)
        #expect(continuous <= 1411)
        let lost = try #require(Self.simulate(outing, budget: 3600, hasFix: { $0 <= 1400 }, accuracy: 0).first)
        #expect(lost <= continuous)
    }

    /// Review of #300 (round 3), 2: position noise cannot hold up a biased reading. 60 m at
    /// 0.10 m/s, then still with a trusted 0.26 m/s reading while the positions drift ±5 m
    /// along the track over 60 s (accuracy 5 m): no later than with exact positions, and no
    /// later than the moving pace (17:30), not 18:16.
    @Test func positionDriftAtRestCannotHoldUpABias() throws {
        let outing = Self.moving(0.1, 600) + Self.still(1200) { _ in 0.26 }
        let drift: (Int) -> (east: Double, north: Double) = { t in
            t <= 600 ? (0, 0) : (5 * sin(2 * .pi * Double(t) / 60), 0)
        }
        let exact = try #require(Self.simulate(outing, accuracy: 0).first)
        let drifting = try #require(Self.simulate(outing, accuracy: 5, noise: drift).first)
        #expect(drifting <= exact)
        #expect(drifting <= 1050)
    }

    /// Review of #300 (round 3), 2, under way: true 0.10 m/s, Doppler 0.14 m/s, and ±4 m
    /// lateral wander over 60 s (accuracy 5 m): no later than with exact positions, and no
    /// later than 13:21, not 13:44.
    @Test func lateralWanderCannotHoldUpABias() throws {
        let outing = Array(repeating: Second(speed: 0.1, reading: 0.14), count: 1800)
        let wander: (Int) -> (east: Double, north: Double) = { t in (0, 4 * sin(2 * .pi * Double(t) / 60)) }
        let exact = try #require(Self.simulate(outing, accuracy: 0).first)
        let wandering = try #require(Self.simulate(outing, accuracy: 5, noise: wander).first)
        #expect(wandering <= exact)
        #expect(wandering <= 801)
    }

    /// 100 m out in 100 s, then surging ±6 m along the track around that point on a 40 s
    /// period, with accurate 1 Hz Doppler (the surge's own speed).
    static func surge() -> [Second] {
        func x(_ t: Int) -> Double { t <= 100 ? Double(t) : 100 + 6 * sin(2 * .pi * Double(t - 100) / 40) }
        return (1...1800).map { t in
            let step = x(t) - x(t - 1)
            let reading = t <= 100 ? 1 : abs(6 * 2 * .pi / 40 * cos(2 * .pi * Double(t - 100) / 40))
            return Second(speed: abs(step), reading: reading, bearing: step >= 0 ? 90 : 270)
        }
    }

    /// Review of #300 (round 3), 3: dropping a single fix never raises the return speed or
    /// delays the alert. In the surge, dropping only the 5:05 fix left the return speed at
    /// 15:05 at 0.113 m/s or lower, not 0.129, and the alert no later, not 15:15.
    @Test func droppingOneFixDoesNotRaiseTheReturnSpeed() throws {
        let outing = Self.surge()
        let full = Self.simulate(outing)
        let dropped = Self.simulate(outing, hasFix: { $0 != 305 })
        let speedFull = try #require(full.statuses[905]?.returnSpeed)
        let speedDropped = try #require(dropped.statuses[905]?.returnSpeed)
        #expect(speedDropped <= speedFull)
        let first = try #require(full.first)
        #expect((dropped.first ?? .infinity) <= first)
    }

    /// Review of #300 (round 4), 1, and round 5, 4: with no GPS at launch, the first fix
    /// comes at 29:50, 300 m from where the session started. Taken for launch, it cannot hold
    /// the alert back: the backstop fires at 15:00, as with no GPS at all. And a paddler
    /// still at launch whose first fix comes 30 s or 60 s late gets no alert before 15:00,
    /// not "Turn back" at 1:30 or 2:00 with repeats.
    @Test func aLateFirstFixNeitherDelaysNorHurriesIt() throws {
        let outing = [Second(speed: 300, reading: nil)] + Self.still(2099)
        let late = Self.simulate(outing, hasFix: { $0 >= 1790 }, fixAtStart: false)
        #expect(late.first == 900)
        let none = Self.simulate(outing, hasFix: { _ in false }, fixAtStart: false)
        #expect(none.first == 900)
        for delay in [30, 60] {
            let still = Self.simulate(Self.still(1800), hasFix: { $0 >= delay }, fixAtStart: false)
            #expect(still.first == 900, "first fix at \(delay) s")
        }
    }

    /// Review of #300 (round 5), 1: an optimistic accuracy cannot veto the alert. 65 m out at
    /// 0.10 m/s, then still, with fixes reporting 5 m while the true error along the track
    /// drifts from +15 m at launch to -15 m at the stop: the positions read 35 m out (45 m
    /// with both radii), at launch, and the estimate never fires. The backstop still does,
    /// at 15:00.
    @Test func anOptimisticAccuracyCannotVetoTheAlert() throws {
        let outing = Self.moving(0.1, 650) + Self.still(1150)
        let drift: (Int) -> (east: Double, north: Double) = { t in
            (15 - 30 * min(1, Double(t) / 650), 0)
        }
        let run = Self.simulate(outing, accuracy: 5, noise: drift)
        #expect(run.first == 900)
        #expect(run.statuses[1800]?.isAtLaunch == true)
        #expect((900...1800).allSatisfy { run.statuses[$0]?.isDue == true })
    }

    /// Review of #300 (round 4), 4: a kayak towed at 8 m/s, faster than its 5 m/s top
    /// speed, with the fixes lost after 5:00: the distance bound still covers the true
    /// distance, since the top speed rises to 1.5 × the fastest reading.
    @Test func aTowFasterThanTheTopSpeedStillBoundsTheDistance() throws {
        let outing = Array(repeating: Second(speed: 8, reading: 8), count: 600)
        let track = Track(outing)
        let run = Self.simulate(outing, budget: 7200, hasFix: { $0 <= 300 })
        for t in 0...600 {
            #expect((run.statuses[t]?.distance ?? 0) >= track.distances[t] - 1e-6, "t \(t)")
        }
    }

    /// Fixes every `interval` s along a straight line east from launch, at exact positions
    /// (accuracy 0) and never paused: `speeds[i]` is the speed over the step to fix i and
    /// `readings[i]` its Doppler reading (nil: untrusted). Fix i is fed when `keep(i)` (fix 0
    /// always). Checked at every step's time. Returns whether it was due at each, and the
    /// first alert.
    static func simulateSteps(
        interval: Double, speeds: [Double], readings: [Double?], keep: (Int) -> Bool = { _ in true },
        budget: Double = thirtyMinutes
    ) -> (due: [Bool], first: Double?) {
        var alert = TurnaroundAlert(budget: budget)!
        var east = 0.0
        var due: [Bool] = []
        var first: Double?
        for i in speeds.indices {
            let t = Double(i) * interval
            if i > 0 { east += speeds[i] * interval }
            if i == 0 || keep(i) {
                let point = Self.offset(Self.launch, east: east, north: 0)
                alert.ingest(
                    GPSFix(
                        t: t, latitude: point.lat, longitude: point.lon, horizontalAccuracy: 0,
                        speed: readings[i] ?? -1, speedAccuracy: readings[i] == nil ? nil : 0.3, course: 90,
                        courseAccuracy: 5),
                    pauseState: .moving, movingTime: t)
            }
            if alert.check(at: t), first == nil { first = t }
            due.append(alert.status(at: t).isDue)
        }
        return (due, first)
    }

    /// Review of #300 (round 4), 3: at 2 Hz and 0.4 m/s, the Doppler reading at 13:10.5 is
    /// untrusted. Keeping that fix credits nothing for its two half-second steps; dropping it
    /// joins them into a 1 s step, which is longer than 1.5 × the session's 0.5 s steps and so
    /// is credited nothing either: the alert does not move later (13:20.0 for 13:19.5).
    @Test func aLostFixAndAnUntrustedOneCreditTheSame() throws {
        let count = 3601
        let speeds = Array(repeating: 0.4, count: count)
        var readings: [Double?] = Array(repeating: 0.4, count: count)
        readings[0] = 0
        readings[1581] = nil
        let kept = try #require(Self.simulateSteps(interval: 0.5, speeds: speeds, readings: readings).first)
        let dropped = try #require(
            Self.simulateSteps(interval: 0.5, speeds: speeds, readings: readings, keep: { $0 != 1581 }).first)
        #expect(dropped <= kept)
    }

    /// Invalid and out-of-order fixes are ignored.
    @Test func invalidFixesAreIgnored() throws {
        var alert = try #require(TurnaroundAlert(budget: 600))
        alert.ingest(GPSFix(t: 1, latitude: 10, longitude: 20, horizontalAccuracy: 5), pauseState: .moving, movingTime: 0)
        alert.ingest(GPSFix(t: 0.5, latitude: 11, longitude: 20, horizontalAccuracy: 5), pauseState: .moving, movingTime: 0)
        alert.ingest(GPSFix(t: 2, latitude: .nan, longitude: 20), pauseState: .moving, movingTime: 1)
        alert.ingest(GPSFix(t: 3, latitude: 95, longitude: 20), pauseState: .moving, movingTime: 2)
        #expect(alert.status(at: 3).isAtLaunch)
    }

    // MARK: Fails early: property tests

    /// A random outing: legs under way (0.05–3 m/s, 60–600 s, a random heading) and rests
    /// (10–600 s) whose Doppler reads 0, a steady 0.26 m/s bias, or 0–0.3 m/s jitter.
    /// Some seconds are paused by hand, and some readings are untrusted.
    static func randomOuting(_ random: inout SeededGenerator, duration: Int = 5400) -> [Second] {
        var seconds: [Second] = []
        var heading = Double.random(in: 0..<360, using: &random)
        while seconds.count < duration {
            if Bool.random(using: &random) {
                let speed = Double.random(in: 0.05...3, using: &random)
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
    /// with readings lowered or made untrusted, seconds paused, and long steps credited nothing
    /// is due at every fix where the same outing with full information (every reading as
    /// recorded, nothing paused, each reading standing for its whole step) is due, so it alerts
    /// no later. Random jitter, bias, gaps and cadences; 60 seeds.
    @Test func losingInformationOnlyMakesItEarlier() throws {
        var full = TurnaroundAlert.Config()
        full.maxCreditedStep = .infinity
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
    /// reference (which leaves rests out), even when a reading at rest (up to 0.3 m/s) is
    /// faster than the travel (from 0.05 m/s): the path the fixes support caps the return
    /// speed. At every fix where the reference is due this is due. Random outings, pauses,
    /// untrusted readings and gaps at 1 Hz; 60 seeds.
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

    /// A straight outbound stop-and-go outing at 1 Hz: bursts at 0.05–3 m/s and stops whose
    /// Doppler reads 0, a steady 0.26 m/s bias, or 0–0.3 m/s jitter. Bursts of 1–30 s and
    /// stops mostly short (1–5 s, else up to 60 s), or when `choppy`, bursts of 1–3 s and
    /// stops of 1–5 s, as a paddler resting between a few strokes.
    static func stopAndGoOuting(_ random: inout SeededGenerator, duration: Int, choppy: Bool = false) -> [Second] {
        var seconds: [Second] = []
        while seconds.count < duration {
            let speed = Double.random(in: 0.05...3, using: &random)
            seconds += Self.moving(speed, Int.random(in: choppy ? 1...3 : 1...30, using: &random))
            let kind = Int.random(in: 0..<3, using: &random)
            let stop = choppy || Double.random(in: 0..<1, using: &random) < 0.7 ? 1...5 : 6...60
            seconds += Self.still(Int.random(in: stop, using: &random)) { _ in
                switch kind {
                case 0: 0
                case 1: 0.26
                default: Double.random(in: 0...0.3, using: &random)
                }
            }
        }
        return Array(seconds.prefix(duration))
    }

    /// Review of #300, 4, widened: thinning the fixes of a stop-and-go outing never makes the
    /// alert later. Kept fixes 1–8 s apart; for half the seeds a choppy outing with fixes
    /// 4–8 s apart only while moving, so the stops fall between fixes unseen. At every second
    /// where the 1 Hz record is due the thinned one is due, and it alerts no later.
    /// 60 seeds.
    @Test func thinningTheFixesNeverMakesItLater() throws {
        for seed: UInt64 in 2001...2060 {
            var random = SeededGenerator(state: seed)
            let duration = 3600
            let outing = Self.stopAndGoOuting(&random, duration: duration, choppy: seed.isMultiple(of: 2))
            let onlyMoving = seed.isMultiple(of: 2)
            var kept: Set<Int> = [0]
            var t = 0
            while t < duration {
                t += Int.random(in: onlyMoving ? 4...8 : 1...8, using: &random)
                while onlyMoving, t <= duration, outing[t - 1].speed == 0 { t += 1 }
                if t <= duration { kept.insert(t) }
            }
            let budget = Double.random(in: 1200...5400, using: &random)
            let full = Self.simulate(outing, budget: budget)
            let thinned = Self.simulate(outing, budget: budget, hasFix: kept.contains)
            for t in 0...duration where full.statuses[t]?.isDue == true {
                #expect(thinned.statuses[t]?.isDue == true, "seed \(seed) t \(t)")
            }
            if let first = full.first { #expect((thinned.first ?? .infinity) <= first, "seed \(seed)") }
        }
    }

    /// A random outing for the property tests: a free one with rests, pauses and untrusted
    /// readings, or a straight stop-and-go one (choppy for some seeds).
    static func propertyOuting(_ random: inout SeededGenerator, seed: UInt64, duration: Int) -> [Second] {
        seed.isMultiple(of: 2)
            ? Self.randomOuting(&random, duration: duration)
            : Self.stopAndGoOuting(&random, duration: duration, choppy: seed.isMultiple(of: 3))
    }

    /// Position errors within `radius`, m, one per second: independent and uniform over the
    /// disc, or (for odd seeds) a slow drift around it with a 20–120 s period.
    static func randomShifts(
        _ random: inout SeededGenerator, seed: UInt64, count: Int, radius: Double
    ) -> [(east: Double, north: Double)] {
        if seed.isMultiple(of: 2) {
            return (0..<count).map { _ in
                let r = radius * Double.random(in: 0...1, using: &random).squareRoot()
                let angle = Double.random(in: 0..<(2 * .pi), using: &random)
                return (r * cos(angle), r * sin(angle))
            }
        }
        let period = Double.random(in: 20...120, using: &random)
        let phase = Double.random(in: 0..<(2 * .pi), using: &random)
        return (0..<count).map { t in
            let angle = 2 * .pi * Double(t) / period + phase
            return (radius * cos(angle), radius * sin(0.7 * angle))
        }
    }

    /// (a) Position noise within the reported accuracy never makes the alert later than exact
    /// positions (reported with no accuracy radius): at every second where the exact record
    /// is due, the noisy one is due. Errors up to 1–15 m, independent or drifting; random
    /// outings and fix cadences with gaps; 40 seeds.
    @Test func positionNoiseNeverMakesItLater() throws {
        for seed: UInt64 in 3001...3040 {
            var random = SeededGenerator(state: seed)
            let duration = 3600
            let outing = Self.propertyOuting(&random, seed: seed, duration: duration)
            let fixes = Self.randomFixes(&random, duration: duration)
            let budget = Double.random(in: 1200...5400, using: &random)
            let radius = Double.random(in: 1...15, using: &random)
            let shifts = Self.randomShifts(&random, seed: seed / 2, count: duration + 1, radius: radius)
            let exact = Self.simulate(outing, budget: budget, hasFix: fixes.contains, accuracy: 0)
            let noisy = Self.simulate(
                outing, budget: budget, hasFix: fixes.contains, accuracy: radius, noise: { shifts[$0] })
            for t in 0...duration where exact.statuses[t]?.isDue == true {
                #expect(noisy.statuses[t]?.isDue == true, "seed \(seed) t \(t)")
            }
            if let first = exact.first { #expect((noisy.first ?? .infinity) <= first, "seed \(seed)") }
        }
    }

    /// (b) Dropping any subset of fixes (but the first) never makes the alert later: at every
    /// second where the 1 Hz record is due, the one with fixes dropped is due. Each fix
    /// dropped with a chance of 5–90 %, and for a third of the seeds every fix after a random
    /// time lost; positions noisy within their accuracy (0–10 m) in both; 40 seeds.
    @Test func droppingAnyFixesNeverMakesItLater() throws {
        for seed: UInt64 in 4001...4040 {
            var random = SeededGenerator(state: seed)
            let duration = 3600
            let outing = Self.propertyOuting(&random, seed: seed, duration: duration)
            let budget = Double.random(in: 1200...5400, using: &random)
            let radius = Double.random(in: 0...10, using: &random)
            let shifts = Self.randomShifts(&random, seed: seed / 2, count: duration + 1, radius: radius)
            let chance = Double.random(in: 0.05...0.9, using: &random)
            var kept = Set((1...duration).filter { _ in Double.random(in: 0..<1, using: &random) >= chance })
            if seed.isMultiple(of: 3) {
                let lost = Int.random(in: 1..<duration, using: &random)
                kept = kept.filter { $0 <= lost }
            }
            let full = Self.simulate(outing, budget: budget, accuracy: radius, noise: { shifts[$0] })
            let dropped = Self.simulate(
                outing, budget: budget, hasFix: kept.contains, accuracy: radius, noise: { shifts[$0] })
            for t in 0...duration where full.statuses[t]?.isDue == true {
                #expect(dropped.statuses[t]?.isDue == true, "seed \(seed) t \(t)")
            }
            if let first = full.first { #expect((dropped.first ?? .infinity) <= first, "seed \(seed)") }
        }
    }

    /// (c) A Doppler reading up to 1 ÷ 0.8 of the true speed (25 % high, covering the 20 %
    /// the factor allows) never makes the alert later than true readings with no margin
    /// (factor 1): at every second where the true-speed record is due, the biased one is
    /// due. Each reading scaled by 0–1.25; random outings and cadences, noisy positions;
    /// 40 seeds.
    @Test func dopplerBiasWithinTheFactorNeverMakesItLater() throws {
        var noMargin = TurnaroundAlert.Config()
        noMargin.factor = 1
        for seed: UInt64 in 5001...5040 {
            var random = SeededGenerator(state: seed)
            let duration = 3600
            var truth = Self.propertyOuting(&random, seed: seed, duration: duration)
            for i in truth.indices where truth[i].reading != nil { truth[i].reading = truth[i].speed }
            var biased = truth
            for i in biased.indices {
                biased[i].reading = biased[i].reading.map { $0 * Double.random(in: 0...1.25, using: &random) }
            }
            let fixes = Self.randomFixes(&random, duration: duration)
            let budget = Double.random(in: 1200...5400, using: &random)
            let radius = Double.random(in: 0...10, using: &random)
            let shifts = Self.randomShifts(&random, seed: seed / 2, count: duration + 1, radius: radius)
            let reference = Self.simulate(
                truth, budget: budget, config: noMargin, hasFix: fixes.contains, accuracy: radius,
                noise: { shifts[$0] })
            let run = Self.simulate(
                biased, budget: budget, hasFix: fixes.contains, accuracy: radius, noise: { shifts[$0] })
            for t in 0...duration where reference.statuses[t]?.isDue == true {
                #expect(run.statuses[t]?.isDue == true, "seed \(seed) t \(t)")
            }
            if let first = reference.first { #expect((run.first ?? .infinity) <= first, "seed \(seed)") }
        }
    }

    /// Review of #300 (round 4), 2: after a dismissal the alert is snoozed for 2 min, then
    /// fires again by every second at which the continuous 1 Hz record is due, whatever
    /// fixes were lost and however noisy the positions.
    /// Each alert dismissed as it fires; fixes every 2 s for a third of the seeds, otherwise
    /// each dropped with a chance of 5–90 %; 40 seeds.
    @Test func aSnoozeNeverHidesAnAlertTheRecordSupports() throws {
        for seed: UInt64 in 6001...6040 {
            var random = SeededGenerator(state: seed)
            let duration = 3600
            let outing = Self.propertyOuting(&random, seed: seed, duration: duration)
            let budget = Double(Int.random(in: 1200...3000, using: &random))
            let radius = Double.random(in: 0...10, using: &random)
            let shifts = Self.randomShifts(&random, seed: seed / 2, count: duration + 1, radius: radius)
            let chance = Double.random(in: 0.05...0.9, using: &random)
            let kept: Set<Int> =
                seed.isMultiple(of: 3)
                ? Set(stride(from: 0, through: duration, by: 2))
                : Set((1...duration).filter { _ in Double.random(in: 0..<1, using: &random) >= chance })
            let reference = Self.simulate(outing, budget: budget, accuracy: radius, noise: { shifts[$0] })
            let snoozed = Self.simulate(
                outing, budget: budget, hasFix: kept.contains, accuracy: radius, noise: { shifts[$0] },
                dismissEach: true)
            let hidden = Self.hiddenBySnooze(snoozed, reference: reference, until: duration)
            #expect(hidden.isEmpty, "seed \(seed) first hidden \(String(describing: hidden.first))")
        }
    }

    /// The guarantee: whatever the GPS does, the first alert fires no later than half the
    /// budget, and it is due at every second from then on. Random outings and budgets; the
    /// first fix up to the budget late, fixes dropped at random, positions off by up to three
    /// times their reported accuracy (drifting or independent), and for a fifth of the seeds
    /// no GPS at all. 60 seeds.
    @Test func theFirstAlertNeverComesAfterHalfTheBudget() throws {
        for seed: UInt64 in 7001...7060 {
            var random = SeededGenerator(state: seed)
            let duration = 3600
            let outing = Self.propertyOuting(&random, seed: seed, duration: duration)
            let budget = 2 * Int.random(in: 600...1800, using: &random)
            let noGPS = seed.isMultiple(of: 5)
            let firstFix = Int.random(in: 0...budget, using: &random)
            let chance = Double.random(in: 0...0.9, using: &random)
            let kept =
                noGPS
                ? Set<Int>()
                : Set(
                    (firstFix...duration).filter {
                        $0 == firstFix || Double.random(in: 0..<1, using: &random) >= chance
                    })
            let reported = Double.random(in: 1...10, using: &random)
            let shifts = Self.randomShifts(&random, seed: seed / 2, count: duration + 1, radius: 3 * reported)
            let run = Self.simulate(
                outing, budget: Double(budget), hasFix: kept.contains, accuracy: reported, noise: { shifts[$0] },
                fixAtStart: !noGPS && firstFix == 0)
            let backstop = budget / 2
            #expect((run.first ?? .infinity) <= Double(backstop), "seed \(seed)")
            #expect((backstop...duration).allSatisfy { run.statuses[$0]?.isDue == true }, "seed \(seed)")
        }
    }

    /// The estimate can only bring the alert forward: at every second where a run with no
    /// GPS (the backstop alone) is due, a run with GPS is due, and its first alert is no
    /// later. Random outings, budgets and cadences; 40 seeds.
    @Test func theEstimateCanOnlyBringItForward() throws {
        for seed: UInt64 in 9001...9040 {
            var random = SeededGenerator(state: seed)
            let duration = 3600
            let outing = Self.propertyOuting(&random, seed: seed, duration: duration)
            let fixes = Self.randomFixes(&random, duration: duration)
            let budget = Double(2 * Int.random(in: 600...2700, using: &random))
            let radius = Double.random(in: 0...10, using: &random)
            let shifts = Self.randomShifts(&random, seed: seed / 2, count: duration + 1, radius: radius)
            let backstopOnly = Self.simulate(outing, budget: budget, hasFix: { _ in false }, fixAtStart: false)
            let run = Self.simulate(
                outing, budget: budget, hasFix: fixes.contains, accuracy: radius, noise: { shifts[$0] })
            #expect(backstopOnly.first == budget / 2)
            for t in 0...duration where backstopOnly.statuses[t]?.isDue == true {
                #expect(run.statuses[t]?.isDue == true, "seed \(seed) t \(t)")
            }
            #expect((run.first ?? .infinity) <= (backstopOnly.first ?? .infinity), "seed \(seed)")
        }
    }

    /// Review of #300 (round 4), 3, widened: at 2 Hz, losing any fixes (the first three
    /// kept, so the session has seen its 0.5 s steps) never makes the alert later: at every
    /// check where the full record is due the thinned one is due. For half the seeds the
    /// lost fixes are half the untrusted ones, otherwise any. Straight stop-and-go
    /// outings with stops reading 0, 0.26 m/s or jitter, and 5–40 % of readings untrusted;
    /// 40 seeds.
    @Test func atTwoHertzLosingFixesNeverMakesItLater() throws {
        for seed: UInt64 in 8001...8040 {
            var random = SeededGenerator(state: seed)
            let seconds = Self.stopAndGoOuting(&random, duration: 1800, choppy: seed.isMultiple(of: 2))
            let untrusted = Double.random(in: 0.05...0.4, using: &random)
            var speeds: [Double] = [0]
            var readings: [Double?] = [0]
            for second in seconds {
                for _ in 0..<2 {
                    speeds.append(second.speed)
                    readings.append(Double.random(in: 0..<1, using: &random) < untrusted ? nil : second.reading)
                }
            }
            let chance = Double.random(in: 0.05...0.9, using: &random)
            let onlyUntrusted = seed.isMultiple(of: 2)
            let kept = Set(
                (3..<speeds.count).filter {
                    if onlyUntrusted { return readings[$0] != nil || Bool.random(using: &random) }
                    return Double.random(in: 0..<1, using: &random) >= chance
                })
            let budget = Double(Int.random(in: 1200...2400, using: &random))
            let full = Self.simulateSteps(interval: 0.5, speeds: speeds, readings: readings, budget: budget)
            let thinned = Self.simulateSteps(
                interval: 0.5, speeds: speeds, readings: readings, keep: { $0 < 3 || kept.contains($0) },
                budget: budget)
            let late = full.due.indices.filter { full.due[$0] && !thinned.due[$0] }
            #expect(late.isEmpty, "seed \(seed) first at \(String(describing: late.first.map { Double($0) / 2 }))")
            if let first = full.first { #expect((thinned.first ?? .infinity) <= first, "seed \(seed)") }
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
