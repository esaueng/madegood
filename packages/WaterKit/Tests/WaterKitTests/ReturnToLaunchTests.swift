import Foundation
import Testing

@testable import WaterKit

extension ReturnToLaunch {
    /// A moving fix with the engine's moving time after it.
    mutating func ingestEstimate(_ fix: GPSFix, movingTime: Double) -> Estimate? {
        ingest(fix, pauseState: .moving, movingTime: movingTime)
    }

    /// A fix the engine counted all of as moving: moving time equals the fix time.
    @discardableResult
    mutating func ingest(_ fix: GPSFix, pauseState: LiveMetrics.PauseState) -> Estimate? {
        ingest(fix, pauseState: pauseState, movingTime: fix.t)
    }
}

@Suite struct ReturnToLaunchTests {
    /// A leg of a synthetic track: 1 Hz fixes along `course` at `speed` for `duration` s.
    struct Leg {
        var course: Double
        var speed: Double
        var duration: Int
        var pause: LiveMetrics.PauseState = .moving
        /// The direction actually moved, when it differs from `course` (drift); defaults to it.
        var moves: Double?
        /// Doppler reading accuracy, m/s; worse than 2 m/s is untrusted.
        var speedAccuracy = 0.3
    }

    /// A fake origin in open water, as the demo uses (no real location).
    static let launch = (lat: 10.0, lon: -30.0)

    /// Feeds 1 Hz fixes for `legs` starting at `start` (default: the launch, fed as the first
    /// fix at t = 0). Returns the tracker and the last position and time.
    @discardableResult
    static func run(
        _ tracker: inout ReturnToLaunch, legs: [Leg], from start: (lat: Double, lon: Double) = launch,
        at t0: Double = 0, feedStart: Bool = true,
        each: (ReturnToLaunch.Estimate?, Double, LiveMetrics.PauseState) -> Void = { _, _, _ in }
    ) -> (lat: Double, lon: Double, t: Double) {
        var point = start
        var t = t0
        // The engine's moving time: as `SessionEngine` counts it, nothing while paused and
        // nothing for the step to the first fix after a pause (the interval is broken).
        var notMoving = 0.0
        var previous = LiveMetrics.PauseState.moving
        if feedStart {
            let estimate = tracker.ingest(
                GPSFix(
                    t: t, latitude: point.lat, longitude: point.lon, horizontalAccuracy: 5, speed: 0, speedAccuracy: 0.3
                ),
                pauseState: .moving)
            each(estimate, t, .moving)
        }
        for leg in legs {
            for _ in 0..<leg.duration {
                t += 1
                point = Geo.destination(
                    lat: point.lat, lon: point.lon, bearing: leg.moves ?? leg.course, distance: leg.speed)
                let fix = GPSFix(
                    t: t, latitude: point.lat, longitude: point.lon, horizontalAccuracy: 5, speed: leg.speed,
                    speedAccuracy: leg.speedAccuracy, course: leg.course, courseAccuracy: 5)
                if leg.pause != .moving || previous != .moving { notMoving += 1 }
                previous = leg.pause
                let estimate = tracker.ingest(fix, pauseState: leg.pause, movingTime: t - notMoving)
                each(estimate, t, leg.pause)
            }
        }
        return (point.lat, point.lon, t)
    }

    // MARK: Launch point and geometry

    @Test func launchIsTheFirstFix() throws {
        var tracker = ReturnToLaunch()
        let estimate = tracker.ingest(
            GPSFix(t: 3, latitude: 10, longitude: 20, horizontalAccuracy: 8), pauseState: .moving)
        #expect(tracker.launch == ReturnToLaunch.LaunchPoint(latitude: 10, longitude: 20, t: 3, horizontalAccuracy: 8))
        let first = try #require(estimate)
        #expect(first.isAtLaunch)
        #expect(first.distance == 0)
        #expect(first.bearing == nil)
        #expect(first.arrow == nil)
        #expect(first.timeHome == 0)
        #expect(!first.isObserved)
        // A later fix never moves it.
        tracker.ingest(GPSFix(t: 4, latitude: 10.01, longitude: 20, horizontalAccuracy: 5), pauseState: .moving)
        #expect(tracker.launch?.latitude == 10)
    }

    @Test func bearingAndDistanceBackToLaunch() throws {
        var tracker = ReturnToLaunch()
        Self.run(&tracker, legs: [Leg(course: 90, speed: 2, duration: 500)])
        let estimate = try #require(tracker.latest)
        #expect(abs(estimate.distance - 1000) < 1)
        let bearing = try #require(estimate.bearing)
        #expect(abs(bearing - 270) < 0.5)
        #expect(!estimate.isAtLaunch)
        // Moving east, launch is straight behind: the arrow is relative to the course.
        #expect(estimate.isCourseRelative)
        #expect(abs((estimate.arrow ?? 0) - 180) < 0.5)
        // Going away: the speed made good toward launch is negative.
        #expect(abs((estimate.speedTowardLaunch ?? 0) + 2) < 0.01)
    }

