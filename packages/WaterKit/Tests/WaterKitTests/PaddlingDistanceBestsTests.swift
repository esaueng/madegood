import Foundation
import Testing

@testable import WaterKit

@Suite struct PaddlingDistanceBestsTests {
    typealias Interval = SessionEngine.MovementInterval

    @Test func steadyPaceGivesExactTimesAtEveryDistance() throws {
        let bests = PaddlingDistanceBests.compute(steps(count: 2_000, speed: { _ in 3 }))
        let best500 = try #require(bests.best500m)
        let best1k = try #require(bests.best1km)
        let best5k = try #require(bests.best5km)
        #expect(abs(best500.time - 500.0 / 3) < 1e-6)
        #expect(abs(best1k.time - 1000.0 / 3) < 1e-6)
        #expect(abs(best5k.time - 5000.0 / 3) < 1e-6)
        // Exact ties keep the earliest span.
        #expect(best500.range.lowerBound == 0)
        #expect(abs(best500.averageSpeed - 3) < 1e-9)
    }

    @Test func aShortSessionHasNoLongerBests() {
        let bests = PaddlingDistanceBests.compute(steps(count: 400, speed: { _ in 2 }))
        #expect(bests.best500m != nil)
        #expect(bests.best1km == nil)
        #expect(bests.best5km == nil)
        #expect(PaddlingDistanceBests.compute([]).isEmpty)
    }

    @Test func spansStartAndEndInsideSteps() throws {
        // 2 m/s, then a fast stretch of 10 s at 5 m/s, then 2 m/s: the best 500 m includes
        // the whole fast stretch and both edges fall inside slow steps.
        let intervals = steps(count: 600, speed: { t in (200..<210).contains(t) ? 5 : 2 })
        let best = try #require(PaddlingDistanceBests.compute(intervals).best500m)
        // 50 m in 10 s fast, the other 450 m at 2 m/s.
        #expect(abs(best.time - (10 + 225)) < 1e-6)
        #expect(best.range.lowerBound <= 200)
        #expect(best.range.upperBound >= 210)
    }

    @Test func matchesABruteForceSearchOnIrregularSteps() {
        var generator = SplitMix(seed: 7)
        for _ in 0..<20 {
            var t = 0.0
            var intervals: [Interval] = []
            for _ in 0..<700 {
                let dt = 0.5 + generator.unit() * 1.5
                // Some standstills (no distance) between faster and slower steps.
                let speed = generator.unit() < 0.1 ? 0 : 0.5 + generator.unit() * 4
                intervals.append(Interval(elapsedRange: t...(t + dt), distance: speed * dt, underWay: true))
                t += dt
            }
            let bests = PaddlingDistanceBests.compute(intervals)
            for (distance, best) in bests.all where distance < 5000 {
                let reference = bruteForce(intervals, distance: distance)
                #expect((best?.time).map { abs($0 - (reference ?? -1)) < 1e-6 } ?? (reference == nil))
                // No span starting anywhere is faster (the boundary search finds the best).
                if let best {
                    #expect(sampledBest(intervals, distance: distance) >= best.time - 1e-6)
                }
            }
        }
    }

    @Test func aBreakBetweenStepsEndsTheSpan() {
        // Two 400 m stretches at 2 m/s, 30 s apart (a pause): no 500 m without a break.
        let first = steps(count: 200, speed: { _ in 2 })
        let second = steps(count: 200, speed: { _ in 2 }, from: 230)
        let bests = PaddlingDistanceBests.compute(first + second)
        #expect(bests.best500m == nil)
        // Touching stretches join.
        let joined = PaddlingDistanceBests.compute(first + steps(count: 200, speed: { _ in 2 }, from: 200))
        #expect(joined.best500m != nil)
    }

    @Test func aStepLongerThanTheRouteGapIsLeftOutAndBreaksTheSpan() {
        var intervals = steps(count: 200, speed: { _ in 2 })
        intervals.append(Interval(elapsedRange: 200...208, distance: 500, underWay: true))
        intervals += steps(count: 200, speed: { _ in 2 }, from: 208)
        #expect(PaddlingDistanceBests.compute(intervals).best500m == nil)
    }

