import Foundation
import Testing

@testable import WaterKit

/// Synthetic tracks around (0, 0): positions are meters east and north of a base point.
@Suite struct VoyageDepartureTests {
    typealias Detector = VoyageDepartureDetector

    @Test func departsFromABerthDatedBackToTheWakingFix() throws {
        var detector = Detector.moored()
        var noise = Noise(seed: 1)
        // An hour alongside: low-power fixes every 60 s, a few meters of GPS drift.
        for t in stride(from: 0.0, to: 3600, by: 60) {
            let drift = fix(t, north: noise.signed(5), speed: noise.unit() * 0.2)
            #expect(detector.ingest(drift) == nil)
            #expect(detector.demand == .lowPower)
        }
        #expect(detector.phase == .moored)

        // Casts off and motors east at 2 m/s, 1 Hz.
        var departure: (confirmedAt: Double, event: Detector.Event)?
        for second in 0..<300 {
            let t = 3600 + Double(second)
            if let event = detector.ingest(fix(t, east: 2 * Double(second), speed: 2, course: 90)) {
                departure = (t, event)
                break
            }
            #expect(detector.phase == .departing)
            #expect(detector.demand == .navigation)
        }
        let (confirmedAt, event) = try #require(departure)
        guard case .departed(let at, let positions) = event else {
            Issue.record("Expected a departure, got \(event)")
            return
        }
        // 60 s at speed, then 150 m clear of the berth after subtracting the 5 m accuracy.
        #expect(confirmedAt == 3678)
        #expect(at == 3600)
        #expect(positions.map(\.timestamp) == Array(stride(from: 3600.0, through: 3678, by: 1)))
        #expect(detector.phase == .underway)
        #expect(detector.demand == .navigation)
        #expect(detector.mooring == nil)
    }

    @Test func aPassageWithSlowStretchesIsNotAnArrival() {
        var detector = Detector.underway()
        var noise = Noise(seed: 2)
        var track = Track()
        // Seconds, Doppler speed (m/s), course (degrees true).
        let legs: [(Double, Double, Double)] = [
            (7200, 3, 90),
            (900, 0.3, 90),  // Ghosting in light air: 270 m.
            (600, 0.45, 180),  // Drifting on the tide: 270 m.
            (3600, 2.5, 45),
            (240, 0.1, 45),  // Hove to for 4 minutes.
            (600, 0.7, 300),  // Between the thresholds: neither stopped nor making way.
            (7200, 3.5, 200),
        ]
        var phases = Set<Detector.Phase>()
        for (duration, speed, course) in legs {
            for _ in 0..<Int(duration) {
                let measured = max(0, speed + noise.signed(0.05))
                #expect(detector.ingest(track.advance(speed: measured, course: course)) == nil)
                phases.insert(detector.phase)
            }
        }
        #expect(phases == [.underway, .arriving])
        #expect(detector.phase == .underway)
    }

    @Test(arguments: [0.0, 179.9997])
    func gpsDriftAndSwingingAtAnchorAreNotADeparture(longitude: Double) throws {
        var detector = Detector.moored()
        var noise = Noise(seed: 3)
        var lowPowerFixes = 0
        var wakes = 0
        // 12 hours, a fix every 30 s, swinging on a 40 m circle with 15 m of GPS noise.
        // The tangential speed is about 0.4 m/s; every 47th fix is a 1.4 m/s sheer.
        let count = 12 * 120
        for index in 0..<count {
            let t = Double(index) * 30
            let angle = 2 * Double.pi * t / 600 + noise.signed(0.3)
            let speed = index % 47 == 46 ? 1.4 : max(0, 0.42 + noise.signed(0.3))
            let position = fix(
                t, east: 40 * cos(angle) + noise.signed(15), north: 40 * sin(angle) + noise.signed(15),
                speed: speed, accuracy: 5 + noise.unit() * 25, longitude: longitude)
            let before = detector.phase
            #expect(detector.ingest(position) == nil)
            if before == .moored, detector.phase == .departing { wakes += 1 }
            if detector.demand == .lowPower { lowPowerFixes += 1 }
        }
        // Each sheer wakes full GPS for at most `departureTimeout`, then it sleeps again.
        #expect(wakes == count / 47)
        #expect(Double(lowPowerFixes) / Double(count) > 0.75)
        let mooring = try #require(detector.mooring)
        #expect(distance(from: mooring, toEast: 0, north: 0, longitude: longitude) < 15)
    }