    @Test func arrowPointsFromNorthWithoutAUsableCourse() throws {
        var tracker = ReturnToLaunch()
        let p = Geo.destination(lat: Self.launch.lat, lon: Self.launch.lon, bearing: 0, distance: 300)
        tracker.ingest(
            GPSFix(t: 0, latitude: Self.launch.lat, longitude: Self.launch.lon, horizontalAccuracy: 5),
            pauseState: .moving)
        // Too slow for the course to mean anything.
        let slowEstimate = tracker.ingest(
            GPSFix(t: 1, latitude: p.lat, longitude: p.lon, horizontalAccuracy: 5, speed: 0.2, course: 45),
            pauseState: .moving)
        let slow = try #require(slowEstimate)
        #expect(!slow.isCourseRelative)
        #expect(abs((slow.arrow ?? 0) - 180) < 0.01)
        #expect(slow.speedTowardLaunch == nil)
        // A course reported as poor is not used either.
        let poorEstimate = tracker.ingest(
            GPSFix(
                t: 2, latitude: p.lat, longitude: p.lon, horizontalAccuracy: 5, speed: 2, course: 45,
                courseAccuracy: 90), pauseState: .moving)
        let poor = try #require(poorEstimate)
        #expect(!poor.isCourseRelative)
    }

    @Test func crossesTheAntimeridian() throws {
        var tracker = ReturnToLaunch()
        let start = (lat: -17.0, lon: 179.995)
        // East across 180°, about 2 km.
        let end = Self.run(&tracker, legs: [Leg(course: 90, speed: 4, duration: 500)], from: start)
        #expect(end.lon < 0)
        let estimate = try #require(tracker.latest)
        #expect(abs(estimate.distance - 2000) < 2)
        #expect(abs((estimate.bearing ?? 0) - 270) < 0.5)
        #expect(estimate.basis == .outbound)
        let timeHome = try #require(estimate.timeHome)
        #expect(abs(timeHome - 2000 / (0.8 * 4)) < 5)
    }

    @Test func nearLaunchIsAtLaunch() throws {
        var tracker = ReturnToLaunch()
        var alert = try #require(TurnaroundAlert(budget: 10))
        // GPS jitter around the launch: up to 30 m away, with headings all over.
        tracker.ingest(
            GPSFix(t: 0, latitude: Self.launch.lat, longitude: Self.launch.lon, horizontalAccuracy: 5),
            pauseState: .moving)
        for i in 1...120 {
            let p = Geo.destination(
                lat: Self.launch.lat, lon: Self.launch.lon, bearing: Double(i * 37 % 360), distance: Double(i % 30))
            let estimateEstimate = tracker.ingest(
                GPSFix(
                    t: Double(i), latitude: p.lat, longitude: p.lon, horizontalAccuracy: 5, speed: 0.6,
                    course: Double(i * 53 % 360), courseAccuracy: 10), pauseState: .moving)
            let estimate = try #require(estimateEstimate)
            #expect(estimate.isAtLaunch)
            #expect(estimate.bearing == nil)
            #expect(estimate.arrow == nil)
            #expect(estimate.timeHome == 0)
            #expect(estimate.distance.isFinite)
            // Past the budget, but home: no alert.
            let fired1 = alert.update(elapsed: Double(i), estimate: estimate, pauseState: .moving)
            #expect(!fired1)
        }
        // Nothing near launch counts as return-direction travel.
        #expect(tracker.returnTravelTime == 0)
    }

    @Test func identicalPositionsGiveNoNaN() throws {
        var tracker = ReturnToLaunch()
        tracker.ingest(GPSFix(t: 0, latitude: 0, longitude: 0, horizontalAccuracy: 5), pauseState: .moving)
        let sameEstimate = tracker.ingest(
            GPSFix(t: 1, latitude: 0, longitude: 0, horizontalAccuracy: 5, speed: 1, course: 10),
            pauseState: .moving)
        let same = try #require(sameEstimate)
        #expect(same.distance == 0)
        #expect(same.isAtLaunch)
    }

    // MARK: Return speed

    @Test func outboundSpeedWithTheConservativeFactor() throws {
        var tracker = ReturnToLaunch()
        // From the first travel on, not only after a minute of it (re-check 3, #268): 59 s at
        // 3 m/s is 177 m out, where the conservative 0.2 m/s would alert a fast boat at once.
        let end = Self.run(&tracker, legs: [Leg(course: 0, speed: 3, duration: 59)])
        #expect(tracker.latest?.basis == .outbound)
        #expect(abs((tracker.latest?.returnSpeed ?? 0) - 2.4) < 1e-9)
        Self.run(
            &tracker, legs: [Leg(course: 0, speed: 3, duration: 541)], from: (end.lat, end.lon), at: end.t,
            feedStart: false)
        let estimate = try #require(tracker.latest)
        #expect(estimate.basis == .outbound)
        #expect(abs((estimate.returnSpeed ?? 0) - 2.4) < 1e-9)
        #expect(abs((estimate.timeHome ?? 0) - estimate.distance / 2.4) < 1e-6)
    }

