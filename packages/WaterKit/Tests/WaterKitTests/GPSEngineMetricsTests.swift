import Foundation
import Testing

@testable import WaterKit

/// Regression tests from the shared-metrics reviews: stationary jitter, GPS outages,
/// untrusted Doppler readings, speed windows across gaps and re-anchors, pre-start fixes
/// and paused vehicle legs (docs/metrics.md "GPS cleaning", "Distance", "Speed", "Moving
/// time and auto-pause"). Synthetic routes head east from (0, 0).
@Suite struct GPSEngineMetricsTests {
    private static func fix(
        _ t: Double, metres: Double, speed: Double?, hacc: Double = 5, speedAccuracy: Double? = nil
    ) -> GPSFix {
        let point = Geo.destination(lat: 0, lon: 0, bearing: 90, distance: metres)
        return GPSFix(
            t: t, latitude: point.lat, longitude: point.lon, horizontalAccuracy: hacc, speed: speed,
            speedAccuracy: speedAccuracy)
    }

    /// 1 Hz fixes at a steady speed from `start` meters.
    private static func steady(_ range: ClosedRange<Int>, speed: Double, from start: Double = 0) -> [GPSFix] {
        range.map { Self.fix(Double($0), metres: start + speed * Double($0 - range.lowerBound), speed: speed) }
    }

    private static func run(_ sport: Sport, _ samples: [Sample], autoPause: Bool? = nil) -> SessionEngine {
        var profile = SportProfile.standard(for: sport)
        if let autoPause { profile.autoPause.enabled = autoPause }
        var engine = SessionEngine(profile: profile)
        for sample in samples.sorted(by: { $0.t < $1.t }) { engine.ingest(sample) }
        return engine
    }

    private static func run(_ sport: Sport, _ fixes: [GPSFix], autoPause: Bool? = nil) -> SessionEngine {
        run(sport, fixes.map(Sample.gps), autoPause: autoPause)
    }

    // MARK: - Stationary jitter

    /// motorboat.md #4: an hour at a berth, positions alternating ±3 m with Doppler 0,
    /// logged 21.6 km (11.66 nm) at a 6 m/s average.
    @Test func stationaryJitterAddsNoDistanceOrAverageSpeed() {
        let berth = (0...3600).map { Self.fix(Double($0), metres: $0 % 2 == 0 ? 3 : -3, speed: 0) }
        let m = Self.run(.motorboating, berth).snapshot
        #expect(m.acceptedFixes == 3601)
        #expect(m.movingTime == 3600)
        #expect(m.distance == 0)
        #expect(m.averageSpeed == 0)
        #expect(m.maxSpeed10s == 0)
    }

    /// windsurf.md #5: 10 s waiting with positions 4 m either side and Doppler 0 logged
    /// 80 m and an 8 m/s average. core.md #5 is the same with auto-pause off.
    @Test func stationaryJitterGivesNoPositionalAverage() {
        let waiting = (0...10).map { Self.fix(Double($0), metres: $0 % 2 == 0 ? 4 : -4, speed: 0) }
        for sport in [Sport.windsurfing, .sailing, .kayak] {
            let m = Self.run(sport, waiting, autoPause: false).snapshot
            #expect(m.distance == 0)
            #expect(m.averageSpeed == 0)
            #expect(m.currentLap.averageSpeed == 0)
        }
    }

    /// Slow Doppler readings still bound jitter: 0.2 m/s allows 0.2 m a second, not 8 m.
    @Test func slowDriftCountsAtMostTheDopplerDistance() {
        let drift = (0...60).map { Self.fix(Double($0), metres: $0 % 2 == 0 ? 4 : -4, speed: 0.2) }
        let m = Self.run(.sailing, drift).snapshot
        #expect(abs(m.distance - 0.2 * 60) < 1e-6)
    }

    // MARK: - GPS outages

    /// motorboat.md #5: a 600 s run at 10 m/s with 360 s of 40 m accuracy kept 2.39 of 6 km
    /// and 3:59 of 10:00. The boat was under way at both ends, so the gap is bridged.
    @Test func anOutageWhileUnderWayKeepsItsDistanceAndTime() {
        var fixes = Self.steady(0...600, speed: 10)
        for i in 121...480 { fixes[i].horizontalAccuracy = 40 }
        let m = Self.run(.motorboating, fixes).snapshot
        #expect(m.rejectedFixes == 360)
        #expect(abs(m.distance - 6_000) < 1e-3)
        #expect(m.movingTime == 600)
        #expect(m.underWayTime == 600)
    }