    @Test func aDraggingAnchorIsNotADepartureAndTheMooringFollowsTheBoat() throws {
        var detector = Detector.moored()
        var noise = Noise(seed: 4)
        var t = 0.0
        func observe(east: Double, north: Double, speed: Double) {
            t += 20
            #expect(detector.ingest(fix(t, east: east, north: north, speed: speed)) == nil)
        }
        // 30 minutes holding, fixes every 20 s.
        for _ in 0..<90 { observe(east: noise.signed(5), north: noise.signed(5), speed: noise.unit() * 0.2) }
        // Drags 225 m to the south-east at 0.15 m/s over 25 minutes.
        let step = 0.15 * 20 / 2.0.squareRoot()
        for index in 1...75 { observe(east: step * Double(index), north: -step * Double(index), speed: 0.15) }
        let reset = (east: step * 75, north: -step * 75)
        // Holds again for an hour.
        for _ in 0..<180 {
            observe(
                east: reset.east + noise.signed(5), north: reset.north + noise.signed(5),
                speed: noise.unit() * 0.2)
        }
        #expect(detector.phase == .moored)
        let mooring = try #require(detector.mooring)
        #expect(distance(from: mooring, toEast: reset.east, north: reset.north) < 10)
    }

    @Test func arrivesAtAnAnchorageAfterTheStopHoldsThenDepartsAgain() throws {
        var detector = Detector.underway()
        var noise = Noise(seed: 5)
        var track = Track()
        for _ in 0..<3600 { #expect(detector.ingest(track.advance(speed: 3, course: 0)) == nil) }
        // Slows from 3 m/s to 0.3 m/s over two minutes, then stops on the anchor.
        var firstSlow: Double?
        for second in 0..<120 {
            let speed = 3 - 2.7 * Double(second) / 119
            #expect(detector.ingest(track.advance(speed: speed, course: 0)) == nil)
            if speed < 0.5, firstSlow == nil { firstSlow = track.time }
        }
        #expect(detector.phase == .arriving)
        let anchor = (east: track.east, north: track.north)
        // Falls back 30 m on the rode and swings on a 35 m circle, speed noise up to 0.7 m/s.
        var arrival: (confirmedAt: Double, event: Detector.Event)?
        while arrival == nil, track.time < 3600 + 3600 {
            track.time += 1
            let angle = 2 * Double.pi * track.time / 900
            let position = fix(
                track.time, east: anchor.east + 35 * cos(angle) + noise.signed(8),
                north: anchor.north - 30 + 35 * sin(angle) + noise.signed(8), speed: noise.unit() * 0.7)
            if let event = detector.ingest(position) { arrival = (track.time, event) }
        }
        let (confirmedAt, event) = try #require(arrival)
        guard case .arrived(let at, let mooring) = event else {
            Issue.record("Expected an arrival, got \(event)")
            return
        }
        let stoppedAt = try #require(firstSlow)
        #expect(at == stoppedAt)
        #expect(confirmedAt == stoppedAt + 600)
        // The mean of where the boat lay while it stopped: near the middle of its swing.
        #expect(distance(from: mooring, toEast: anchor.east, north: anchor.north - 30) < 25)
        #expect(detector.phase == .moored)
        #expect(detector.demand == .lowPower)
        #expect(detector.mooring == mooring)

        // Two hours later, weighs anchor and sails off at 2.5 m/s.
        track.time += 7200
        track.east = anchor.east
        track.north = anchor.north
        var departedAt: Double?
        for _ in 0..<300 {
            if case .departed(let at, _) = detector.ingest(track.advance(speed: 2.5, course: 270)) {
                departedAt = at
                break
            }
        }
        #expect(departedAt == confirmedAt + 7201)
        #expect(detector.phase == .underway)
    }

    @Test func speedBetweenTheThresholdsKeepsTheDepartureRunAndASlowFixResetsIt() throws {
        var detector = Detector.moored(at: VoyageMooring(latitude: 0, longitude: 0))
        var events: [(Double, Detector.Event)] = []
        // 2 m/s east, except two fixes at 0.7 m/s (kept) and one at 0.3 m/s at t=40 (reset).
        for second in 0...200 {
            let t = Double(second)
            let speed = second == 20 || second == 21 ? 0.7 : second == 40 ? 0.3 : 2
            if let event = detector.ingest(fix(t, east: 2 * t, speed: speed, course: 90)) { events.append((t, event)) }
        }
        let (confirmedAt, event) = try #require(events.first)
        #expect(events.count == 1)
        // The run restarts at t=41, so the 60 s hold ends at t=101.
        #expect(confirmedAt == 101)
        guard case .departed(let at, _) = event else {
            Issue.record("Expected a departure, got \(event)")
            return
        }
        #expect(at == 0)
    }

    @Test func lowPowerFixesWithoutSpeedWakeOnDistanceAndAFalseAlarmSleepsAgain() {
        var detector = Detector.moored()
        #expect(detector.ingest(fix(0, speed: nil, accuracy: 10)) == nil)
        // A coarse fix 100 m away does not wake: 100 m minus 65 m of accuracy is inside
        // 75 m. It barely moves the mooring either.
        #expect(detector.ingest(fix(60, east: 100, speed: nil, accuracy: 65)) == nil)
        #expect(detector.phase == .moored)
        #expect(detector.ingest(fix(120, east: 100, speed: nil, accuracy: 10)) == nil)
        #expect(detector.phase == .departing)
        #expect(detector.demand == .navigation)
        // Full GPS shows the boat sitting still: back to moored after the timeout,
        // with the mooring moved to where the boat now is.
        for t in stride(from: 121.0, through: 420, by: 1) {
            #expect(detector.ingest(fix(t, east: 100, speed: 0.1)) == nil)
        }
        #expect(detector.phase == .moored)
        #expect(detector.mooring.map { distance(from: $0, toEast: 100, north: 0) } ?? .infinity < 1)
    }

    @Test func aLegStartedAtTheDockStaysOpenWhileTheBoatWaits() {
        var detector = Detector.moored()
        var noise = Noise(seed: 6)
        for t in stride(from: 0.0, to: 2400, by: 1) {
            let drift = fix(t, east: noise.signed(4), north: noise.signed(4), speed: noise.unit() * 0.3)
            #expect(detector.ingest(drift) == nil)
        }
        #expect(detector.phase == .moored)
    }

    @Test func ignoresUnusableAndOutOfOrderFixes() {
        var detector = Detector.underway()
        #expect(detector.ingest(fix(100, speed: 0)) == nil)
        #expect(detector.phase == .arriving)
        #expect(detector.ingest(fix(99, speed: 3)) == nil)  // Older than the last fix.
        #expect(detector.ingest(fix(101, speed: 3, accuracy: 500)) == nil)  // Unusable accuracy.
        #expect(detector.ingest(fix(102, speed: -1)) == nil)  // Invalid speed.
        #expect(detector.phase == .arriving)
        if case .arrived(let at, _) = detector.ingest(fix(700, speed: 0), stationaryBefore: true) {
            #expect(at == 100)
        } else {
            Issue.record("Expected an arrival")
        }
    }

    /// Review of #217: silence in the stream must not count towards a hold, because the
    /// boat may have moved unseen.
    @Test func silenceRestartsTheDepartureHold() {
        var detector = Detector.moored(at: VoyageMooring(latitude: 0, longitude: 0))
        #expect(detector.ingest(fix(0, speed: 1.5)) == nil)
        #expect(detector.phase == .departing)
        #expect(detector.ingest(fix(90, east: 170, speed: 0.7)) == nil)
        #expect(detector.phase == .departing)
        // With coverage again, the hold runs from the next fast fix.
        #expect(detector.ingest(fix(91, east: 172, speed: 2)) == nil)
        var departedAt: Double?
        for t in stride(from: 92.0, through: 160, by: 1) {
            if case .departed(let at, _) = detector.ingest(fix(t, east: 172 + 2 * (t - 91), speed: 2)) {
                #expect(at == 0)
                departedAt = t
                break
            }
        }
        #expect(departedAt == 151)
    }

    @Test(arguments: [false, true])
    func silenceRestartsTheArrivalHoldUnlessTheCaptureWasStationary(stationaryBefore: Bool) {
        var detector = Detector.underway()
        #expect(detector.ingest(fix(0, speed: 0.2)) == nil)
        let event = detector.ingest(fix(601, east: 25, speed: 0.2), stationaryBefore: stationaryBefore)
        if stationaryBefore {
            #expect(event.map { if case .arrived(let at, _) = $0 { at == 0 } else { false } } == true)
            #expect(detector.phase == .moored)
        } else {
            #expect(event == nil)
            #expect(detector.phase == .arriving)
            // The stop now runs from the fix after the silence.
            #expect(detector.ingest(fix(1200, east: 25, speed: 0.1), stationaryBefore: true) == nil)
            #expect(detector.ingest(fix(1201, east: 25, speed: 0.1)) != nil)
        }
    }

    /// Review of #217: a fix after the wake timeout must not confirm the old departure.
    @Test func aDepartureMustBeConfirmedBeforeTheWakeTimesOut() throws {
        var detector = Detector.moored(at: VoyageMooring(latitude: 0, longitude: 0))
        for second in 0..<300 {
            let t = Double(second)
            #expect(detector.ingest(fix(t, east: min(2 * t, 154), speed: 2, course: 90)) == nil)
        }
        #expect(detector.ingest(fix(301, east: 158, speed: 2, course: 90)) == nil)
        // Still making way, so it wakes again from here, measured from the same berth.
        #expect(detector.phase == .departing)
        let mooring = try #require(detector.mooring)
        #expect(distance(from: mooring, toEast: 0, north: 0) < 1)
        // Re-check of #217: the fresh wake still confirms a real departure.
        var departure: (confirmedAt: Double, at: Double)?
        for t in stride(from: 302.0, through: 400, by: 1) {
            if case .departed(let at, _) = detector.ingest(fix(t, east: 158 + 2 * (t - 301), speed: 2, course: 90)) {
                departure = (t, at)
                break
            }
        }
        #expect(departure?.confirmedAt == 361)
        #expect(departure?.at == 301)
    }

    /// Re-check of #217: a boat still moving below `underwayAbove` at the wake timeout
    /// keeps the original mooring, so the departure that follows is still confirmed.
    @Test func aSlowlyMovingBoatAtTheTimeoutKeepsTheMooring() throws {
        var detector = Detector.moored(at: VoyageMooring(latitude: 0, longitude: 0))
        #expect(detector.ingest(fix(0, east: 80, speed: nil)) == nil)
        #expect(detector.phase == .departing)
        #expect(detector.ingest(fix(25, east: 120, speed: 0.7)) == nil)
        #expect(detector.ingest(fix(50, east: 140, speed: 0.7)) == nil)
        for t in stride(from: 75.0, through: 300, by: 25) {
            #expect(detector.ingest(fix(t, east: 158, speed: 0.7)) == nil)
        }
        #expect(detector.phase == .departing)
        let mooring = try #require(detector.mooring)
        #expect(distance(from: mooring, toEast: 0, north: 0) < 1)
        var departure: (confirmedAt: Double, at: Double)?
        for t in stride(from: 301.0, through: 400, by: 1) {
            if case .departed(let at, _) = detector.ingest(fix(t, east: 158 + 1.2 * (t - 300), speed: 1.2)) {
                departure = (t, at)
                break
            }
        }
        #expect(departure?.confirmedAt == 361)
        #expect(departure?.at == 300)
    }

    /// Re-check of #217: a fix making way at the timeout, still inside the wake radius,
    /// starts the next wake so the hold counts from it.
    @Test func aFixMakingWayAtTheTimeoutStartsTheNextWake() {
        var detector = Detector.moored(at: VoyageMooring(latitude: 0, longitude: 0))
        #expect(detector.ingest(fix(0, speed: 1.2)) == nil)  // A sheer wakes the detector.
        for t in stride(from: 30.0, to: 300, by: 30) { #expect(detector.ingest(fix(t, speed: 0.3)) == nil) }
        var departure: (confirmedAt: Double, at: Double)?
        for t in stride(from: 300.0, through: 361, by: 1) {
            let speed = t == 361 ? 0.4 : 1.5
            if case .departed(let at, _) = detector.ingest(fix(t, east: 70 + 1.5 * (t - 300), speed: speed)) {
                departure = (t, at)
                break
            }
        }
        #expect(departure?.confirmedAt == 360)
        #expect(departure?.at == 300)
    }

    /// Re-check of #217: a reported stationary pause is not time spent making way.
    @Test func aStationaryPauseRestartsTheDepartureRun() {
        var detector = Detector.moored(at: VoyageMooring(latitude: 0, longitude: 0))
        #expect(detector.ingest(fix(0, east: 154, speed: 1.5)) == nil)
        // Stopped for 90 s, then moving again: the run restarts at t=90.
        var confirmedAt: Double?
        for t in stride(from: 90.0, through: 200, by: 1) {
            let position = fix(t, east: 156 + 1.5 * (t - 90), speed: 1.5)
            if case .departed(let at, _) = detector.ingest(position, stationaryBefore: t == 90) {
                #expect(at == 0)
                confirmedAt = t
                break
            }
        }
        #expect(confirmedAt == 150)
    }

    // MARK: Sampling policy

    @Test func keepsFixesEarlyOnceTheBoatHasMovedTheMaximumSpacing() {
        var sampling = VoyageSampling(startedAt: 100, acceptsFrom: 100, lastSaved: nil, interrupted: false)
        var track = Track(time: 99)
        // At 20 m/s the boat is clearly 100 m away (105 m with 5 m accuracy) after 6 s.
        let kept = (0..<30).compactMap { _ in sampling.ingest(track.advance(speed: 20, course: 90)) }
        #expect(kept.map(\.position.timestamp) == [100, 106, 112, 118, 124])
    }

    /// Review of #217: coarse jitter without a Doppler speed kept a fix every second.
    @Test func positionJitterDoesNotTriggerTheSpacingRule() {
        var sampling = VoyageSampling(startedAt: 100, acceptsFrom: 100, lastSaved: nil, interrupted: false)
        let kept = (0..<9).compactMap { index in
            let east = index.isMultiple(of: 2) ? 65.0 : -65
            return sampling.ingest(fix(100 + Double(index), east: east, speed: nil, accuracy: 90))
        }
        #expect(kept.map(\.position.timestamp) == [100, 108])
    }

    @Test func documentedCadences() {
        let policy = VoyageSamplingPolicy.standard
        #expect(policy.underwayInterval == 8)
        #expect(policy.turningInterval == 5)
        #expect(policy.stoppedInterval == 60)
        #expect(policy.maxSpacing == 100)
        #expect(!policy.isStopped(speed: nil, wasStopped: true))
        #expect(policy.isStopped(speed: 0.6, wasStopped: true))
        #expect(!policy.isStopped(speed: 0.6, wasStopped: false))
    }

    // MARK: Helpers

    private func fix(
        _ time: Double, east: Double = 0, north: Double = 0, speed: Double?, course: Double? = nil,
        accuracy: Double = 5, longitude: Double = 0
    ) -> VoyagePosition {
        let point = offset(east: east, north: north, longitude: longitude)
        return VoyagePosition(
            timestamp: time, latitude: point.lat, longitude: point.lon, horizontalAccuracy: accuracy,
            speed: speed, course: course)
    }

    private func offset(east: Double, north: Double, longitude: Double = 0) -> (lat: Double, lon: Double) {
        let range = (east * east + north * north).squareRoot()
        let bearing = (atan2(east, north) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
        return Geo.destination(lat: 0, lon: longitude, bearing: bearing, distance: range)
    }

    private func distance(
        from mooring: VoyageMooring, toEast east: Double, north: Double, longitude: Double = 0
    ) -> Double {
        let point = offset(east: east, north: north, longitude: longitude)
        return Geo.distance(lat1: mooring.latitude, lon1: mooring.longitude, lat2: point.lat, lon2: point.lon)
    }

    /// Dead reckoning at 1 Hz (or `seconds`), from (0, 0).
    private struct Track {
        var time: Double = 0
        var east = 0.0
        var north = 0.0

        mutating func advance(speed: Double, course: Double, seconds: Double = 1) -> VoyagePosition {
            if seconds == 1 { time += 1 }
            east += speed * seconds * sin(course * .pi / 180)
            north += speed * seconds * cos(course * .pi / 180)
            let range = (east * east + north * north).squareRoot()
            let bearing = (atan2(east, north) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
            let point = Geo.destination(lat: 0, lon: 0, bearing: bearing, distance: range)
            return VoyagePosition(
                timestamp: time, latitude: point.lat, longitude: point.lon, horizontalAccuracy: 5,
                speed: speed, course: course)
        }
    }

    /// A deterministic xorshift generator, so the noisy tracks are the same every run.
    private struct Noise {
        var state: UInt64

        init(seed: UInt64) { state = seed &* 0x9E37_79B9_7F4A_7C15 | 1 }

        mutating func unit() -> Double {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return Double(state >> 11) / Double(1 << 53)
        }

        mutating func signed(_ magnitude: Double) -> Double { (unit() * 2 - 1) * magnitude }
    }
}