    @Test func headwindReturnIsSlowerThanOutbound() throws {
        var tracker = ReturnToLaunch()
        var outboundEstimate: Double?
        var returnEstimates: [ReturnToLaunch.Estimate] = []
        // Out east at 2 m/s with the wind for 20 min, then back west into it at 1 m/s.
        Self.run(
            &tracker,
            legs: [Leg(course: 90, speed: 2, duration: 1200), Leg(course: 270, speed: 1, duration: 300)]
        ) { estimate, t, _ in
            if t == 1200 { outboundEstimate = estimate?.timeHome }
            if t > 1200, let estimate { returnEstimates.append(estimate) }
        }
        // Before a minute of return travel, still the outbound guess.
        #expect(returnEstimates[58].basis == .outbound)
        #expect(returnEstimates[59].basis == .returnTravel)
        let latest = try #require(tracker.latest)
        #expect(latest.basis == .returnTravel)
        #expect(abs((latest.returnSpeed ?? 0) - 1) < 0.01)
        #expect(abs((latest.timeHome ?? 0) - latest.distance / 1) < 30)
        // 2400 m out: the outbound guess was 2400 / 1.6 = 1500 s; the headwind makes it longer.
        #expect(abs((outboundEstimate ?? 0) - 1500) < 5)
        #expect((latest.timeHome ?? 0) > 2000)
    }

    @Test func returnSpeedIsMadeGoodTowardLaunch() throws {
        var tracker = ReturnToLaunch()
        // Out north 1.2 km, then heading 30° off the way home at 2 m/s (still in the cone),
        // set straight down the line home, so the bearing stays 180°. Only the Doppler speed
        // and course count: 2 × cos 30° ≈ 1.73 m/s.
        Self.run(
            &tracker,
            legs: [Leg(course: 0, speed: 2, duration: 600), Leg(course: 150, speed: 2, duration: 120, moves: 180)])
        let latest = try #require(tracker.latest)
        #expect(latest.basis == .returnTravel)
        #expect(abs((latest.returnSpeed ?? 0) - 2 * cos(30 * Double.pi / 180)) < 1e-6)
        #expect(abs((latest.speedTowardLaunch ?? 0) - 2 * cos(30 * Double.pi / 180)) < 1e-6)
    }

    @Test func crossingTravelIsNotReturnTravel() {
        var tracker = ReturnToLaunch()
        // Out north, then across at right angles: not toward launch.
        Self.run(&tracker, legs: [Leg(course: 0, speed: 2, duration: 600), Leg(course: 90, speed: 2, duration: 300)])
        #expect(tracker.returnTravelTime == 0)
        #expect(tracker.latest?.basis == .outbound)
    }

    @Test func returnWindowKeepsTheLatestTravel() throws {
        var tracker = ReturnToLaunch()
        // Far out, then home at 3 m/s for 10 min, then a foul current: 1 m/s for 10 min.
        Self.run(
            &tracker,
            legs: [
                Leg(course: 0, speed: 4, duration: 2000), Leg(course: 180, speed: 3, duration: 600),
                Leg(course: 180, speed: 1, duration: 600),
            ])
        #expect(tracker.returnTravelTime <= 600)
        #expect(tracker.returnTravelTime >= 599)
        #expect(abs((tracker.latest?.returnSpeed ?? 0) - 1) < 1e-6)
    }

    @Test func untrustedDopplerIsNotUsed() throws {
        var tracker = ReturnToLaunch()
        // The boat moves, but every Doppler reading is reported 5 m/s accurate: untrusted.
        // Position steps are never turned into a speed.
        Self.run(&tracker, legs: [Leg(course: 0, speed: 2, duration: 600, speedAccuracy: 5)])
        #expect(tracker.outboundTravelTime == 0)
        #expect(tracker.latest?.isCourseRelative == false)
        let latest = try #require(tracker.latest)
        #expect(latest.distance > 1000)
        // No measured speed: the conservative one.
        #expect(latest.basis == .conservative)
        #expect(latest.returnSpeed == 0.2)
        #expect(abs((latest.timeHome ?? 0) - latest.distance / 0.2) < 1e-6)
    }

    @Test func pausedTravelIsNotCounted() {
        var tracker = ReturnToLaunch()
        Self.run(
            &tracker,
            legs: [
                Leg(course: 0, speed: 2, duration: 100), Leg(course: 0, speed: 5, duration: 100, pause: .autoPaused),
                Leg(course: 0, speed: 5, duration: 100, pause: .manuallyPaused),
            ])
        #expect(tracker.outboundTravelTime == 100)
        #expect(abs((tracker.latest?.returnSpeed ?? 0) - 1.6) < 1e-9)
    }