    /// core.md #6: two slow fixes 11 s apart confirmed a 10 s auto-pause from time nobody
    /// observed.
    @Test func anOutageCannotSatisfyThePauseHold() {
        let fixes = [Self.fix(0, metres: 0, speed: 0.3), Self.fix(11, metres: 3.3, speed: 0.3)]
        let engine = Self.run(.kayak, fixes)
        #expect(engine.generatedEvents.isEmpty)
        #expect(engine.snapshot.pauseState == .moving)
        // Slow at both ends, so the gap is unknown time, not moving time.
        #expect(engine.snapshot.movingTime == 0)
    }

    /// core.md #6: accepted fixes without a speed kept a pending slow mark, so t = 0 and
    /// t = 11 at 0.3 m/s with no speed in between confirmed a pause.
    @Test func fixesWithoutSpeedBreakThePauseHold() {
        var fixes = (0...11).map { Self.fix(Double($0), metres: 0.3 * Double($0), speed: nil) }
        fixes[0].speed = 0.3
        fixes[11].speed = 0.3
        let engine = Self.run(.kayak, fixes)
        #expect(engine.generatedEvents.isEmpty)
        #expect(engine.snapshot.pauseState == .moving)
    }

    /// core.md #6: one 0.8 m/s fix after a 5 s interval resumed and credited the 5 s.
    @Test func oneFastFixAfterALongIntervalDoesNotResume() {
        var fixes = (0...11).map { Self.fix(Double($0), metres: 0, speed: 0.3) }
        fixes.append(Self.fix(16, metres: 4, speed: 0.8))
        var engine = Self.run(.kayak, fixes)
        #expect(engine.generatedEvents.map(\.type) == [.pause])
        #expect(engine.snapshot.pauseState == .autoPaused)
        #expect(engine.snapshot.movingTime == 0)
        // A second fast fix confirms the hold, dated back as before.
        engine.ingest(.gps(Self.fix(17, metres: 4.8, speed: 0.8)))
        #expect(engine.generatedEvents.map(\.type) == [.pause, .resume])
        #expect(engine.generatedEvents.last?.t == 11)
        #expect(engine.snapshot.movingTime == 6)
    }

    // MARK: - Untrusted Doppler

    /// windsurf.md #1: speeds 8, 15, 8 a second apart with the 15 at 10 m/s speed accuracy
    /// turned a steady 8 m/s run's 2 s best into 11.5 m/s.
    @Test func anUntrustedReadingCannotSetABest() {
        var fixes = Self.steady(0...20, speed: 8)
        fixes[10].speed = 15
        fixes[10].speedAccuracy = 10
        let m = Self.run(.windsurfing, fixes).snapshot
        #expect(m.rejectedFixes == 0)
        #expect(m.maxSpeed2s == 8)
        #expect(m.maxSpeed10s == 8)
        #expect(m.speedCategories?.peak2s?.speed == 8)
    }

    /// core.md #7: a coherent run whose speed accuracy is 20 m/s qualified as a best.
    @Test func readingsWithPoorSpeedAccuracyAreUnknown() {
        let fixes = Self.steady(0...20, speed: 4).map { fix -> GPSFix in
            var fix = fix
            fix.speedAccuracy = 20
            return fix
        }
        let m = Self.run(.sailing, fixes).snapshot
        #expect(m.maxSpeed2s == nil)
        #expect(m.maxSpeed10s == nil)
        #expect(m.speed == nil)
        // The positions still count, with nothing to bound them.
        #expect(abs(m.distance - 80) < 1e-6)
    }

    @Test func trustedSpeedAcceptsMissingAccuracyAndRejectsPoorOrInvalid() {
        let config = GPSFilter.Config()
        let base = Self.fix(0, metres: 0, speed: 5)
        var fix = base
        #expect(config.trustedSpeed(of: fix) == 5)
        fix.speedAccuracy = 2
        #expect(config.trustedSpeed(of: fix) == 5)
        fix.speedAccuracy = 2.01
        #expect(config.trustedSpeed(of: fix) == nil)
        fix.speedAccuracy = .nan
        #expect(config.trustedSpeed(of: fix) == nil)
        fix = base
        fix.speed = -1
        #expect(config.trustedSpeed(of: fix) == nil)
    }

