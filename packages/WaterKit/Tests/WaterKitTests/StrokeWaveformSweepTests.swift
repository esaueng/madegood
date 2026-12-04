import Foundation
import Testing

@testable import WaterKit

/// Re-check of #178 (last round): each fix to how a lobe ends a cycle traded one waveform for
/// another, so the whole family is held here at once, at 100 and 50 Hz, with exact counts.
///
/// The rule (docs/metrics.md "Strokes", Cycle): a lobe ends a cycle once the cycle's other
/// half or the next lobe follows it; peaks closer than the minimum gap are one cycle, and so
/// is a smaller lobe inside the cycle the cadence shows now (a J-stroke's pry); where the
/// samples end, a lobe still waiting counts only as the stretch's first or where the rhythm
/// puts the next cycle.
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

    /// The re-check's J-stroke: 30 spm, pulse σ 0.12 s, a pry of 0.65 of the drive 0.52 s
    /// after it, over 8–28 s. 4a4e6dc counted the pry as a stroke: 20 of 10 at 100 Hz, 12 at
    /// 50 Hz.
    @Test(arguments: rates)
    func theRecheckJStroke(rate: Double) {
        let strokes = StrokeRateInvarianceTests.shapedStrokes(
            rate: rate, strokeRate: 30, duration: 30, sigma: 0.12, pry: (size: 0.65, delay: 0.52))
        let cycles = StrokeRateInvarianceTests.detectorCycles(strokes.motion, sport: .canoe).map(\.t)
        #expect(cycles.filter { (t: Double) -> Bool in (8.0..<28).contains(t) }.count == 10)
        Self.expectExactCycles(
            strokes.motion, sport: .canoe, truth: strokes.cycleTimes, window: 8..<28, "re-check J at \(rate) Hz")
    }

    /// J-strokes: a pry of 40–70 % of the drive, 0.3–0.6 s after it, at 20–40 spm, with drive
    /// pulses σ 0.1 and 0.12 s. Before, a pry 0.6 s after the drive counted as a stroke (48
    /// of 24 at 30 spm), and once one had counted, the short periods kept the next ones in.
    @Test(arguments: rates, [20.0, 30, 40])
    func jStrokes(rate: Double, strokeRate: Double) {
        for size in [0.4, 0.55, 0.7] {
            for delay in [0.3, 0.45, 0.6] {
                for sigma in [0.1, 0.12] {
                    let strokes = StrokeRateInvarianceTests.shapedStrokes(
                        rate: rate, strokeRate: strokeRate, duration: 60, sigma: sigma,
                        pry: (size: size, delay: delay))
                    Self.expectExactCycles(
                        strokes.motion, sport: .canoe, truth: strokes.cycleTimes, window: 10..<57,
                        "J \(strokeRate) spm, pry \(size) at \(delay) s, σ \(sigma), \(rate) Hz")
                }
            }
        }
    }

    /// A single kayak cycle between rests (`StrokeGatingTests.session`), with the recording
    /// cut every 0.1 s from the cycle's detected peak to 4 s after its reference peak:
    /// exactly one cycle at every cut. 4a4e6dc counted the other end of the cycle too where
    /// a cut fell in the filters' tail (from 2.7 s at 50 Hz: 68.449 s gave 65.238 and 67.114
    /// s), and before it a cut at the reference peak gave none.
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
            let cycles = StrokeRateInvarianceTests.detectorCycles(motion, sport: .kayak).filter { $0.t > 60 }
            let detail = StrokeAnalysis.detect(motion: motion, sport: .kayak).cycles.filter { $0.t > 60 }
            #expect(cycles.count == 1, "cut at \(end): \(cycles.map(\.t))")
            #expect(detail.count == 1, "cut at \(end): session detail \(detail.map(\.t))")
        }
    }
}