    @Test func gpsGapsCountForNothing() throws {
        var tracker = ReturnToLaunch()
        let end = Self.run(&tracker, legs: [Leg(course: 0, speed: 2, duration: 100)])
        // 20 s with no fix, then on at the same speed.
        let after = Geo.destination(lat: end.lat, lon: end.lon, bearing: 0, distance: 40)
        let firstEstimate = tracker.ingest(
            GPSFix(
                t: end.t + 20, latitude: after.lat, longitude: after.lon, horizontalAccuracy: 5, speed: 2,
                speedAccuracy: 0.3, course: 0, courseAccuracy: 5), pauseState: .moving)
        let first = try #require(firstEstimate)
        #expect(!first.isObserved)
        #expect(tracker.outboundTravelTime == 100)
        Self.run(
            &tracker, legs: [Leg(course: 0, speed: 2, duration: 1)], from: after, at: end.t + 20, feedStart: false)
        #expect(tracker.latest?.isObserved == true)
        #expect(tracker.outboundTravelTime == 101)
    }

    @Test func staleEstimateIsHidden() throws {
        var tracker = ReturnToLaunch()
        Self.run(&tracker, legs: [Leg(course: 0, speed: 2, duration: 100)])
        #expect(tracker.estimate(at: 110) != nil)
        #expect(tracker.estimate(at: 110.5) == nil)
    }

    @Test func outOfOrderAndInvalidFixesAreIgnored() {
        var tracker = ReturnToLaunch()
        Self.run(&tracker, legs: [Leg(course: 0, speed: 2, duration: 10)])
        let before = tracker.latest
        let outOfOrder = tracker.ingest(
            GPSFix(t: 5, latitude: 0, longitude: 0, horizontalAccuracy: 5), pauseState: .moving)
        #expect(outOfOrder == nil)
        let invalid = tracker.ingest(
            GPSFix(t: 20, latitude: .nan, longitude: 0, horizontalAccuracy: 5), pauseState: .moving)
        #expect(invalid == nil)
        #expect(tracker.latest == before)
    }

    // MARK: Turnaround alert

    @Test func budgetMustBePositive() {
        #expect(TurnaroundAlert(budget: nil) == nil)
        #expect(TurnaroundAlert(budget: 0) == nil)
        #expect(TurnaroundAlert(budget: -60) == nil)
        #expect(TurnaroundAlert(budget: .infinity) == nil)
        #expect(TurnaroundAlert(budget: 1800)?.budget == 1800)
    }

    @Test func firesOnceWhenElapsedPlusTimeHomeReachesTheBudget() throws {
        var tracker = ReturnToLaunch()
        // A 30 min budget; out north at 2 m/s. The outbound guess is 1.6 m/s back, so after t s
        // out the time home is 2t / 1.6 = 1.25t, and t + 1.25t = 1800 at t = 800.
        var alert = try #require(TurnaroundAlert(budget: 1800))
        var fired: [Double] = []
        Self.run(&tracker, legs: [Leg(course: 0, speed: 2, duration: 1000)]) { estimate, t, pause in
            if alert.update(elapsed: t, estimate: estimate, pauseState: pause) { fired.append(t) }
        }
        #expect(fired.count == 1)
        let at = try #require(fired.first)
        #expect(abs(at - 800) <= 2)
        #expect(alert.hasFired)
    }

    @Test func neverWhilePausedAndNotOnTheFixAfterAGap() throws {
        var tracker = ReturnToLaunch()
        var alert = try #require(TurnaroundAlert(budget: 600))
        var fired: [Double] = []
        // Well past the budget while auto-paused, then by hand: never.
        let end = Self.run(
            &tracker,
            legs: [
                Leg(course: 0, speed: 2, duration: 100), Leg(course: 0, speed: 0.1, duration: 600, pause: .autoPaused),
                Leg(course: 0, speed: 0.1, duration: 100, pause: .manuallyPaused),
            ]
        ) { estimate, t, pause in
            if alert.update(elapsed: t, estimate: estimate, pauseState: pause) { fired.append(t) }
        }
        #expect(fired.isEmpty)
        // A GPS gap, then moving again: not on the first fix after the gap, only the next.
        let after = Geo.destination(lat: end.lat, lon: end.lon, bearing: 0, distance: 20)
        let first = tracker.ingest(
            GPSFix(
                t: end.t + 30, latitude: after.lat, longitude: after.lon, horizontalAccuracy: 5, speed: 2,
                speedAccuracy: 0.3, course: 0, courseAccuracy: 5), pauseState: .moving)
        let fired2 = alert.update(elapsed: end.t + 30, estimate: first, pauseState: .moving)
        #expect(!fired2)
        Self.run(&tracker, legs: [Leg(course: 0, speed: 2, duration: 1)], from: after, at: end.t + 30, feedStart: false)
        let fired3 = alert.update(elapsed: end.t + 31, estimate: tracker.latest, pauseState: .moving)
        #expect(fired3)
        // Once only.
        Self.run(&tracker, legs: [Leg(course: 0, speed: 2, duration: 5)], from: after, at: end.t + 31, feedStart: false)
        let fired4 = alert.update(elapsed: end.t + 36, estimate: tracker.latest, pauseState: .moving)
        #expect(!fired4)
    }

