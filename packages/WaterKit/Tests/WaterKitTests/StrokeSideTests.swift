import Foundation
import Testing

@testable import WaterKit

/// Canoe and SUP paddling sides (docs/metrics.md "Sides"). On a real kayak recording run as
/// canoe, the sides at 50 and 100 Hz agreed on only about 43 % of the strokes: side labels are
/// relative (side 0 is the side paddled first) and the side toggled at every switch, so one
/// marginal switch (a cycle 40.0° from the side's direction at 100 Hz and 39.9° at 50 Hz)
/// taken at one rate and not the other swapped every label after it. Each cycle now takes the
/// side of the nearest orientation paddled before.
@Suite struct StrokeSideTests {
    /// The device frame turned by `degrees` about an axis perpendicular to side 0's gravity, so
    /// the cycles' mean gravity turns by about that much.
    static func tilted(_ motion: [MotionSample], by degrees: Double, azimuth: Double = 0.7) -> [MotionSample] {
        guard degrees != 0 else { return motion }
        let g = PaddleMotionSimulator.apply(PaddleMotionSimulator.pose(side: 0), [0, 0, -1])
        // Two unit vectors perpendicular to gravity, and an axis between them.
        let u = normalized([0, g[2], -g[1]])
        let v = normalized([g[1] * u[2] - g[2] * u[1], g[2] * u[0] - g[0] * u[2], g[0] * u[1] - g[1] * u[0]])
        let k = (0..<3).map { u[$0] * cos(azimuth) + v[$0] * sin(azimuth) }
        let a = degrees * .pi / 180
        let c = cos(a)
        let s = sin(a)
        let t = 1 - c
        let rotation = [
            [c + k[0] * k[0] * t, k[0] * k[1] * t - k[2] * s, k[0] * k[2] * t + k[1] * s],
            [k[1] * k[0] * t + k[2] * s, c + k[1] * k[1] * t, k[1] * k[2] * t - k[0] * s],
            [k[2] * k[0] * t - k[1] * s, k[2] * k[1] * t + k[0] * s, c + k[2] * k[2] * t],
        ]
        func rotate(_ v: Vector3) -> Vector3 {
            let r = PaddleMotionSimulator.apply(rotation, [v.x, v.y, v.z])
            return Vector3(x: r[0], y: r[1], z: r[2])
        }
        return motion.map { sample in
            var sample = sample
            sample.rotationRate = rotate(sample.rotationRate)
            sample.userAcceleration = rotate(sample.userAcceleration)
            sample.gravity = rotate(sample.gravity)
            return sample
        }
    }

    static func normalized(_ v: [Double]) -> [Double] {
        let n = v.reduce(0) { $0 + $1 * $1 }.squareRoot()
        return v.map { $0 / n }
    }

    /// One paddling stretch: the side, and the extra tilt of the watch on it.
    struct Stretch {
        var duration: Double
        var side: Int
        var tilt = 0.0
    }

    /// Canoe paddling through `stretches` at 50 spm, each simulated on its own and appended so
    /// the cadence carries on (each ends on a whole cycle), with each true cycle's side.
    static func paddling(
        _ stretches: [Stretch], sport: Sport = .canoe, strokeRate: Double = 50, sampleRate: Double = 100,
        seed: UInt64
    ) -> (motion: [MotionSample], cycles: [(t: Double, side: Int)]) {
        var motion: [MotionSample] = []
        var cycles: [(t: Double, side: Int)] = []
        for (index, stretch) in stretches.enumerated() {
            var simulator = PaddleMotionSimulator(
                sport: sport, segments: [.init(duration: stretch.duration, strokeRate: strokeRate, side: stretch.side)])
            simulator.seed = seed &+ UInt64(index)
            simulator.sampleRate = sampleRate
            simulator.startTime = (motion.last?.t ?? -1 / sampleRate) + 1 / sampleRate
            let output = simulator.generate()
            motion += tilted(output.samples, by: stretch.tilt)
            cycles += output.cycleTimes.map { ($0, stretch.side) }
        }
        return (motion, cycles)
    }

    static func shifted(_ motion: [MotionSample], by shift: Double) -> [MotionSample] {
        motion.map { sample in
            var sample = sample
            sample.t += shift
            return sample
        }
    }

    /// Session detail's cycles, back on the unshifted clock.
    static func cycles(_ motion: [MotionSample], shift: Double = 0) -> [StrokeDetector.Cycle] {
        StrokeAnalysis.detect(motion: shifted(motion, by: shift), sport: .canoe).cycles.map { cycle in
            var cycle = cycle
            cycle.t -= shift
            return cycle
        }
    }

