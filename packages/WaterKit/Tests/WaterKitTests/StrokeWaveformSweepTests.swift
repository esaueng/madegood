import Foundation
import Testing

@testable import WaterKit

/// The family of stroke waveforms the re-checks of #178 used, at 100 and 50 Hz, held at once.
/// Each round's extra rule for how a lobe ends a cycle traded one waveform for another, so
/// the owner chose the merge's rule (docs/metrics.md "Strokes", Cycle: a lobe ends a cycle
/// at a swing below −0.3 × the threshold; peaks closer than the minimum gap are one cycle)
/// and documented what it gets wrong. Those cases are `withKnownIssue` here with the exact
/// cases they fail, so a change that fixes or breaks one shows; the rest must be exact.
///
/// Every case counts the detector's own cycles over a steady stretch and checks session
/// detail's (after `StrokeGate`) are the same: exactly one per true cycle, each matched
/// within a quarter period once the constant offset between the simulator's reference time
/// and the lobe's peak is taken out.
@Suite struct StrokeWaveformSweepTests {
    static let rates = [100.0, 50.0]

    static func expectExactCycles(
        _ motion: [MotionSample], sport: Sport, truth all: [Double], window: Range<Double>, _ label: String
    ) {
        let cycles = StrokeRateInvarianceTests.detectorCycles(motion, sport: sport).map(\.t)
        let detail = StrokeAnalysis.detect(motion: motion, sport: sport).cycles.map(\.t)
        let truth = all.filter { (t: Double) -> Bool in window.contains(t) }
        guard truth.count > 1, let first = truth.first, let last = truth.last else {
            Issue.record("\(label): no steady stretch")
            return
        }
        let offsets = truth.compactMap { (t: Double) -> Double? in
            cycles.min { (a: Double, b: Double) -> Bool in abs(a - t) < abs(b - t) }.map { $0 - t }
        }.sorted()
        let offset = offsets[offsets.count / 2]
        let tolerance = 0.25 * (last - first) / Double(truth.count - 1)
        let shifted = (window.lowerBound + offset)..<(window.upperBound + offset)
        let found = cycles.filter { (t: Double) -> Bool in shifted.contains(t) }
        #expect(found.count == truth.count, "\(label): \(found.count) cycles of \(truth.count)")
        let missed = truth.filter { (t: Double) -> Bool in !found.contains { abs($0 - offset - t) < tolerance } }
        #expect(missed.isEmpty, "\(label): no cycle near \(missed)")
        #expect(
            detail.filter { (t: Double) -> Bool in shifted.contains(t) } == found,
            "\(label): session detail differs")
    }

    /// The simulator's strokes, canoe and SUP, from 10 to 80 spm.
    @Test(arguments: rates, [10.0, 20, 30, 60, 80])
    func plainStrokes(rate: Double, strokeRate: Double) {
        for sport in [Sport.canoe, .sup] {
            var simulator = PaddleMotionSimulator(
                sport: sport, segments: [.init(duration: 120, strokeRate: strokeRate)])
            simulator.sampleRate = rate
            simulator.seed = 4
            let output = simulator.generate()
            Self.expectExactCycles(
                output.samples, sport: sport, truth: output.cycleTimes, window: 15..<115,
                "\(sport) \(strokeRate) spm at \(rate) Hz")
        }
    }

    /// Re-check of c8a402a: counted from the start. Canoe at 80 spm, seed 4, counted 79 of 80
    /// at 50 Hz (seeds 3 and 8 at 100 Hz): the first sign came from the filters' start-up
    /// transient and could land on the other lobe of a nearly symmetric stroke, then flipped a
    /// second later, and the peak that moved to the earlier lobe fell within the minimum gap
    /// of the last one. Every cycle from t = 0, seeds 1–8, at both rates.
    @Test(arguments: rates, [Sport.canoe, .kayak, .sup])
    func strokesCountFromTheStart(rate: Double, sport: Sport) {
        for strokeRate in sport == .canoe ? [30.0, 60, 80, 100] : [30.0, 60, 80] {
            for seed: UInt64 in 1...8 {
                var simulator = PaddleMotionSimulator(
                    sport: sport, segments: [.init(duration: 60, strokeRate: strokeRate)])
                simulator.sampleRate = rate
                simulator.seed = seed
                let output = simulator.generate()
                let label = "\(sport) \(strokeRate) spm, seed \(seed), \(rate) Hz"
                let cycles = StrokeRateInvarianceTests.detectorCycles(output.samples, sport: sport)
                #expect(
                    cycles.count == output.cycleTimes.count, "\(label): \(cycles.count) of \(output.cycleTimes.count)")
                Self.expectExactCycles(
                    output.samples, sport: sport, truth: output.cycleTimes, window: -1..<61, label)
            }
        }
    }

    /// Kayak from 60 to 120 spm (two strokes a cycle), and a change of pace up to twice as
    /// fast and back down (kayak 60, 120, 80 spm; canoe 30, 60, 40).
    @Test(arguments: rates)
    func fastKayakAndRateChanges(rate: Double) {
        for strokeRate in [60.0, 90, 120] {
            var simulator = PaddleMotionSimulator(
                sport: .kayak, segments: [.init(duration: 120, strokeRate: strokeRate)])
            simulator.sampleRate = rate
            simulator.seed = 4
            let output = simulator.generate()
            Self.expectExactCycles(
                output.samples, sport: .kayak, truth: output.cycleTimes, window: 15..<115,
                "kayak \(strokeRate) spm at \(rate) Hz")
        }
        for (sport, paces) in [(Sport.kayak, [60.0, 120, 80]), (.canoe, [30.0, 60, 40])] {
            var simulator = PaddleMotionSimulator(
                sport: sport,
                segments: paces.map { (pace: Double) -> PaddleMotionSimulator.Segment in
                    .init(duration: 60, strokeRate: pace)
                })
            simulator.sampleRate = rate
            simulator.seed = 4
            let output = simulator.generate()
            Self.expectExactCycles(
                output.samples, sport: sport, truth: output.cycleTimes, window: 15..<175,
                "\(sport) \(paces) spm at \(rate) Hz")
        }
    }

    /// A short drive with a recovery about 12.5 % of it, and the earlier J-stroke (a pry of
    /// 0.3 of the drive 0.35 s after it), at 25 spm.
    @Test(arguments: rates, [false, true])
    func asymmetricStrokes(rate: Double, jStroke: Bool) {
        let strokes = StrokeRateInvarianceTests.asymmetricStrokes(
            rate: rate, strokeRate: 25, duration: 60, jStroke: jStroke)
        Self.expectExactCycles(
            strokes.motion, sport: .canoe, truth: strokes.cycleTimes, window: 10..<57,
            "asymmetric\(jStroke ? " J" : "") at \(rate) Hz")
    }

    static let jStrokePry =
        "Known limit (docs/metrics.md, Strokes): a J-stroke's pry that swings the signal below the hysteresis level between it and the drive counts as a stroke of its own, and once one has counted, the short periods it made keep the next ones in"

    /// A J-stroke whose pry counts (`jStrokePry`): only the pry is the known issue. Every
    /// drive still counts, in the detector and in session detail; every extra cycle is a pry,
    /// within 30 ms of where it peaks (`delay` s after its drive), at most one per drive; and
    /// session detail is exactly the detector's cycles through the swell gate's rule (it keeps
    /// prys of 55 % of the drive or more, and leaves out those of 40 %).
    /// Returns how many cycles the detector found in the window.
    @discardableResult
    static func expectDrivesWithPrys(
        _ motion: [MotionSample], truth all: [Double], delay: Double, window: Range<Double>, _ label: String
    ) -> Int {
        let detected = StrokeRateInvarianceTests.detectorCycles(motion, sport: .canoe)
        let cycles = detected.map(\.t)
        let detail = StrokeAnalysis.detect(motion: motion, sport: .canoe).cycles.map(\.t)
        #expect(detail == StrokeRateInvarianceTests.gateRule(detected).map(\.t), "\(label): session detail")
        let truth = all.filter { (t: Double) -> Bool in window.contains(t) }
        let offsets = truth.compactMap { (t: Double) -> Double? in
            cycles.min { (a: Double, b: Double) -> Bool in abs(a - t) < abs(b - t) }.map { $0 - t }
        }.sorted()
        guard !offsets.isEmpty else {
            Issue.record("\(label): no cycles")
            return 0
        }
        // The drives' peaks are within 15 ms of the shape's; a pry is 0.45 s or more away.
        let offset = offsets[offsets.count / 2]
        let near = 0.05
        let shifted = (window.lowerBound + offset)..<(window.upperBound + offset)
        let found = cycles.filter { (t: Double) -> Bool in shifted.contains(t) }
        let missed = truth.filter { (t: Double) -> Bool in !found.contains { abs($0 - offset - t) < near } }
        #expect(missed.isEmpty, "\(label): no cycle at the drives \(missed)")
        let missedInDetail = truth.filter { (t: Double) -> Bool in !detail.contains { abs($0 - offset - t) < near } }
        #expect(missedInDetail.isEmpty, "\(label): session detail has no cycle at the drives \(missedInDetail)")
        let extras = found.filter { (t: Double) -> Bool in !truth.contains { abs(t - offset - $0) < near } }
        let notPrys = extras.filter { (t: Double) -> Bool in !all.contains { abs(t - offset - ($0 + delay)) < 0.03 } }
        #expect(notPrys.isEmpty, "\(label): extra cycles away from the prys \(notPrys)")
        #expect(extras.count <= truth.count, "\(label): \(extras.count) extra cycles for \(truth.count) drives")
        withKnownIssue(Comment(rawValue: jStrokePry)) {
            #expect(extras.isEmpty, "\(label): \(extras.count) prys counted")
        }
        return found.count
    }

    /// The re-check's J-stroke: 30 spm, pulse σ 0.12 s, a pry of 0.65 of the drive 0.52 s
    /// after it, over 8–28 s. Known limit: the pry counts, 20 of 10 at 100 Hz and 12 at 50 Hz.
    @Test(arguments: rates)
    func theRecheckJStroke(rate: Double) {
        let strokes = StrokeRateInvarianceTests.shapedStrokes(
            rate: rate, strokeRate: 30, duration: 30, sigma: 0.12, pry: (size: 0.65, delay: 0.52))
        let cycles = StrokeRateInvarianceTests.detectorCycles(strokes.motion, sport: .canoe)
        let counted = cycles.filter { (cycle: StrokeDetector.Cycle) -> Bool in (7.9..<27.9).contains(cycle.t) }
        #expect(counted.count == (rate == 100 ? 20 : 12))
        Self.expectDrivesWithPrys(
            strokes.motion, truth: strokes.cycleTimes, delay: 0.52, window: 8..<28, "re-check J at \(rate) Hz")
    }

    /// The J-strokes the pry splits (`jStrokePry`), as "spm size delay σ rate": at 30 and
    /// 40 spm with the pry 0.45 or 0.6 s after the drive. At 20 spm, or 0.3 s after the drive
    /// (where it merges into the drive's lobe), every stroke counts once. "40 0.7 0.45 0.1"
    /// joined with the start-up fix (no sign flip until the moments cover 6 s, owner
    /// decision on #178): its first cycles keep the sign that counts the pry (62 for 31).
    static let splitJStrokes: Set<String> = [
        "30 0.4 0.45 0.1 100", "30 0.4 0.45 0.1 50", "30 0.4 0.6 0.1 100", "30 0.4 0.6 0.1 50",
        "30 0.4 0.6 0.12 50", "30 0.55 0.45 0.1 100", "30 0.55 0.45 0.1 50", "30 0.55 0.6 0.1 100",
        "30 0.55 0.6 0.1 50", "30 0.55 0.6 0.12 100", "30 0.55 0.6 0.12 50", "30 0.7 0.45 0.1 100",
        "30 0.7 0.45 0.1 50", "30 0.7 0.6 0.1 100", "30 0.7 0.6 0.1 50", "30 0.7 0.6 0.12 100",
        "30 0.7 0.6 0.12 50", "40 0.55 0.45 0.12 100", "40 0.55 0.45 0.12 50", "40 0.55 0.6 0.1 100",
        "40 0.55 0.6 0.1 50", "40 0.55 0.6 0.12 100", "40 0.55 0.6 0.12 50", "40 0.7 0.45 0.1 100",
        "40 0.7 0.45 0.1 50", "40 0.7 0.45 0.12 50",
        "40 0.7 0.6 0.1 100", "40 0.7 0.6 0.1 50", "40 0.7 0.6 0.12 100", "40 0.7 0.6 0.12 50",
    ]

    /// J-strokes: a pry of 40–70 % of the drive, 0.3–0.6 s after it, at 20–40 spm, with drive
    /// pulses σ 0.1 and 0.12 s. Exact, except the cases in `splitJStrokes`, where only the
    /// counted prys are the known limit (`expectDrivesWithPrys`).
    @Test(arguments: rates, [20.0, 30, 40])
    func jStrokes(rate: Double, strokeRate: Double) {
        for size in [0.4, 0.55, 0.7] {
            for delay in [0.3, 0.45, 0.6] {
                for sigma in [0.1, 0.12] {
                    let strokes = StrokeRateInvarianceTests.shapedStrokes(
                        rate: rate, strokeRate: strokeRate, duration: 60, sigma: sigma,
                        pry: (size: size, delay: delay))
                    let label = "J \(strokeRate) spm, pry \(size) at \(delay) s, σ \(sigma), \(rate) Hz"
                    let key = [strokeRate, size, delay, sigma, rate].map { (value: Double) -> String in
                        value == value.rounded() ? String(Int(value)) : String(value)
                    }.joined(separator: " ")
                    if Self.splitJStrokes.contains(key) {
                        let found = Self.expectDrivesWithPrys(
                            strokes.motion, truth: strokes.cycleTimes, delay: delay, window: 10..<57, label)
                        if key.hasPrefix("40 0.7 0.45 0.1 ") {
                            #expect(found == 62, "\(label): \(found) cycles")
                        }
                    } else {
                        Self.expectExactCycles(
                            strokes.motion, sport: .canoe, truth: strokes.cycleTimes, window: 10..<57, label)
                    }
                }
            }
        }
    }

    static let singleCycleCut =
        "Known limit (docs/metrics.md, Strokes): a single cycle between rests that starts and ends in the phase of its larger lobe is cut in two, and the last part counts too once the recording runs 2.7 s past the cycle's reference peak; cut at or before that peak, the lobe has not ended and none counts"

    /// Where a single cycle between rests counts its second, cut-off part
    /// (`singleCycleCut`): this long after the cycle's own peak, s. On the simulated stop
    /// (`StrokeGatingTests.session`) it is 1.76–1.89 s at 100 and 50 Hz.
    static let singleCycleEcho = 1.7...1.95

    /// The single cycles between rests that count twice (`singleCycleCut`), exactly as
    /// documented: each `truth` cycle has its peak 0.2–0.35 s before it and the echo
    /// `singleCycleEcho` after that peak, and nothing else counts. Only the count of two
    /// where one is expected is the known issue.
    static func expectSingleCyclesWithEchoes(_ found: [Double], truth: [Double], _ label: String) {
        var matched = 0
        for t in truth {
            let near = found.filter { (cycle: Double) -> Bool in cycle > t - 1 && cycle < t + 3 }
            #expect(near.count == 2, "\(label): \(near) for the cycle at \(t)")
            guard near.count == 2 else { continue }
            matched += 2
            #expect((t - 0.35...t - 0.2).contains(near[0]), "\(label): peak \(near[0]) for the cycle at \(t)")
            #expect(
                singleCycleEcho.contains(near[1] - near[0]), "\(label): echo \(near[1] - near[0]) s after \(near[0])")
        }
        #expect(found.count == matched, "\(label): \(found) for \(truth)")
        withKnownIssue(Comment(rawValue: singleCycleCut)) {
            #expect(found.count == truth.count, "\(label): \(found.count) cycles for \(truth.count)")
        }
    }

    /// A single kayak cycle between rests (`StrokeGatingTests.session`), with the recording
    /// cut every 0.1 s from the cycle's detected peak to 4 s after its reference peak. One
    /// cycle from 0.1 to 2.6 s after the reference peak; outside that, exactly the known limit
    /// `singleCycleCut`: none up to the reference peak, and from 2.7 s on the cycle and its
    /// echo (68.449 s at 50 Hz gives 65.238 and 67.114 s). Only a count other than one there
    /// is the known issue; session detail is the detector's cycles through the swell gate.
    @Test(arguments: rates)
    func aSingleCycleCountsOnceWhereverTheRecordingStops(rate: Double) throws {
        let (session, output) = StrokeGatingTests.session(sampleRate: rate)
        let reference = try #require(output.cycleTimes.first { $0 > 60 })
        let whole = StrokeRateInvarianceTests.detectorCycles(session.motion, sport: .kayak)
        let peak = try #require(whole.first { $0.t > 60 }?.t)
        #expect(peak < reference)
        let cuts =
            stride(from: peak, to: reference, by: 0.1).map { $0 }
            + (0...40).map { (step: Int) -> Double in reference + Double(step) / 10 }
        for end in cuts {
            let motion = session.motion.filter { (sample: MotionSample) -> Bool in sample.t <= end }
            let detected = StrokeRateInvarianceTests.detectorCycles(motion, sport: .kayak)
            let detail = StrokeAnalysis.detect(motion: motion, sport: .kayak).cycles.map(\.t)
            #expect(detail == StrokeRateInvarianceTests.gateRule(detected).map(\.t), "cut at \(end): session detail")
            let cycles = detected.map(\.t).filter { (t: Double) -> Bool in t > 60 }
            let after = end - reference
            // The documented count: none up to the reference peak, the cycle and its echo from
            // 2.7 s after it, one in between.
            let documented = after < 0.05 ? 0 : after > 2.65 ? 2 : 1
            #expect(cycles.count == documented, "cut at \(end): \(cycles)")
            if let first = cycles.first {
                #expect((reference - 0.35...reference - 0.2).contains(first), "cut at \(end): peak \(first)")
            }
            if cycles.count == 2 {
                #expect(Self.singleCycleEcho.contains(cycles[1] - cycles[0]), "cut at \(end): echo \(cycles)")
            }
            if documented != 1 {
                withKnownIssue(Comment(rawValue: Self.singleCycleCut)) {
                    #expect(cycles.count == 1, "cut at \(end): \(cycles)")
                }
            }
        }
    }

    /// Re-check of 00c9103: the rule for where the samples end dropped completed strokes. The
    /// 25 spm asymmetric canoe stroke (drive peaks at 0.3 and 2.7 s) cut at 3.4 s, or with
    /// the samples from 3.4 to 3.75 s missing: both strokes count.
    @Test(arguments: rates)
    func completedStrokesCountWhereTheSamplesStop(rate: Double) {
        let strokes = StrokeRateInvarianceTests.asymmetricStrokes(
            rate: rate, strokeRate: 25, duration: 10, jStroke: false)
        let cut = strokes.motion.filter { (sample: MotionSample) -> Bool in sample.t <= 3.4 }
        let gap = strokes.motion.filter { (sample: MotionSample) -> Bool in sample.t < 3.4 || sample.t >= 3.75 }
        for (name, motion) in [("cut", cut), ("gap", gap)] {
            let cycles = StrokeRateInvarianceTests.detectorCycles(motion, sport: .canoe).map(\.t)
                .filter { (t: Double) -> Bool in t < 3.4 }
            #expect(cycles.count == 2, "\(name): \(cycles)")
            #expect(zip(cycles, [0.3, 2.7]).allSatisfy { abs($0 - $1) < 0.1 }, "\(name): \(cycles)")
            let detail = StrokeAnalysis.detect(motion: motion, sport: .canoe).cycles.map(\.t)
                .filter { (t: Double) -> Bool in t < 3.4 }
            #expect(detail == cycles, "\(name): session detail \(detail)")
        }
    }

    /// Re-check of 00c9103: the rule keeping a smaller lobe inside the cadence's cycle halved
    /// alternating strong and weak strokes. 20 canoe pairs, 2.5 s a pair: drives of 2.5 and
    /// 2.0 rad/s 1.0 s apart (σ 0.14 s), each with its own recovery 0.45 s later (σ 0.25 s,
    /// the opposite area). All 40 count.
    @Test(arguments: rates)
    func alternatingStrongAndWeakStrokesAllCount(rate: Double) {
        typealias Pulse = StrokeRateInvarianceTests.Pulse
        let motion = StrokeRateInvarianceTests.periodicShape(
            rate: rate, period: 2.5, duration: 50,
            pulses: [
                Pulse(offset: 0, height: 2.5, sigma: 0.14),
                Pulse(offset: 0.45, height: -2.5 * 0.14 / 0.25, sigma: 0.25),
                Pulse(offset: 1.0, height: 2.0, sigma: 0.14),
                Pulse(offset: 1.45, height: -2.0 * 0.14 / 0.25, sigma: 0.25),
            ], harmonics: 15)
        let drives = stride(from: 0.3, to: 50, by: 2.5).flatMap { (t: Double) -> [Double] in [t, t + 1] }
        #expect(drives.count == 40)
        #expect(StrokeRateInvarianceTests.detectorCycles(motion, sport: .canoe).count == 40)
        #expect(StrokeAnalysis.detect(motion: motion, sport: .canoe).cycles.count == 40)
        Self.expectExactCycles(motion, sport: .canoe, truth: drives, window: 0..<50, "strong and weak at \(rate) Hz")
    }
}