    // MARK: - Windows across gaps and re-anchors

    /// windsurf.md #2: two fixes 10 s and 120 m apart, both 12 m/s, made a 10 s and a 100 m best.
    @Test func windowsDoNotBridgeAGap() {
        let fixes = [Self.fix(0, metres: 0, speed: 12), Self.fix(10, metres: 120, speed: 12)]
        let m = Self.run(.windsurfing, fixes).snapshot
        #expect(m.maxSpeed10s == nil)
        #expect(m.speedCategories?.best100m == nil)
    }

    /// core.md #7: 1 m/s, five rejected fixes, then a re-anchor 200 m away at 5 m/s made a
    /// 2.2 m/s 10 s best across the re-anchor.
    @Test func windowsDoNotSpanAReanchor() {
        let before: [GPSFix] = (0...4).map { Self.fix(Double($0), metres: Double($0), speed: 1) }
        let rejected: [GPSFix] = (5...9).map { Self.fix(Double($0), metres: Double($0), speed: 1, hacc: 40) }
        let after: [GPSFix] = (10...14).map { Self.fix(Double($0), metres: 200 + 5 * Double($0 - 10), speed: 5) }
        let fixes = before + rejected + after
        let m = Self.run(.sailing, fixes).snapshot
        #expect(m.rejectedFixes == 5)
        #expect(m.maxSpeed10s == nil)
        #expect(m.maxSpeed2s == 5)
        // The 196 m jump in 6 s is more than 5 m/s covers, so the step is not bridged.
        #expect(abs(m.distance - (4 + 20)) < 1e-6)
        #expect(m.movingTime == 8)
    }

    /// windsurf.md #2: 8 m/s, five rejected 1 km jumps, then 35 m/s from a re-anchor
    /// scored 26.9 m/s for 10 s across the recovery.
    @Test func categoriesDoNotSpanARecovery() {
        let jumps: [GPSFix] = (1...5).map { Self.fix(Double($0), metres: 1_000, speed: 8) }
        let after: [GPSFix] = (6...10).map { Self.fix(Double($0), metres: 2_000 + 35 * Double($0 - 6), speed: 35) }
        let fixes = [Self.fix(0, metres: 0, speed: 8)] + jumps + after
        let m = Self.run(.windsurfing, fixes).snapshot
        #expect(m.rejectedFixes == 5)
        #expect(m.maxSpeed10s == nil)
        #expect(m.speedCategories?.best10s == nil)
        #expect(m.maxSpeed2s == 35)
    }

    // MARK: - Session start

    /// core.md #2: a cached fix 8 s before the start, then one 2 s after and 20 m away,
    /// gave 10 s moving in 2 s elapsed, 20 m and a 10 s best.
    @Test func aFixFromBeforeTheStartIsLeftOut() {
        let fixes = [Self.fix(-8, metres: 0, speed: 2, hacc: 4), Self.fix(2, metres: 20, speed: 2, hacc: 4)]
        let m = Self.run(.sailing, fixes).snapshot
        #expect(m.elapsed == 2)
        #expect(m.movingTime == 0)
        #expect(m.distance == 0)
        #expect(m.maxSpeed10s == nil)
        #expect(m.acceptedFixes == 1)
        #expect(m.rejectedFixes == 1)
    }

    // MARK: - Vehicle legs

    /// motorboat.md #6: a trailer leg at 20 m/s set a 38.88 kn best even while the user had
    /// paused the session for it.
    @Test func aPausedTrailerLegSetsNoBest() {
        let boat = Self.steady(0...99, speed: 8)
        let trailer = Self.steady(101...400, speed: 20, from: 800)
        let samples =
            (boat + trailer).map(Sample.gps) + [
                .event(SessionEvent(t: 100, type: .pause))
            ]
        let m = Self.run(.motorboating, samples).snapshot
        #expect(m.maxSpeed2s == 8)
        #expect(m.maxSpeed10s == 8)
        #expect(m.maxSpeed10sRange.map { $0.upperBound <= 99 } == true)
        #expect(abs(m.distance - 8 * 99) < 1e-6)
    }

