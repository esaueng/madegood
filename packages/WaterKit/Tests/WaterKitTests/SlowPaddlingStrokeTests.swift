import Foundation
import Testing

@testable import WaterKit

/// Slow paddling: wrist cycles of 4 s and longer (kayak at 30 spm or less, canoe and SUP at
/// 15 or less), down to kayak at 20 spm and canoe and SUP at 10, at 100 and 50 Hz. The
/// review of the paddling metrics found three problems there (docs/metrics.md "Strokes"):
///
/// - F1: the 0.3 Hz high-pass took more off a slow cycle's fundamental than off its second
///   harmonic, so where the cycle's two halves are of similar size the second counted as a
///   cycle of its own: +28 % to +100 %.
/// - F2: the 3 s axis window was shorter than a cycle, so the axis turned within each cycle
///   and the sign rule moved the peak from lobe to lobe: +5 to +14 % on most seeds at kayak
///   26–29 spm, even with the simulator's default harmonic.
/// - F6: an interval over 4 s was a pause, so kayak below 30 spm (canoe and SUP below 15)
///   had no stroke rate, and the average read 1–3 spm high just above.
///
/// The cadence (from the autocorrelation of the six channels) now sets the band's low edge,
/// the axis window and the longest interval that is not a pause. The PLAN §5 bar applies:
/// the count within ±3 %, the rate within ±2 spm.
@Suite struct SlowPaddlingStrokeTests {
    struct Case: Sendable, CustomTestStringConvertible {
        var sport: Sport
        var strokeRate: Double
        var harmonic = 0.35
        var testDescription: String { "\(sport) \(strokeRate) spm, harmonic \(harmonic)" }
    }

    struct Run {
        var output: PaddleMotionSimulator.Output
        var count: Int
        var average: Double?
        /// Live readings once a second after `settle`: the rate shown and the true rate over
        /// the cycles before the last one found (nil where none is shown).
        var live: [(t: Double, rate: Double?, truth: Double?)]
        var signDecisions: Int
    }

    /// Two seeds for the grids of rates and harmonics, three where #178 erred by seed.
    static let seeds: [UInt64] = [1, 2]
    static let sampleRates = [100.0, 50.0]
    static let duration = 300.0

    /// The session-detail count and average rate, and the live rate once a second.
    static func run(_ test: Case, seed: UInt64, sampleRate: Double, settle: Double = 40) -> Run {
        var simulator = PaddleMotionSimulator(
            sport: test.sport, segments: [.init(duration: duration, strokeRate: test.strokeRate)])
        simulator.harmonic = test.harmonic
        simulator.seed = seed
        let output = simulator.generate()
        let motion =
            sampleRate == 50 ? StrokeRateInvarianceTests.decimated(output.samples) : output.samples
        var detector = StrokeDetector(sport: test.sport, recordsCycles: true)
        let strokesPerCycle = detector.strokesPerCycle
        var live: [(Double, Double?, Double?)] = []
        var next = settle
        for sample in motion {
            detector.ingest(sample)
            guard sample.t >= next else { continue }
            next += 1
            let snapshot = detector.snapshot
            var truth: Double?
            if let last = snapshot.lastStrokeAt {
                let times = output.cycleTimes
                if let end = times.indices.min(by: { abs(times[$0] - last) < abs(times[$1] - last) }), end >= 2 {
                    let cycles = min(6, end)
                    truth = 60 * Double(cycles * strokesPerCycle) / (times[end] - times[end - cycles])
                }
            }
            live.append((sample.t, snapshot.strokeRate, truth))
        }
        detector.finish()
        let strokes = StrokeAnalysis.expand(detector.cycles, strokesPerCycle: strokesPerCycle)
        let analysis = StrokeAnalysis(
            detection: .init(cycles: detector.cycles, strokes: strokes), sport: test.sport, distance: nil)
        return Run(
            output: output, count: analysis.strokeCount, average: analysis.averageStrokeRate, live: live,
            signDecisions: detector.signDecisionLog.count)
    }