    @Test func noEstimateNoAlert() throws {
        var alert = try #require(TurnaroundAlert(budget: 60))
        let fired5 = alert.update(elapsed: 1000, estimate: nil, pauseState: .moving)
        #expect(!fired5)
        #expect(!alert.hasFired)
    }

    @Test func stoppedFarFromLaunchStillCountsDown() throws {
        // Auto-pause off (sailing): drifting at 0.1 m/s 2.4 km out. Drift is not travel, so the
        // time home stays the one from travel (2400 m / 1.6 m/s = 1500 s), and the clock runs
        // on: the alert comes at 3600 − 1500 s, give or take the drift.
        var tracker = ReturnToLaunch()
        var alert = try #require(TurnaroundAlert(budget: 3600))
        var fired: Double?
        Self.run(
            &tracker,
            legs: [Leg(course: 0, speed: 2, duration: 1200), Leg(course: 0, speed: 0.1, duration: 3000)]
        ) { estimate, t, pause in
            if alert.update(elapsed: t, estimate: estimate, pauseState: pause) { fired = t }
        }
        let latest = try #require(tracker.latest)
        #expect(latest.basis == .outbound)
        #expect(tracker.outboundTravelTime == 1200)
        #expect(abs((latest.returnSpeed ?? 0) - 1.6) < 1e-9)
        let at = try #require(fired)
        #expect(abs(at - 2100) < 60)
    }

    /// Review regression (#268): with auto-pause off, sitting still used to count as travel
    /// at 0 m/s, so the mean decayed until the time home vanished and the alert waited for
    /// the whole budget. Paddle 190 m at 1 m/s, then sit: the time home stays 190 / 0.8 s and
    /// a 30 min budget fires at about 26 min, not 30.
    @Test func sittingStillKeepsTheTimeHome() throws {
        var tracker = ReturnToLaunch()
        var alert = try #require(TurnaroundAlert(budget: 1800))
        var fired: Double?
        var timesHome: [Double?] = []
        Self.run(
            &tracker, legs: [Leg(course: 0, speed: 1, duration: 190), Leg(course: 0, speed: 0, duration: 1700)]
        ) { estimate, t, pause in
            if t > 190 { timesHome.append(estimate?.timeHome) }
            if alert.update(elapsed: t, estimate: estimate, pauseState: pause) { fired = t }
        }
        #expect(tracker.outboundTravelTime == 190)
        #expect(timesHome.allSatisfy { $0.map { abs($0 - 190 / 0.8) < 0.5 } ?? false })
        let at = try #require(fired)
        #expect(abs(at - (1800 - 190 / 0.8)) <= 1)
    }

    /// Re-check regression (#268): a 0.5 m/s travel floor starved slow paddling. A SUP at a
    /// steady 0.4 m/s (auto-pause off) is travelling: the outbound guess is 0.32 m/s, so after
    /// t s out the time home is 1.25 t, and a 30 min budget fires at t = 800 s (13:20), not at
    /// 30:00 for want of a time home.
    @Test func slowPaddlingIsTravel() throws {
        var tracker = ReturnToLaunch()
        var alert = try #require(TurnaroundAlert(budget: 1800))
        var fired: Double?
        Self.run(&tracker, legs: [Leg(course: 0, speed: 0.4, duration: 1800)]) { estimate, t, pause in
            if alert.update(elapsed: t, estimate: estimate, pauseState: pause) { fired = t }
        }
        #expect(tracker.outboundTravelTime == 1800)
        #expect(abs((tracker.latest?.returnSpeed ?? 0) - 0.32) < 1e-9)
        let at = try #require(fired)
        #expect(abs(at - 800) <= 1)
    }

    /// Feeds `speeds.count` 1 Hz fixes held at `at` after `t0`, each reporting the next Doppler
    /// reading and no course: a boat at rest, auto-pause off (moving time runs on).
    static func sitStill(
        _ tracker: inout ReturnToLaunch, at point: (lat: Double, lon: Double, t: Double), speeds: [Double],
        each: (ReturnToLaunch.Estimate?, Double) -> Void
    ) {
        for (i, speed) in speeds.enumerated() {
            let t = point.t + Double(i + 1)
            let estimate = tracker.ingest(
                GPSFix(
                    t: t, latitude: point.lat, longitude: point.lon, horizontalAccuracy: 5, speed: speed,
                    speedAccuracy: 0.3),
                pauseState: .moving)
            each(estimate, t)
        }
    }

    /// A small deterministic generator (SplitMix64) for seeded jitter.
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