    @Test func windsurfCategoriesLeaveOutAManualPause() {
        let sailing = Self.steady(0...60, speed: 9)
        let towed = Self.steady(61...200, speed: 15, from: 549)
        let samples = (sailing + towed).map(Sample.gps) + [.event(SessionEvent(t: 60.5, type: .pause))]
        let m = Self.run(.windsurfing, samples).snapshot
        #expect(m.maxSpeed10s == 9)
        #expect(m.speedCategories.flatMap(\.best500m).map { abs($0.speed - 9) < 1e-9 } == true)
        #expect(m.speedCategories.flatMap(\.best100m).map { abs($0.speed - 9) < 1e-9 } == true)
    }

    // MARK: - Review regressions (PR #223)

    /// Fixes stamped inside a manual pause but delivered after the resume set a 20 m/s best.
    @Test func lateFixesFromAPausedLegSetNoBest() {
        var engine = SessionEngine(sport: .motorboating)
        for t in 0...2 { engine.ingest(.gps(Self.fix(Double(t), metres: 8 * Double(t), speed: 8))) }
        engine.ingest(.event(SessionEvent(t: 3, type: .pause)))
        engine.ingest(.event(SessionEvent(t: 10, type: .resume)))
        for t in 6...8 { engine.ingest(.gps(Self.fix(Double(t), metres: 48 + 20 * Double(t - 6), speed: 20))) }
        // Stamped before the resume the engine already has: paused, as the replay finds them.
        #expect(engine.snapshot.acceptedFixes == 6)
        #expect(engine.snapshot.rejectedFixes == 0)
        #expect(engine.snapshot.maxSpeed2s == 8)
        #expect(engine.snapshot.maxSpeed2sRange == 0...2)
        // Re-check regression: they added 40 m and 2 s of moving and engine time.
        #expect(abs(engine.snapshot.distance - 16) < 1e-6)
        #expect(engine.snapshot.movingTime == 2)
        #expect(engine.snapshot.underWayTime == 2)
        // The first fix after them starts afresh, as after any resume.
        engine.ingest(.gps(Self.fix(11, metres: 148, speed: 20)))
        engine.ingest(.gps(Self.fix(12, metres: 168, speed: 20)))
        #expect(abs(engine.snapshot.distance - 36) < 1e-6)
        #expect(engine.snapshot.movingTime == 3)
    }

    /// Re-check regression: a second pause replaced the first one's range, so late fixes
    /// from the first pause set a 20 m/s best.
    @Test func lateFixesFromAnEarlierPauseSetNoBest() {
        var engine = SessionEngine(sport: .motorboating)
        for t in 0...2 { engine.ingest(.gps(Self.fix(Double(t), metres: 8 * Double(t), speed: 8))) }
        for (t, type) in [(3.0, EventType.pause), (10, .resume), (11, .pause), (12, .resume)] {
            engine.ingest(.event(SessionEvent(t: t, type: type)))
        }
        for t in 6...8 { engine.ingest(.gps(Self.fix(Double(t), metres: 48 + 20 * Double(t - 6), speed: 20))) }
        #expect(engine.snapshot.maxSpeed2s == 8)
        #expect(engine.snapshot.maxSpeed2sRange == 0...2)
        #expect(abs(engine.snapshot.distance - 16) < 1e-6)
    }

    /// Second re-check regression: a delayed batch across two pauses. The fix at 10 s
    /// (between them) cleared the resume's interval break, so 11 → 13 s counted across the
    /// second pause: 96 m, 6 s and a 20 m/s best.
    @Test func aDelayedBatchCannotBridgeASecondPause() {
        var engine = SessionEngine(sport: .motorboating)
        for t in 0...2 { engine.ingest(.gps(Self.fix(Double(t), metres: 8 * Double(t), speed: 8))) }
        for (t, type) in [(3.0, EventType.pause), (9, .resume), (11.1, .pause), (12.9, .resume)] {
            engine.ingest(.event(SessionEvent(t: t, type: type)))
        }
        for (t, metres) in [(6.0, 48.0), (7, 68), (8, 88), (10, 128), (11, 148), (13, 188), (14, 208)] {
            engine.ingest(.gps(Self.fix(t, metres: metres, speed: 20)))
        }
        let m = engine.snapshot
        // 6–8 s are paused; 10–11 s lies between the pauses and counts; 13 s starts afresh.
        #expect(m.rejectedFixes == 0)
        #expect(abs(m.distance - 56) < 1e-6)
        #expect(m.movingTime == 4)
        #expect(m.underWayTime == 4)
        #expect(m.maxSpeed2s == 8)
        #expect(m.maxSpeed2sRange == 0...2)
    }