    static func expectCount(_ run: Run, _ label: String, sourceLocation: SourceLocation = #_sourceLocation) {
        let truth = Double(run.output.strokeCount)
        let error = (Double(run.count) - truth) / truth
        #expect(
            abs(error) <= 0.03, "\(label): counted \(run.count) of \(run.output.strokeCount)",
            sourceLocation: sourceLocation)
    }

    /// F1: two halves of similar size (harmonic 0.7 and 1.0, as near-symmetric kayak blades
    /// make) at cycles of 4–6 s. On #178 at dee64ab: +100 % at kayak 20 spm, +28 to +52 % at
    /// 24, +84 to +97 % at 28 with harmonic 1.0; canoe and SUP the same at half the rate.
    static let similarHalves: [Case] = [Sport.kayak, .canoe, .sup].flatMap { sport in
        let rates: [Double] = sport == .kayak ? [20, 24, 28] : [10, 12, 14]
        return rates.flatMap { rate in [0.7, 1.0].map { Case(sport: sport, strokeRate: rate, harmonic: $0) } }
    }

    @Test(arguments: similarHalves)
    func slowCyclesWithSimilarHalvesCountOnce(_ test: Case) {
        for seed in Self.seeds {
            for sampleRate in Self.sampleRates {
                let run = Self.run(test, seed: seed, sampleRate: sampleRate)
                Self.expectCount(run, "seed \(seed), \(sampleRate) Hz")
            }
        }
    }

    /// F2: the simulator's default harmonic, where main counted exactly and #178 at dee64ab
    /// counted +5 to +14 % (79 sign decisions in 300 s at kayak 28 spm, against 2 at 32).
    static let defaultHarmonic: [Case] = [
        Case(sport: .kayak, strokeRate: 26), Case(sport: .kayak, strokeRate: 28),
        Case(sport: .kayak, strokeRate: 29), Case(sport: .canoe, strokeRate: 14),
        Case(sport: .sup, strokeRate: 14),
    ]

    @Test(arguments: defaultHarmonic)
    func slowCyclesKeepTheirLobe(_ test: Case) {
        for seed in Self.seeds + [3] {
            for sampleRate in Self.sampleRates {
                let run = Self.run(test, seed: seed, sampleRate: sampleRate)
                Self.expectCount(run, "seed \(seed), \(sampleRate) Hz")
                // An axis window of at least a cycle does not turn within it.
                #expect(run.signDecisions <= 6, "seed \(seed), \(sampleRate) Hz: \(run.signDecisions) sign decisions")
            }
        }
    }

    /// F6: the live rate is shown and within ±2 spm of the true recent rate from 40 s on,
    /// and the average within ±2 spm. On #178 at dee64ab kayak at 20–24 spm (canoe and SUP
    /// at 10–12) had no rate, and at 28 spm the average read 30.6–31.1.
    static let slowRates: [Case] = [
        Case(sport: .kayak, strokeRate: 20), Case(sport: .kayak, strokeRate: 24),
        Case(sport: .kayak, strokeRate: 28), Case(sport: .kayak, strokeRate: 30),
        Case(sport: .canoe, strokeRate: 10), Case(sport: .canoe, strokeRate: 12),
        Case(sport: .sup, strokeRate: 14), Case(sport: .sup, strokeRate: 15),
    ]

    @Test(arguments: slowRates)
    func slowPaddlingHasARate(_ test: Case) {
        for seed in Self.seeds {
            for sampleRate in Self.sampleRates {
                let run = Self.run(test, seed: seed, sampleRate: sampleRate)
                let label = "seed \(seed), \(sampleRate) Hz"
                Self.expectCount(run, label)
                guard let average = run.average else {
                    Issue.record("\(label): no average rate")
                    continue
                }
                #expect(
                    abs(average - run.output.averageStrokeRate) <= 2,
                    "\(label): average \(average), true \(run.output.averageStrokeRate)")
                let shown = run.live.filter { $0.t < Self.duration - 5 }
                let blank = shown.filter { $0.rate == nil || $0.truth == nil }.map(\.t)
                let worst = shown.compactMap { reading in
                    reading.rate.flatMap { rate in reading.truth.map { abs(rate - $0) } }
                }.max()
                #expect(!shown.isEmpty)
                #expect(blank.isEmpty, "\(label): no rate in \(blank.count) of \(shown.count) readings, from \(blank.first ?? 0) s")
                #expect((worst ?? 0) <= 2, "\(label): live rate up to \(worst ?? 0) spm from the true rate")
            }
        }
    }

    /// Review of this fix: after a sudden slow-down (canoe 60 to 10 spm) the periods of the
    /// old pace held the live rate at 59 spm 14 s into the slow bout, and then at 22. A
    /// confirmed change of pace leaves them out: the rate blanks until the new periods
    /// count, and never shows the old pace once the cadence has followed.
    @Test(arguments: [(Sport.canoe, 60.0, 10.0), (.kayak, 120.0, 20.0)], [100.0, 50.0])
    func theLiveRateLeavesTheOldPaceBehind(paddling: (Sport, Double, Double), sampleRate: Double) {
        let (sport, fast, slow) = paddling
        var simulator = PaddleMotionSimulator(
            sport: sport, segments: [.init(duration: 30, strokeRate: fast), .init(duration: 60, strokeRate: slow)])
        simulator.harmonic = 1.0
        simulator.seed = 1
        let output = simulator.generate()
        let motion = sampleRate == 50 ? StrokeRateInvarianceTests.decimated(output.samples) : output.samples
        var detector = StrokeDetector(sport: sport, recordsCycles: true)
        var readings: [(t: Double, rate: Double?)] = []
        var next = 1.0
        for sample in motion {
            detector.ingest(sample)
            guard sample.t >= next else { continue }
            next += 1
            readings.append((sample.t, detector.snapshot.strokeRate))
        }
        // Once the slow bout has run a cadence window (13 s at 6 s cycles) and two estimates.
        let late = readings.filter { $0.t >= 47 }
        let wrong = late.filter { $0.rate.map { abs($0 - slow) > 2 } ?? false }
        #expect(wrong.isEmpty, "\(wrong.count) readings off the slow pace, first \(wrong.first.map { "\($0)" } ?? "")")
        let blank = late.filter { $0.t >= 70 && $0.rate == nil }
        #expect(blank.isEmpty, "no rate in \(blank.count) readings from 70 s")
    }

    /// The cadence follows a change of pace both ways: slow, fast, then slow again. Each
    /// bout counts within ±3 % (one cycle for the slow bouts).
    @Test(arguments: [(Sport.kayak, 22.0, 70.0), (.canoe, 11.0, 50.0)], [100.0, 50.0])
    func theCadenceFollowsAChangeOfPace(paddling: (Sport, Double, Double), sampleRate: Double) {
        let (sport, slow, fast) = paddling
        Self.expectBouts(
            sport: sport,
            segments: [
                .init(duration: 150, strokeRate: slow), .init(duration: 90, strokeRate: fast),
                .init(duration: 150, strokeRate: slow),
            ], sampleRate: sampleRate)
    }

    /// A rest keeps the cadence: the bout after it starts on the slow band. The
    /// autocorrelation starts afresh when the rest begins: as the bout before it decayed, a
    /// multiple of the cycle outlived the cycle (8 s for a kayak's 2 s cycle) and the bout
    /// after the rest started on that.
    @Test(arguments: [(Sport.kayak, 22.0), (.canoe, 11.0), (.kayak, 60.0)], [100.0, 50.0])
    func aRestKeepsTheCadence(paddling: (Sport, Double), sampleRate: Double) {
        let (sport, rate) = paddling
        Self.expectBouts(
            sport: sport,
            segments: [
                .init(duration: 150, strokeRate: rate), .init(duration: 30, strokeRate: 0),
                .init(duration: 150, strokeRate: rate),
            ], sampleRate: sampleRate)
    }

    /// Re-check of the rest rule: a gentle slow stroke after a rest stayed below the quiet
    /// threshold on the 0.3 Hz band, and the rest blocked the cadence that would move the
    /// band down: 0 of 15 canoe strokes at 100 Hz. A rest now needs the lowest band quiet
    /// too, over 8 s. The signal is barely above the noise, and the first stroke after the
    /// rest may be lost: 13–14 of 15 (#178 at dee64ab found 0–4).
    @Test(arguments: [100.0, 50.0], [UInt64(1), 2, 6])
    func aGentleSlowStrokeAfterARestCounts(sampleRate: Double, seed: UInt64) {
        var simulator = PaddleMotionSimulator(
            sport: .canoe, segments: [.init(duration: 30, strokeRate: 0), .init(duration: 90, strokeRate: 10)])
        simulator.rotationAmplitude = 0.3
        simulator.accelerationAmplitude = 0.75
        simulator.seed = seed
        let output = simulator.generate()
        let motion = sampleRate == 50 ? StrokeRateInvarianceTests.decimated(output.samples) : output.samples
        let found = StrokeAnalysis.detect(motion: motion, sport: .canoe).cycles.count
        let truth = output.cycleTimes.count
        #expect(found >= truth - 2 && found <= truth + 1, "\(found) cycles of \(truth)")
    }

    /// Re-check of reading the cadence through a rest: rocking at rest (0.11 rad/s, a 2 s
    /// period) set the cadence to 2 s before slow paddling (6 s cycles) resumed, and at
    /// 100 Hz the three strokes after the rest were all missed. A rest is now quiet on the
    /// lowest band over 8 s too, and no cadence is read during it.
    @Test(arguments: [100.0, 50.0])
    func rockingAtRestDoesNotSetTheCadence(sampleRate: Double) {
        var simulator = PaddleMotionSimulator(
            sport: .canoe,
            segments: [
                .init(duration: 60, strokeRate: 10), .init(duration: 16, strokeRate: 0),
                .init(duration: 18, strokeRate: 10),
            ])
        simulator.periodJitter = 0
        simulator.rotationAmplitude = 0.4
        simulator.accelerationAmplitude = 1.0
        let output = simulator.generate()
        let rocked = output.samples.map { sample in
            var sample = sample
            if sample.t >= 60, sample.t < 76 { sample.rotationRate.x += 0.11 * sin(2 * .pi * sample.t / 2) }
            return sample
        }
        let motion = sampleRate == 50 ? StrokeRateInvarianceTests.decimated(rocked) : rocked
        let cycles = StrokeAnalysis.detect(motion: motion, sport: .canoe).cycles
        let truth = output.cycleTimes.filter { $0 >= 76 }.count
        let found = cycles.filter { $0.t >= 76 }.count
        #expect(truth == 3)
        #expect(found == truth, "\(found) cycles after the rest, of \(truth)")
    }

    /// Re-check of the rest gate: the autocorrelation was cleared each time the lowest band
    /// went quiet, so quiet slow paddling near the threshold (0.2 rad/s, after a sensor gap)
    /// cleared it again and again: 10 and 9 of 17 strokes. It is cleared once, when the
    /// axis window goes quiet.
    @Test(arguments: [100.0, 50.0])
    func quietSlowPaddlingKeepsItsCadence(sampleRate: Double) {
        var simulator = PaddleMotionSimulator(
            sport: .canoe, segments: [.init(duration: 30, strokeRate: 45), .init(duration: 90, strokeRate: 11)])
        simulator.periodJitter = 0
        simulator.rotationAmplitude = 0.2
        simulator.accelerationAmplitude = 0.5
        let output = simulator.generate()
        let samples = output.samples.filter { $0.t < 29.2 || $0.t >= 30 }
        let motion = sampleRate == 50 ? StrokeRateInvarianceTests.decimated(samples) : samples
        let cycles = StrokeAnalysis.detect(motion: motion, sport: .canoe).cycles
        let start = output.cycleTimes.first { $0 >= 30 } ?? 30
        let truth = output.cycleTimes.filter { $0 >= start }.count
        let found = cycles.filter { $0.t >= start - 1 }.count
        // As before the gate (14 and 15 of 17); #178 at dee64ab found none.
        #expect(found >= truth - 3 && found <= truth + 1, "\(found) slow cycles of \(truth)")
    }

    /// Re-check of the rest gate: a sway during a rest (0.24 rad/s, 3 s) kept the lowest
    /// band above the threshold, so the autocorrelation was never cleared, the bout before
    /// the rest set the cadence to three of its cycles, and the sway counted two strokes.
    ///
    /// This is about the detector, so it counts the detector's own cycles. Session detail
    /// counts one fewer after the rest: the first cycle there, starting from rest, has a lobe
    /// of about 0.28 on the detector's axis against about 1.05 for the strokes before (main's
    /// detector finds the same lobe), below the swell gate's 35 % (#228), which leaves it out
    /// as documented (docs/metrics.md "Strokes"), as main does too.
    @Test(arguments: [100.0, 50.0])
    func aSwayAtRestIsNotPaddling(sampleRate: Double) {
        var simulator = PaddleMotionSimulator(
            sport: .canoe,
            segments: [
                .init(duration: 60, strokeRate: 30), .init(duration: 10, strokeRate: 0),
                .init(duration: 20, strokeRate: 30),
            ])
        simulator.periodJitter = 0
        simulator.rotationAmplitude = 0.75
        simulator.accelerationAmplitude = 1.875
        let output = simulator.generate()
        let swayed = output.samples.map { sample in
            var sample = sample
            if sample.t >= 60, sample.t < 70 { sample.rotationRate.x += 0.24 * sin(2 * .pi * (sample.t - 60) / 3) }
            return sample
        }
        let motion = sampleRate == 50 ? StrokeRateInvarianceTests.decimated(swayed) : swayed
        let cycles = StrokeRateInvarianceTests.detectorCycles(motion, sport: .canoe)
        // Two seconds into the rest to one before its end: the lobes where the bout stops
        // and starts again are not the sway's.
        let atRest = cycles.filter { $0.t > 62 && $0.t < 69 }.count
        let after = cycles.filter { $0.t >= 70 }.count
        #expect(atRest == 0, "\(atRest) strokes during the rest")
        #expect(after == output.cycleTimes.filter { $0 >= 70 }.count, "\(after) strokes after the rest")
        // Session detail: the gate leaves out that first cycle, and only it.
        let gated = StrokeAnalysis.detect(motion: motion, sport: .canoe).cycles
        #expect(gated.map(\.t) == StrokeRateInvarianceTests.gateRule(cycles).map(\.t))
        let gatedAfter = gated.filter { $0.t >= 70 }.map(\.t)
        #expect(gatedAfter.count == output.cycleTimes.filter { $0 >= 70 }.count - 1)
        #expect(gatedAfter == cycles.filter { $0.t >= 70 }.dropFirst().map(\.t))
    }

    /// Each paddling segment of `segments` counts within ±3 % of its cycles (at least one).
    static func expectBouts(
        sport: Sport, segments: [PaddleMotionSimulator.Segment], sampleRate: Double,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        var simulator = PaddleMotionSimulator(sport: sport, segments: segments)
        simulator.harmonic = 0.7
        simulator.seed = 9
        let output = simulator.generate()
        let motion = sampleRate == 50 ? StrokeRateInvarianceTests.decimated(output.samples) : output.samples
        let detection = StrokeAnalysis.detect(motion: motion, sport: sport)
        var from = 0.0
        for (index, segment) in segments.enumerated() {
            let to = index == segments.count - 1 ? Double.infinity : from + segment.duration
            defer { from = to }
            guard segment.strokeRate > 0 else { continue }
            let truth = output.cycleTimes.filter { $0 >= from && $0 < to }.count
            let found = detection.cycles.filter { $0.t >= from && $0.t < to }.count
            #expect(
                abs(found - truth) <= max(1, Int((0.03 * Double(truth)).rounded(.down))),
                "\(from)–\(to) s: \(found) cycles of \(truth)", sourceLocation: sourceLocation)
        }
    }
}