    /// Re-check regression (#268): Doppler jitter at rest erased an established time home.
    /// Auto-pause off: paddle 64 m at 0.4 m/s (160 s), then sit with readings alternating
    /// 0.10 and 0.21 m/s. Each 0.21 reading passed the per-fix floor and counted as travel,
    /// so the mean fell below the estimate floor at about 22:42 and a 30 min budget fired at
    /// 30:00. The 20 s mean (about 0.155 m/s) is not travel: the time home stays about
    /// 64 / 0.32 = 200 s, and the alert comes at about 26:40.
    @Test func alternatingJitterAtRestKeepsTheTimeHome() throws {
        var tracker = ReturnToLaunch()
        var alert = try #require(TurnaroundAlert(budget: 1800))
        var fired: Double?
        let end = Self.run(&tracker, legs: [Leg(course: 0, speed: 0.4, duration: 160)]) { estimate, t, pause in
            if alert.update(elapsed: t, estimate: estimate, pauseState: pause) { fired = t }
        }
        let before = try #require(tracker.latest?.timeHome)
        #expect(abs(before - 200) < 0.5)
        var timesHome: [Double?] = []
        Self.sitStill(&tracker, at: end, speeds: (0..<1700).map { $0.isMultiple(of: 2) ? 0.10 : 0.21 }) {
            estimate, t in
            timesHome.append(estimate?.timeHome)
            if alert.update(elapsed: t, estimate: estimate, pauseState: .moving) { fired = t }
        }
        // The end of the paddle can still credit a few readings at rest; no more after that.
        #expect(tracker.outboundTravelTime <= 160 + 20)
        #expect(timesHome.allSatisfy { $0.map { $0 >= before && $0 < before * 1.05 } ?? false })
        let at = try #require(fired)
        #expect(at >= 1600 - 10 && at <= 1600)
    }

    /// Re-check regression (#268): uniform random jitter of 0–0.3 m/s at rest (seeded) after
    /// paddling 190 m at 1 m/s, auto-pause off. The time home from the paddle persists, and a
    /// 30 min budget still fires at about 26 min.
    @Test func randomJitterAtRestKeepsTheTimeHome() throws {
        var tracker = ReturnToLaunch()
        var alert = try #require(TurnaroundAlert(budget: 1800))
        var fired: Double?
        let end = Self.run(&tracker, legs: [Leg(course: 0, speed: 1, duration: 190)])
        var random = SeededGenerator(state: 248)
        let speeds = (0..<1700).map { _ in Double.random(in: 0...0.3, using: &random) }
        var timesHome: [Double?] = []
        Self.sitStill(&tracker, at: end, speeds: speeds) { estimate, t in
            timesHome.append(estimate?.timeHome)
            if alert.update(elapsed: t, estimate: estimate, pauseState: .moving) { fired = t }
        }
        let expected = 190 / 0.8
        #expect(tracker.outboundTravelTime <= 190 + 20)
        #expect(timesHome.allSatisfy { $0.map { $0 >= expected - 0.5 && $0 < expected * 1.05 } ?? false })
        let at = try #require(fired)
        #expect(abs(at - (1800 - expected)) <= 15)
    }

    /// Steady slow paddling at 0.3 m/s is travel: every reading clear of launch has a time
    /// home, and a 30 min budget fires at 800 s, as at 0.4 m/s (`slowPaddlingIsTravel`).
    @Test func steadySlowestPaddlingIsTravel() throws {
        var tracker = ReturnToLaunch()
        var alert = try #require(TurnaroundAlert(budget: 1800))
        var fired: Double?
        var awayFromLaunch: [ReturnToLaunch.Estimate] = []
        Self.run(&tracker, legs: [Leg(course: 0, speed: 0.3, duration: 1800)]) { estimate, t, pause in
            if let estimate, !estimate.isAtLaunch { awayFromLaunch.append(estimate) }
            if alert.update(elapsed: t, estimate: estimate, pauseState: pause) { fired = t }
        }
        #expect(awayFromLaunch.count > 1500)
        #expect(awayFromLaunch.allSatisfy { $0.timeHome != nil && $0.basis == .outbound })
        #expect(tracker.outboundTravelTime == 1800)
        #expect(abs((tracker.latest?.returnSpeed ?? 0) - 0.24) < 1e-9)
        let at = try #require(fired)
        #expect(abs(at - 800) <= 1)
    }

    /// Bouts of 12 s at 0.30 m/s and 20 s still (reading 0.10 m/s), auto-pause off, then
    /// still at 0.10 m/s until `until`; optionally 20 s still first. Returns the alert time.
    static func stopAndGo(
        _ tracker: inout ReturnToLaunch, bouts: Int, stillFirst: Bool, budget: Double, until: Double = 1800
    ) throws -> Double? {
        var alert = try #require(TurnaroundAlert(budget: budget))
        var fired: Double?
        var point = (lat: launch.lat, lon: launch.lon, t: 0.0)
        func check(_ estimate: ReturnToLaunch.Estimate?, _ t: Double) {
            if fired == nil, alert.update(elapsed: t, estimate: estimate, pauseState: .moving) { fired = t }
        }
        tracker.ingest(
            GPSFix(t: 0, latitude: point.lat, longitude: point.lon, horizontalAccuracy: 5, speed: 0, speedAccuracy: 0.3),
            pauseState: .moving)
        func still(_ count: Int) {
            sitStill(&tracker, at: point, speeds: Array(repeating: 0.1, count: count)) { check($0, $1) }
            point.t += Double(count)
        }
        if stillFirst { still(20) }
        for _ in 0..<bouts {
            point = run(
                &tracker, legs: [Leg(course: 0, speed: 0.3, duration: 12)], from: (point.lat, point.lon), at: point.t,
                feedStart: false
            ) { estimate, t, _ in check(estimate, t) }
            still(20)
        }
        if point.t < until { still(Int(until - point.t)) }
        return fired
    }