    @Test func aStandstillIsLeftOutAtTheEdges() throws {
        // A 60 s stop with no distance before a 500 m stretch is not part of the span.
        var intervals = steps(count: 60, speed: { _ in 0 })
        intervals += steps(count: 250, speed: { _ in 2 }, from: 60)
        intervals += steps(count: 60, speed: { _ in 0 }, from: 310)
        let best = try #require(PaddlingDistanceBests.compute(intervals).best500m)
        #expect(abs(best.time - 250) < 1e-9)
        #expect(best.range == 60...310)
    }

    @Test func liveMatchesReplayAndASplitNeverBeatsTheBest() throws {
        let fixes = (0...1_500).map { second -> GPSFix in
            let t = Double(second)
            let speed = 2.4 + 0.6 * sin(t / 47)
            return fix(t, speed: speed)
        }
        let positioned = positions(fixes)
        var live = SessionEngine(sport: .kayak)
        for fix in positioned { live.ingest(.gps(fix)) }
        let track = Track(
            sessionId: UUID(uuidString: "00000000-0000-4000-8000-0000000000b1")!, sport: .kayak,
            startedAt: Date(timeIntervalSince1970: 0), gps: positioned)
        let replay = SessionReplay(track: track)
        let bests = try #require(replay.metrics.paddlingBests)
        #expect(live.snapshot.paddlingBests == bests)
        let best1k = try #require(bests.best1km)
        for split in replay.paddlingSplits where split.isComplete {
            #expect(best1k.time <= split.movingTime + 1e-6)
        }
        #expect(replay.metrics.paddlingBests?.best5km == nil || replay.metrics.distance >= 5000)
    }

    @Test func otherSportsHaveNoDistanceBests() {
        let engine = SessionEngine(sport: .sailing)
        #expect(engine.snapshot.paddlingBests == nil)
        #expect(SessionEngine(sport: .canoe).snapshot.paddlingBests == PaddlingDistanceBests())
    }

    @Test func aVehicleLegIsRolledBackOutOfTheBests() throws {
        // Paddle at 2 m/s, then drive off without a stop at 15 m/s: until the vehicle is
        // confirmed its steps count, and the rollback (at most a minute before the drive)
        // takes them out of the bests again.
        let leg = TransportLeg { t in t < 600 ? 2 : 15 }
        var profile = SportProfile.standard(for: .kayak)
        profile.autoPause.enabled = false
        var engine = SessionEngine(profile: profile)
        var sawCarInBest = false
        for fix in leg.fixes(0...720) {
            engine.ingest(.gps(fix))
            if let time = engine.snapshot.paddlingBests?.best500m?.time, time < 249 { sawCarInBest = true }
        }
        #expect(sawCarInBest)
        let best = try #require(engine.snapshot.paddlingBests?.best500m)
        #expect(!engine.transportIntervals.isEmpty)
        #expect(abs(best.time - 250) < 1e-6)
        #expect(best.range.upperBound <= 600)
    }

    @Test func routinePausesReReadAFewStepsNotTheSession() throws {
        // Review of #304: 6 h at 1 Hz with a stop every 10 minutes. Each auto-pause dates back
        // and takes a few steps away; the bests go back to a saved state and re-read a few dozen
        // steps, instead of all of them (about 21,600 by the end) at every pause.
        let leg = TransportLeg { t in t.truncatingRemainder(dividingBy: 600) >= 580 ? 0 : 2 }
        var engine = SessionEngine(sport: .kayak)
        let clock = ContinuousClock()
        let started = clock.now
        var pauses = 0
        var wasPaused = false
        for fix in leg.fixes(0...21_600) {
            engine.ingest(.gps(fix))
            let paused = engine.snapshot.pauseState != .moving
            if paused, !wasPaused { pauses += 1 }
            wasPaused = paused
        }
        let elapsed = clock.now - started
        let intervals = try #require(engine.movementIntervals)
        #expect(pauses >= 30)
        // Every step once, plus at most a save's worth and the steps dated back per pause.
        let bound = intervals.count + pauses * (SessionEngine.distanceBestsSaveEvery + 20)
        #expect(engine.distanceBestsWork <= bound, "read \(engine.distanceBestsWork) for \(intervals.count) steps")
        #expect(engine.snapshot.paddlingBests == PaddlingDistanceBests.compute(intervals))
        print("6 h at 1 Hz with \(pauses) auto-pauses: \(engine.distanceBestsWork) steps read, \(elapsed)")
    }