    /// Second re-check regression: a vehicle stop delivered after the resume, but stamped
    /// in the pause, started a speed run: a 3 m/s 2 s best over 13...15.
    @Test func aLateTransportStopCannotStartASpeedRun() {
        var engine = SessionEngine(sport: .kayak)
        engine.ingest(.event(SessionEvent(t: 0, type: .pause)))
        engine.ingest(.event(SessionEvent(t: 14, type: .resume)))
        for t in 1...11 { engine.ingest(.gps(Self.fix(Double(t), metres: 10 * Double(t - 1), speed: 10))) }
        engine.ingest(.gps(Self.fix(13, metres: 110, speed: 0)))
        engine.ingest(.gps(Self.fix(15, metres: 116, speed: 6)))
        // The leg is found in the pause, as the replay finds it, and adds nothing.
        #expect(engine.snapshot.acceptedFixes == 13)
        #expect(engine.snapshot.maxSpeed2s == nil)
        #expect(engine.transportIntervals == [1...13])
        #expect(engine.snapshot.movingTime == 0)
        #expect(engine.snapshot.distance == 0)
    }

    /// Third re-check regression: late fixes were left out of the GPS filter too, so it
    /// judged the next on-time fixes against the pre-pause position and rejected them all.
    @Test func lateFixesStillKeepTheGPSFilterFollowing() {
        var engine = SessionEngine(sport: .motorboating)
        engine.ingest(.gps(Self.fix(0, metres: 0, speed: 0)))
        engine.ingest(.event(SessionEvent(t: 1, type: .pause)))
        engine.ingest(.event(SessionEvent(t: 8, type: .resume)))
        engine.ingest(.gps(Self.fix(3, metres: 30, speed: 15)))
        engine.ingest(.gps(Self.fix(7, metres: 70, speed: 0)))
        for t in 9...13 { engine.ingest(.gps(Self.fix(Double(t), metres: 70 + 2 * Double(t - 9), speed: 2))) }
        let m = engine.snapshot
        #expect(m.rejectedFixes == 0)
        #expect(m.acceptedFixes == 8)
        // The first fix after the resume starts afresh: 9 → 13 s, 8 m.
        #expect(abs(m.distance - 8) < 1e-6)
        #expect(m.movingTime == 4)
        #expect(m.maxSpeed2s == 2)
    }

    /// Fourth re-check regression: late fixes older than the filter's last fix counted as
    /// rejections, so the next on-time fix re-anchored and lost its step.
    @Test func lateFixesOlderThanTheLastFixDoNotForceAReanchor() {
        var engine = SessionEngine(sport: .motorboating)
        engine.ingest(.gps(Self.fix(0, metres: 0, speed: 0.8)))
        engine.ingest(.event(SessionEvent(t: 1, type: .pause)))
        engine.ingest(.event(SessionEvent(t: 2, type: .resume)))
        engine.ingest(.gps(Self.fix(3, metres: 2.4, speed: 0.8)))
        for t in [1.1, 1.3, 1.5, 1.7, 1.9] { engine.ingest(.gps(Self.fix(t, metres: 0.8 * t, speed: 0.8))) }
        engine.ingest(.gps(Self.fix(4, metres: 3.2, speed: 0.8)))
        engine.ingest(.gps(Self.fix(5, metres: 4, speed: 0.8)))
        let m = engine.snapshot
        #expect(m.movingTime == 2)
        #expect(abs(m.distance - 1.6) < 1e-6)
        #expect(m.maxSpeed2s == 0.8)
    }

    /// Fourth re-check regression: a lap mark inside a bridged gap gave the closed lap none
    /// of the gap, and the next lap all of it.
    @Test func aBridgedGapSplitsAtALapMark() {
        var engine = SessionEngine(sport: .motorboating)
        engine.ingest(.gps(Self.fix(0, metres: 0, speed: 2)))
        engine.ingest(.event(SessionEvent(t: 5, type: .lap)))
        engine.ingest(.gps(Self.fix(10, metres: 20, speed: 2)))
        let m = engine.snapshot
        #expect(m.movingTime == 10)
        let lap = m.laps.first
        #expect(lap?.end == 5)
        #expect(lap?.movingTime == 5)
        #expect(abs((lap?.distance ?? 0) - 10) < 1e-6)
    }