    /// Re-check 3 regression (#268): stop-and-go slow paddling, auto-pause off. No 20 s mean
    /// reaches 0.25 m/s once a bout follows a still spell, so (after 20 s still) no travel is
    /// counted. After 15 bouts the paddler is 54 m out and stops; with no time home a 30 min
    /// alert waited until 30:00. The conservative 0.2 m/s gives 270 s home: 25:30.
    @Test func stopAndGoPaddlingStillGetsATimeHome() throws {
        var tracker = ReturnToLaunch()
        let fired = try Self.stopAndGo(&tracker, bouts: 15, stillFirst: true, budget: 1800)
        #expect(tracker.outboundTravelTime == 0)
        let latest = try #require(tracker.latest)
        #expect(abs(latest.distance - 54) < 0.5)
        #expect(latest.basis == .conservative)
        let at = try #require(fired)
        #expect(abs(at - (1800 - latest.distance / 0.2)) <= 1)
    }

    /// The reviewer's case as given: the first bout leaves launch with no still spell in its
    /// window, so its 12 s count as travel (0.30 m/s) and nothing after does. Before the
    /// re-check 12 s was short of the minute the outbound guess needed: no time home, alert at
    /// 30:00. Now the outbound guess 0.8 × 0.30 = 0.24 m/s gives 225 s: about 26:15 (26:16 at
    /// whole-second fixes).
    @Test func stopAndGoFromABoutUsesTheTravelCounted() throws {
        var tracker = ReturnToLaunch()
        let fired = try Self.stopAndGo(&tracker, bouts: 15, stillFirst: false, budget: 1800)
        #expect(tracker.outboundTravelTime == 12)
        let latest = try #require(tracker.latest)
        #expect(latest.basis == .outbound)
        #expect(abs((latest.returnSpeed ?? 0) - 0.24) < 1e-9)
        let at = try #require(fired)
        #expect(at <= 26 * 60 + 16)
        #expect(abs(at - (1800 - latest.distance / 0.24)) <= 1)
    }

    /// A slow start can't raise a nuisance alert: with a 30 min budget nothing fires while
    /// at launch (the first 50 m), and a long time home only counts near the end of the
    /// budget. Stop-and-go from launch for the whole half hour fires after 15 min; a steady
    /// 0.2 m/s (not travel either) gives a time home equal to the elapsed time: 15:00.
    @Test func aSlowStartRaisesNoEarlyAlert() throws {
        for stillFirst in [true, false] {
            var tracker = ReturnToLaunch()
            let fired = try Self.stopAndGo(&tracker, bouts: 56, stillFirst: stillFirst, budget: 1800)
            let at = try #require(fired)
            #expect(at > 15 * 60)
        }
        var steady = ReturnToLaunch()
        var steadyAlert = try #require(TurnaroundAlert(budget: 1800))
        var steadyFired: Double?
        Self.run(&steady, legs: [Leg(course: 0, speed: 0.2, duration: 1800)]) { estimate, t, pause in
            if steadyAlert.update(elapsed: t, estimate: estimate, pauseState: pause) { steadyFired = t }
        }
        #expect(steady.outboundTravelTime == 0)
        #expect(steady.latest?.basis == .conservative)
        let steadyAt = try #require(steadyFired)
        #expect(abs(steadyAt - 900) <= 1)
    }

    /// A measured return speed slower than the conservative 0.2 m/s is kept: raising it would
    /// make the alert later. With an outbound factor of 0.5, travel at 0.3 m/s gives 0.15 m/s.
    @Test func aMeasuredSpeedBelowTheConservativeOneIsKept() throws {
        var config = ReturnToLaunch.Config()
        config.outboundFactor = 0.5
        var tracker = ReturnToLaunch(config: config)
        Self.run(&tracker, legs: [Leg(course: 0, speed: 0.3, duration: 600)])
        let latest = try #require(tracker.latest)
        #expect(latest.basis == .outbound)
        #expect(abs((latest.returnSpeed ?? 0) - 0.15) < 1e-9)
        #expect(abs((latest.timeHome ?? 0) - latest.distance / 0.15) < 1e-6)
    }