    /// A marginal stretch before more paddling, at 60 spm: 200 s on side 0, eight strokes
    /// with the watch tilted by 42–45°, then two minutes tilted 15° the same way (nearer side
    /// 0's orientation than the tilted one), and real switches to side 1 and back. Whether the
    /// tilted strokes are a switch depends on hundredths of a degree, so on the sample rate
    /// and bin phase: near 42.1° for this rule, near 44.8° for the toggling rule (whose side
    /// direction followed the first tilted strokes partway before they were 40° from it).
    /// With the toggling rule, where they were a switch, the next two minutes (27–30° from
    /// them) stayed on the other side and every later switch toggled from there: at
    /// 44.75–45° the even 50 Hz samples and several 5–30 ms shifts (at 100 and 50 Hz) agreed
    /// with 100 Hz on 201 of 507 sides. Now at least 98 % everywhere: only the tilted
    /// strokes may differ.
    @Test(arguments: [42.1, 42.15, 44.75, 44.85, 45.0])
    func aMarginalSwitchDoesNotSwapTheSidesAfterIt(degrees: Double) {
        let stretches = [
            Stretch(duration: 200, side: 0), Stretch(duration: 8, side: 0, tilt: degrees),
            Stretch(duration: 120, side: 0, tilt: 15), Stretch(duration: 60, side: 1),
            Stretch(duration: 60, side: 0), Stretch(duration: 60, side: 1),
        ]
        let motion = Self.paddling(stretches, strokeRate: 60, seed: 1).motion
        let reference = Self.cycles(motion)
        var variants: [(String, [StrokeDetector.Cycle])] = [
            ("even samples", Self.cycles(StrokeRateInvarianceTests.decimated(motion, phase: 0))),
            ("odd samples", Self.cycles(StrokeRateInvarianceTests.decimated(motion, phase: 1))),
        ]
        for shift in [0.005, 0.01, 0.02, 0.03] {
            variants.append(("shifted \(shift) s", Self.cycles(motion, shift: shift)))
            variants.append(
                (
                    "even samples shifted \(shift) s",
                    Self.cycles(StrokeRateInvarianceTests.decimated(motion, phase: 0), shift: shift)
                ))
        }
        for (name, cycles) in variants {
            let sides = StrokeRateInvarianceTests.sideAgreement(cycles, reference, after: 0, tolerance: 0.2)
            #expect(
                sides.compared >= 480 && Double(sides.agree) >= 0.98 * Double(sides.compared),
                "\(name): sides agree on \(sides.agree) of \(sides.compared)")
        }
    }

    /// The rule alone, on gravity directions: side 0's orientation, four cycles at 40.05° or at
    /// 39.95° from it (the two rates' view of one marginal stretch), then cycles 15° the same
    /// way, a switch to side 1 (110° away) and back. With the toggling rule the labels after
    /// the marginal cycles were swapped for the rest of the sequence; now only those four may
    /// differ.
    @Test func aMarginalCycleChangesOnlyItsOwnStretch() {
        let direction = Self.direction
        func sequence(marginal: Double) -> [Vector3] {
            Array(repeating: direction(0), count: 30) + Array(repeating: direction(marginal), count: 4)
                + Array(repeating: direction(15), count: 30) + Array(repeating: direction(110), count: 20)
                + Array(repeating: direction(0), count: 20) + Array(repeating: direction(110), count: 20)
        }
        let sides = { Self.sides($0).sides }
        let over = sides(sequence(marginal: 40.05))
        let under = sides(sequence(marginal: 39.95))
        // The marginal cycles are a switch on one side of the threshold only.
        #expect(over[30..<34].allSatisfy { $0 == 1 })
        #expect(under[30..<34].allSatisfy { $0 == 0 })
        // Every other cycle has the same side, and the true sides.
        let truth =
            Array(repeating: 0, count: 64) + Array(repeating: 1, count: 20) + Array(repeating: 0, count: 20)
            + Array(repeating: 1, count: 20)
        for index in over.indices where !(30..<34).contains(index) {
            #expect(over[index] == truth[index], "over: cycle \(index)")
            #expect(under[index] == truth[index], "under: cycle \(index)")
        }
        // The toggling rule it replaces: everything after the marginal cycles is swapped.
        let toggledOver = Self.toggledSides(sequence(marginal: 40.05))
        let toggledUnder = Self.toggledSides(sequence(marginal: 39.95))
        let differ = zip(toggledOver, toggledUnder).dropFirst(34).filter { $0 != $1 }.count
        #expect(differ == toggledOver.count - 34)
    }

    /// A gravity direction `degrees` from side 0's, in one plane.
    static func direction(_ degrees: Double) -> Vector3 {
        let a = degrees * .pi / 180
        return Vector3(x: sin(a), y: 0, z: -cos(a))
    }

    /// Each cycle's side as session detail records it, and the live switch count.
    static func sides(_ gravity: [Vector3?]) -> (sides: [Int], switches: Int) {
        var tracker = SideTracker(config: StrokeDetector.Config())
        var sides: [Int] = []
        for (index, g) in gravity.enumerated() {
            sides.append(tracker.side)
            for moved in tracker.add(g, tag: index) { sides[moved] = tracker.side }
        }
        return (sides, tracker.switches)
    }

    static func repeated(_ degrees: Double, _ count: Int) -> [Vector3?] {
        Array(repeating: direction(degrees), count: count)
    }

    /// Review of this change (blocking): a new orientation took the side opposite the one
    /// paddled just before it. Four marginal cycles taken as a switch put the paddler on side
    /// 1, so the real other side (110° away) became side 0, the same as the first orientation,
    /// and every later switch was lost; at 39.95° it was side 1. A new orientation now takes
    /// the side opposite the orientation paddled most. Marginal cycles on either side of the
    /// first orientation (+40° is 70° from the other side, −40° is 150° from it).
    @Test(arguments: [1.0, -1.0])
    func aMarginalSwitchDoesNotDecideTheNextNewOrientation(sign: Double) {
        func sequence(marginal: Double) -> [Vector3?] {
            Self.repeated(0, 30) + Self.repeated(sign * marginal, 4) + Self.repeated(110, 20) + Self.repeated(0, 20)
                + Self.repeated(110, 20) + Self.repeated(0, 20)
        }
        let over = Self.sides(sequence(marginal: 40.05))
        let under = Self.sides(sequence(marginal: 39.95))
        let truth =
            Array(repeating: 0, count: 34) + Array(repeating: 1, count: 20) + Array(repeating: 0, count: 20)
            + Array(repeating: 1, count: 20) + Array(repeating: 0, count: 20)
        for index in truth.indices where !(30..<34).contains(index) {
            #expect(over.sides[index] == truth[index], "over: cycle \(index)")
            #expect(under.sides[index] == truth[index], "under: cycle \(index)")
        }
        // Live counts match the recorded changes (the 110° stretch after the marginal one is
        // no switch where the marginal cycles already were).
        for run in [over, under] {
            #expect(zip(run.sides, run.sides.dropFirst()).filter { $0 != $1 }.count == run.switches)
        }
        #expect(under.switches == 4)
    }

    /// Review of this change (blocking): the marginal orientation, remembered as side 1, pulled
    /// later paddling near it to side 1. Back on side 0 for 20 cycles, the watch then sits 27°
    /// from side 0 toward the marginal cycles (13° from them): at 40.05° that whole stretch
    /// went to side 1, at 39.95° it stayed on side 0. An orientation paddled briefly is now
    /// forgotten once left.
    @Test func aForgottenMarginalOrientationDoesNotPullLaterPaddling() {
        func sequence(marginal: Double) -> [Vector3?] {
            Self.repeated(0, 30) + Self.repeated(marginal, 4) + Self.repeated(0, 20) + Self.repeated(27, 30)
        }
        let over = Self.sides(sequence(marginal: 40.05)).sides
        let under = Self.sides(sequence(marginal: 39.95)).sides
        for index in over.indices where !(30..<34).contains(index) {
            #expect(over[index] == 0, "over: cycle \(index)")
            #expect(under[index] == 0, "under: cycle \(index)")
        }
    }

    /// Review of this change: a cycle with no gravity direction kept the candidates before it,
    /// so candidates two cycles apart confirmed a switch. Live that was one switch, but the
    /// recorded sides alternated (0, 1, 0, 1, 0, 1), which session detail counts as five. A
    /// cycle without a direction now breaks the run.
    @Test func aCycleWithoutGravityBreaksACandidateRun() {
        let run = Self.sides([Self.direction(0), Self.direction(90), nil, Self.direction(90), nil, Self.direction(90)])
        #expect(run.sides == [0, 0, 0, 0, 0, 0])
        #expect(run.switches == 0)
        // Three in a row still switch, and the recorded changes match the live count.
        let row = Self.sides([Self.direction(0), nil] + Self.repeated(90, 3) + [nil] + Self.repeated(0, 3))
        #expect(row.sides == [0, 0, 1, 1, 1, 1, 0, 0, 0])
        #expect(row.switches == 2)
        #expect(zip(row.sides, row.sides.dropFirst()).filter { $0 != $1 }.count == row.switches)
    }

    /// The side rule before this change, for the comparison above: a cycle more than 40° from
    /// the current side's direction is a candidate; three in a row within 30° of their mean
    /// toggle the side, and their mean becomes the side's direction.
    static func toggledSides(_ gravity: [Vector3]) -> [Int] {
        var sides: [Int] = []
        var side = 0
        var reference: Vector3?
        var candidates: [Int] = []
        for (index, g) in gravity.enumerated() {
            sides.append(side)
            guard let current = reference else {
                reference = g
                continue
            }
            if StrokeDetector.angle(g, current) <= 40 {
                candidates.removeAll()
                reference = StrokeDetector.normalized(
                    Vector3(
                        x: current.x * 0.8 + g.x * 0.2, y: current.y * 0.8 + g.y * 0.2, z: current.z * 0.8 + g.z * 0.2))
                continue
            }
            candidates.append(index)
            guard candidates.count >= 3 else { continue }
            let sum = candidates.reduce(Vector3.zero) {
                Vector3(x: $0.x + gravity[$1].x, y: $0.y + gravity[$1].y, z: $0.z + gravity[$1].z)
            }
            guard let mean = StrokeDetector.normalized(sum),
                candidates.allSatisfy({ StrokeDetector.angle(gravity[$0], mean) <= 30 })
            else {
                candidates.removeFirst()
                continue
            }
            side = 1 - side
            reference = mean
            for candidate in candidates { sides[candidate] = side }
            candidates.removeAll()
        }
        return sides
    }

    /// Real switches are still found, and quickly: canoe and SUP switch sides every 15–40 s
    /// (no rests). A cycle's gravity is averaged from the end of the one before, so the first
    /// stroke on the new side mixes both orientations and may not count toward the switch.
    /// Live, the switch count goes up by the fourth stroke on the new side, the third after
    /// that one. After the session every stroke from the second on the new side is on it (at
    /// most one stroke per switch may differ). At 100 and 50 Hz.
    @Test(arguments: [(Sport.canoe, 100.0), (.canoe, 50), (.sup, 100), (.sup, 50)])
    func realSwitchesAreFollowedWithinAFewStrokes(sport: Sport, rate: Double) {
        let durations = [40.0, 15, 30, 20, 35, 15, 25, 40, 20]
        let stretches = durations.enumerated().map { Stretch(duration: $1, side: $0 % 2) }
        let (motion, truth) = Self.paddling(stretches, sport: sport, sampleRate: rate, seed: 5)
        var detector = StrokeDetector(sport: sport, recordsCycles: true)
        // The live switch count when each cycle ended.
        var switchesAt: [Int] = []
        for sample in motion {
            detector.ingest(sample)
            while switchesAt.count < detector.cycles.count { switchesAt.append(detector.snapshot.sideSwitches) }
        }
        detector.finish()
        while switchesAt.count < detector.cycles.count { switchesAt.append(detector.snapshot.sideSwitches) }
        let cycles = detector.cycles
        #expect(detector.snapshot.sideSwitches == durations.count - 1)
        // Each true cycle's detected match.
        func match(_ t: Double) -> Int? {
            guard let index = cycles.indices.min(by: { abs(cycles[$0].t - t) < abs(cycles[$1].t - t) }),
                abs(cycles[index].t - t) <= 0.3
            else { return nil }
            return index
        }
        var compared = 0
        var wrong: [Double] = []
        for (index, (t, side)) in truth.enumerated() {
            guard let match = match(t) else { continue }
            compared += 1
            if cycles[match].side != side {
                wrong.append(t)
                // Only the first stroke after a switch.
                #expect(index > 0 && truth[index - 1].side != side, "stroke at \(t) on the wrong side")
            }
        }
        #expect(compared >= truth.count - 5 && wrong.count <= durations.count - 1, "wrong sides at \(wrong)")
        // Live: the k-th switch is counted by the fourth stroke on the new side.
        var switchIndex = 0
        for index in truth.indices.dropFirst() where truth[index].side != truth[index - 1].side {
            switchIndex += 1
            guard let fourth = match(truth[index + 3].t) else {
                Issue.record("switch \(switchIndex): no fourth stroke")
                continue
            }
            #expect(switchesAt[fourth] >= switchIndex, "switch \(switchIndex) counted by the fourth stroke after it")
        }
    }
}