    /// Second re-check regression: a late fix stamped in a pause closed an auto-lap there.
    @Test func aLateFixCannotCloseAnAutoLap() {
        var profile = SportProfile.standard(for: .motorboating)
        profile.autoLapDistance = 10
        var engine = SessionEngine(profile: profile)
        engine.ingest(.gps(Self.fix(0, metres: 0, speed: 22)))
        engine.ingest(.gps(Self.fix(1, metres: 22, speed: 22)))
        engine.ingest(.event(SessionEvent(t: 2, type: .pause)))
        engine.ingest(.event(SessionEvent(t: 4, type: .resume)))
        engine.ingest(.gps(Self.fix(3, metres: 66, speed: 22)))
        #expect(engine.snapshot.laps.map(\.end) == [1])
    }

    /// An hour at a berth (±3 m, Doppler 0) with speed accuracy 0.5 m/s on every third fix
    /// and 3 m/s on the others logged 7.2 km: steps between untrusted readings were unbounded.
    @Test func untrustedReadingsStillBoundJitter() {
        let berth: [GPSFix] = (0...3600).map { (i: Int) -> GPSFix in
            let metres: Double = i % 2 == 0 ? 3 : -3
            let speedAccuracy: Double = i % 3 == 0 ? 0.5 : 3
            return Self.fix(Double(i), metres: metres, speed: 0, speedAccuracy: speedAccuracy)
        }
        let m = Self.run(.motorboating, berth).snapshot
        #expect(m.distance == 0)
        #expect(m.averageSpeed == 0)
    }

    /// 2 m/s at both ends of a 360 s gap, but only 4 m apart: the boat stopped in between.
    /// The gap credited 360 s of moving and engine time.
    @Test func aStopInsideAGapIsNotBridged() {
        let fixes = [Self.fix(0, metres: 0, speed: 2), Self.fix(360, metres: 4, speed: 2)]
        let m = Self.run(.motorboating, fixes).snapshot
        #expect(m.movingTime == 0)
        #expect(m.underWayTime == 0)
        #expect(m.distance == 0)
    }

    /// Untrusted 16 m/s readings between reliable 7 m/s ones made the filter reject every
    /// reliable fix for implausible acceleration, blanking both max speeds.
    @Test func untrustedReadingsDoNotGetReliableFixesRejected() {
        let fixes = (0...10).map { i -> GPSFix in
            let t = Double(i)
            if i == 0 { return Self.fix(t, metres: 0, speed: 8) }
            return i % 2 == 1
                ? Self.fix(t, metres: 8 * t, speed: 16, speedAccuracy: 30)
                : Self.fix(t, metres: 8 * t, speed: 7, speedAccuracy: 0.5)
        }
        let m = Self.run(.sailing, fixes).snapshot
        #expect(m.rejectedFixes == 0)
        #expect(m.maxSpeed2s == 7.5)
        #expect(m.maxSpeed10s.map { abs($0 - 7.1) < 1e-9 } == true)
    }

    /// An untrusted fast reading at 11 s let trusted fixes at 16 and 17 s resume, dated
    /// back to 11 s, although trusted fast readings covered 1 s of the 3 s hold.
    @Test func autoResumeDoesNotDateBackToAnUntrustedReading() {
        var fixes = (0...10).map { Self.fix(Double($0), metres: 0, speed: 0) }
        fixes.append(Self.fix(11, metres: 0, speed: 5, speedAccuracy: 20))
        fixes += [Self.fix(16, metres: 5, speed: 1), Self.fix(17, metres: 6, speed: 1)]
        var engine = Self.run(.kayak, fixes)
        #expect(engine.generatedEvents.map(\.type) == [.pause])
        #expect(engine.snapshot.pauseState == .autoPaused)
        #expect(engine.snapshot.movingTime == 0)
        for t in 18...19 { engine.ingest(.gps(Self.fix(Double(t), metres: Double(t) - 11, speed: 1))) }
        #expect(engine.generatedEvents.map(\.type) == [.pause, .resume])
        #expect(engine.generatedEvents.last?.t == 16)
        #expect(engine.snapshot.movingTime == 3)
    }
}