    /// Re-check 3 regression (#268): the trailing mean counted all of a step that began before
    /// the 20 s window. A 5 s step at 1 m/s ending at t = 5, then 0.2 m/s readings: at t = 24
    /// only 1 s of that step is in the window (4…24 s), so the mean is (1 + 19 × 0.2) / 20 =
    /// 0.24 m/s, not (5 + 3.8) / 24 = 0.37: not travel.
    @Test func theTrailingMeanCountsOnlyTheWindow() throws {
        var tracker = ReturnToLaunch()
        var point = Self.launch
        func fix(_ t: Double, speed: Double, step: Double) -> GPSFix {
            point = Geo.destination(lat: point.lat, lon: point.lon, bearing: 0, distance: speed * step)
            return GPSFix(
                t: t, latitude: point.lat, longitude: point.lon, horizontalAccuracy: 5, speed: speed,
                speedAccuracy: 0.3, course: 0, courseAccuracy: 5)
        }
        tracker.ingest(
            GPSFix(t: 0, latitude: point.lat, longitude: point.lon, horizontalAccuracy: 5), pauseState: .moving)
        tracker.ingest(fix(5, speed: 1, step: 5), pauseState: .moving)
        for t in 6...23 { tracker.ingest(fix(Double(t), speed: 0.2, step: 1), pauseState: .moving) }
        let before = tracker.outboundTravelTime
        tracker.ingest(fix(24, speed: 0.2, step: 1), pauseState: .moving)
        #expect(abs((tracker.trailingSpeed ?? 0) - 0.24) < 1e-9)
        #expect(tracker.outboundTravelTime == before)
    }

    /// Review regression (#268): a step that spans a manual pause and resume used to count in
    /// full because the state after it is moving. Pause right after the fix at 56 s, resume at
    /// 60.9 s, next fix at 61 s: the engine counts none of that step, and neither does this.
    @Test func aStepAcrossAPauseAndResumeIsNotTravel() throws {
        var tracker = ReturnToLaunch()
        let end = Self.run(&tracker, legs: [Leg(course: 0, speed: 2, duration: 56)])
        #expect(tracker.outboundTravelTime == 56)
        let next = Geo.destination(lat: end.lat, lon: end.lon, bearing: 0, distance: 2)
        let resumed = tracker.ingestEstimate(
            GPSFix(
                t: 61, latitude: next.lat, longitude: next.lon, horizontalAccuracy: 5, speed: 2,
                speedAccuracy: 0.3, course: 0, courseAccuracy: 5), movingTime: 56)
        let afterResume = try #require(resumed)
        #expect(afterResume.isObserved)
        #expect(tracker.outboundTravelTime == 56)
        #expect(afterResume.basis == .outbound)
        #expect(abs((afterResume.returnSpeed ?? 0) - 1.6) < 1e-9)
    }

    /// An auto-resume dated back raises moving time by more than the step; an auto-pause dated
    /// back lowers it. Neither credits more than the step, nor anything negative.
    @Test func movingTimeJumpsAreBoundedByTheStep() throws {
        var tracker = ReturnToLaunch()
        let end = Self.run(&tracker, legs: [Leg(course: 0, speed: 2, duration: 30)])
        func fix(_ t: Double) -> GPSFix {
            let p = Geo.destination(lat: end.lat, lon: end.lon, bearing: 0, distance: 2 * (t - end.t))
            return GPSFix(
                t: t, latitude: p.lat, longitude: p.lon, horizontalAccuracy: 5, speed: 2, speedAccuracy: 0.3,
                course: 0, courseAccuracy: 5)
        }
        _ = tracker.ingestEstimate(fix(31), movingTime: 39)  // +9 s: dated back
        #expect(tracker.outboundTravelTime == 31)
        _ = tracker.ingestEstimate(fix(32), movingTime: 20)  // rolled back
        #expect(tracker.outboundTravelTime == 31)
        _ = tracker.ingestEstimate(fix(33), movingTime: 21)
        #expect(tracker.outboundTravelTime == 32)
    }

    /// Untrusted Doppler throughout: no travel speed, so the conservative 0.2 m/s. The first
    /// fix clear of launch, 51 m out at 51 s, has a time home of 255 s, past a 300 s budget.
    @Test func withoutATravelSpeedTheConservativeSpeedCounts() throws {
        var tracker = ReturnToLaunch()
        var alert = try #require(TurnaroundAlert(budget: 300))
        var fired: Double?
        Self.run(&tracker, legs: [Leg(course: 0, speed: 1, duration: 400, speedAccuracy: 5)]) { estimate, t, pause in
            if alert.update(elapsed: t, estimate: estimate, pauseState: pause) { fired = t }
        }
        #expect(tracker.latest?.basis == .conservative)
        #expect(fired == 51)
    }

    @Test func marginIsBudgetLessElapsedAndTimeHome() throws {
        let alert = try #require(TurnaroundAlert(budget: 3600))
        let estimate = ReturnToLaunch.Estimate(
            t: 100, distance: 1000, isAtLaunch: false, bearing: 10, arrow: 10, isCourseRelative: false,
            speedTowardLaunch: nil, returnSpeed: 1, basis: .outbound, timeHome: 1000, isObserved: true)
        #expect(alert.margin(elapsed: 600, estimate: estimate) == 2000)
        #expect(alert.margin(elapsed: 600, estimate: nil) == 3000)
    }
}