    @Test func withoutTheRecordAlertTheLiveEngineDoesNotTrackThem() {
        var profile = SportProfile.standard(for: .kayak)
        profile.tracksDistanceBests = false
        var engine = SessionEngine(profile: profile)
        for fix in TransportLeg(speed: { _ in 2 }).fixes(0...600) { engine.ingest(.gps(fix)) }
        #expect(engine.snapshot.paddlingBests == nil)
        #expect(engine.distanceBestsWork == 0)
    }

    // MARK: Helpers

    private func steps(count: Int, speed: (Double) -> Double, from start: Double = 0) -> [Interval] {
        (0..<count).map { i in
            let t = start + Double(i)
            return Interval(elapsedRange: t...(t + 1), distance: speed(t), underWay: true)
        }
    }

    /// Every boundary as a start and as an end, by linear search.
    private func bruteForce(_ intervals: [Interval], distance target: Double) -> Double? {
        var d = [0.0]
        var t = [intervals[0].elapsedRange.lowerBound]
        for interval in intervals {
            d.append(d.last! + interval.distance)
            t.append(interval.elapsedRange.upperBound)
        }
        func time(at distance: Double, earliest: Bool) -> Double? {
            guard distance >= 0, distance <= d.last! else { return nil }
            let indices = earliest ? Array(d.indices) : Array(d.indices.reversed())
            for i in indices where d[i] == distance { return t[i] }
            for i in 0..<(d.count - 1) where d[i] < distance && distance < d[i + 1] {
                return t[i] + (t[i + 1] - t[i]) * (distance - d[i]) / (d[i + 1] - d[i])
            }
            return nil
        }
        var best: Double?
        for i in d.indices {
            if let end = time(at: d[i] + target, earliest: true) { best = min(best ?? .infinity, end - t[i]) }
            if let start = time(at: d[i] - target, earliest: false) { best = min(best ?? .infinity, t[i] - start) }
        }
        return best
    }

    /// The best time over spans starting on a fine grid of distances.
    private func sampledBest(_ intervals: [Interval], distance target: Double) -> Double {
        var d = [0.0]
        var t = [intervals[0].elapsedRange.lowerBound]
        for interval in intervals {
            d.append(d.last! + interval.distance)
            t.append(interval.elapsedRange.upperBound)
        }
        func time(_ x: Double, upper: Bool) -> Double {
            var i = 0
            while i + 1 < d.count, d[i + 1] < x || (upper && d[i + 1] == x) { i += 1 }
            if d[i] == x || i + 1 >= d.count { return t[i] }
            return t[i] + (t[i + 1] - t[i]) * (x - d[i]) / (d[i + 1] - d[i])
        }
        var best = Double.infinity
        var x = 0.0
        while x + target <= d.last! {
            best = min(best, time(x + target, upper: false) - time(x, upper: true))
            x += 3.7
        }
        return best
    }

    private func fix(_ t: Double, speed: Double) -> GPSFix {
        GPSFix(t: t, latitude: 0, longitude: 0, horizontalAccuracy: 5, speed: speed, speedAccuracy: 0.3, course: 90)
    }

    /// Positions that agree with the speed, heading east.
    private func positions(_ fixes: [GPSFix]) -> [GPSFix] {
        var along = 0.0
        var previous: GPSFix?
        return fixes.map { fix in
            var fix = fix
            if let previous { along += (previous.speed ?? 0) * (fix.t - previous.t) }
            let point = Geo.destination(lat: 0, lon: 0, bearing: 90, distance: along)
            fix.latitude = point.lat
            fix.longitude = point.lon
            previous = fix
            return fix
        }
    }
}

/// A small deterministic generator for test inputs.
struct SplitMix {
    var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// Uniform in [0, 1).
    mutating func unit() -> Double { Double(next() >> 11) / Double(1 << 53) }
}
