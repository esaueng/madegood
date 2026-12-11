import Foundation

/// A true-wind direction estimated from the boat's own track (docs/PLAN.md §5, "Wind
/// direction"; docs/metrics.md, "Sailing wind and VMG").
public struct WindEstimate: Sendable, Hashable {
    /// Which of the two opposite directions the legs allow is the wind's.
    public enum Side: Sendable, Hashable {
        /// No prior: the legs are assumed to be upwind, so `fromDegrees` can be 180° off
        /// (on a session spent gybing downwind). Only the axis is known.
        case unresolved
        /// A prior within `WindEstimate.priorAgreement` of one direction chose it.
        case resolvedByPrior
        /// A prior was given but lay too far from both directions to choose (the
        /// forecast's direction, degrees true). Treated like `unresolved`.
        case priorInconclusive(Double)
    }

    /// A prior chooses a direction only when it is within this many degrees of it, so
    /// it is at least 120° from the other one.
    public static let priorAgreement = 60.0

    /// Direction the wind blows from, degrees true in [0, 360). Only its axis is known
    /// unless `side` is `.resolvedByPrior`.
    public var fromDegrees: Double
    /// 0...1: how much of the sailing time sits on the legs the axis explains, scaled
    /// down while either of the two legs is still short and when another axis fits the
    /// courses about as well. It rates the axis, not which side the wind is on. A
    /// heuristic for "show it or not", not a probability.
    public var axisConfidence: Double
    /// Mean circular standard deviation of the courses on the two legs, degrees (at least
    /// half a bin): how widely the legs, and so the axis, scatter.
    public var axisUncertainty: Double
    /// The courses of the two legs either side of the wind, degrees true.
    public var legCourses: [Double]
    /// The angle between the two legs, degrees (the tacking or gybing angle).
    public var legAngle: Double
    public var side: Side
    /// Further legs the axis also explains, on its other end (a run's legs when the two
    /// legs are a beat's, or the reverse), degrees true. They count toward the
    /// confidence, not the direction.
    public var supportingLegCourses: [Double]
    /// True when the courses at 1.0 m/s or faster gave no estimate and slower ones (down
    /// to `CourseHistogram.minimumLightAirSpeed`) were used. The confidence is then at
    /// most `lightAirConfidenceCap`.
    public var lightAir: Bool

    /// Every candidate axis the courses offered (pairs of legs 70–110° apart), degrees:
    /// a lone turn across one of them is a tack or gybe between sustained legs.
    var candidateAxes: [Double] = []

    /// Light-air courses are noisier, and no light-air recording has checked them yet.
    public static let lightAirConfidenceCap = 0.5

    /// True when a prior chose the side; otherwise only the axis is known, and tacks,
    /// gybes, upwind and downwind must not be told apart.
    public var resolvedByPrior: Bool { side == .resolvedByPrior }

    public init(
        fromDegrees: Double, axisConfidence: Double, axisUncertainty: Double, legCourses: [Double],
        legAngle: Double, side: Side, supportingLegCourses: [Double] = [], lightAir: Bool = false
    ) {
        self.fromDegrees = fromDegrees
        self.axisConfidence = axisConfidence
        self.axisUncertainty = axisUncertainty
        self.legCourses = legCourses
        self.legAngle = legAngle
        self.side = side
        self.supportingLegCourses = supportingLegCourses
        self.lightAir = lightAir
    }
}

/// A time-weighted histogram of course over ground while sailing, the input to the wind
/// estimate. It is small and fixed in size, so the watch can keep one for a whole session.
public struct CourseHistogram: Sendable, Hashable {
    /// Bin width, degrees.
    public static let binWidth = 5.0
    static let binCount = 72
    /// Course is only sailing evidence at or above this Doppler speed, m/s (about 1.9 kn).
    public static let minimumSailingSpeed = 1.0
    /// Light air: when courses at `minimumSailingSpeed` or faster give no estimate,
    /// courses down to this speed are used, m/s (about 1.2 kn). Not yet checked against
    /// light-air recordings.
    public static let minimumLightAirSpeed = 0.6
    /// The time one fix stands for is capped, so a gap cannot weight a single course, s.
    public static let maximumFixWeight = 5.0
    /// Legs are 70–110° apart (PLAN §5), measured between the legs' mean courses with a
    /// bin's width either way for noise.
    public static let legAngleRange = 70.0...110.0
    /// A leg's mass is the time within ±12.5° of its bin (five bins).
    static let legHalfWidth = 2
    /// The axis uncertainty is the spread of courses within ±17.5° of a leg's bin.
    static let refineHalfWidth = 3
    /// A leg's direction is the circular mean of courses within ±12.5° of its bin, so a
    /// reach 15° away does not pull it.
    static let legRefineHalfWidth = 2
    /// Each leg needs this much time, and the two together `minimumPairTime`, s.
    public static let minimumLegTime = 20.0
    public static let minimumPairTime = 60.0
    /// Below this much time on the shorter leg the confidence is scaled down, s.
    static let fullConfidenceLegTime = 120.0
    /// A leg on the axis's other end supports it when its course is this far from that
    /// end, degrees: gybing between 120° and 165° true wind angle when the two legs are
    /// a beat, or beating when they are a run.
    static let supportingLegOffsets = 15.0...62.5
    /// Another axis whose legs explain at least this share of the chosen axis's time
    /// fits the courses about as well, which lowers the confidence.
    static let rivalShare = 0.85
    /// Axes explaining at least this share of the leader's time can win on turn votes.
    static let votingShare = 0.5
    /// The weight of an axis at `WindEstimate.priorAgreement` from a prior; it falls
    /// linearly from 1 at the prior.
    static let minimumPriorWeight = 0.01

    /// How an axis competes: explained time × (votes + 1).
    static func score(_ time: Double, votes: Int) -> Double { time * Double(votes + 1) }

    /// Turns (directions, `SailingTurn.through`) within `turnAgreement` of an axis.
    static func votes(for axis: Double, turns: [Double]) -> Int {
        turns.count { axisDifference($0, axis) <= turnAgreement }
    }
    /// Axes closer than this are the same axis, degrees.
    static let sameAxis = 10.0
    /// A turn (`SailingTurn`) votes for an axis within this many degrees of its
    /// direction, either end.
    static let turnAgreement = 15.0

    private var weights = [Double](repeating: 0, count: binCount)
    private var sines = [Double](repeating: 0, count: binCount)
    private var cosines = [Double](repeating: 0, count: binCount)
    /// Total time added, s.
    public private(set) var totalTime = 0.0

    public init() {}

    /// Adds `seconds` of sailing on `course` (degrees true). Non-finite or non-positive
    /// weights are ignored.
    public mutating func add(course: Double, seconds: Double) {
        guard course.isFinite, seconds.isFinite, seconds > 0 else { return }
        let normalized = GPSFilter.normalize(course)
        let bin = Self.bin(of: normalized)
        let radians = normalized * .pi / 180
        weights[bin] += seconds
        sines[bin] += seconds * sin(radians)
        cosines[bin] += seconds * cos(radians)
        totalTime += seconds
    }

    /// The wind estimate (docs/metrics.md, "Sailing wind and VMG"): the legs are the
    /// modes of the course distribution, measured as circular means. Every pair of legs
    /// 70–110° apart is a candidate axis, and legs on its other end that fit a beat or
    /// a run support it. Tacks and gybes vote for the axis they turned across, and the
    /// axis with the most explained time × (votes + 1) wins, at a lower confidence when
    /// the courses fit another axis about as well. A prior (degrees true: a forecast, or
    /// the user's direction) within `WindEstimate.priorAgreement` of one end of an axis
    /// keeps only such axes, weighs their time by how close they are, and picks that end;
    /// otherwise the two legs are assumed upwind and the side is left unresolved. Nil
    /// until two legs have enough time.
    public func windEstimate(prior: Double? = nil) -> WindEstimate? {
        windEstimate(prior: prior, legAngles: Self.legAngleRange)
    }

    /// `turns` are the directions of turns found without a wind (`SailingTurn.through`).
    /// Without `supportingLegs` only the two legs count (windsurfing, whose leg angles
    /// differ from a beat's).
    func windEstimate(
        prior: Double? = nil, legAngles: ClosedRange<Double>, turns: [Double] = [], supportingLegs: Bool = true
    ) -> WindEstimate? {
        struct Candidate {
            var first: Double
            var second: Double
            var separation: Double
            var bisector: Double
            var shorterLeg: Double
            var pairTime: Double
            var explained: Double
            var supporting: [Double]
            var votes: Int
            var order: Int
        }
        let legs = self.legs()
        let pairAngles = (legAngles.lowerBound - Self.binWidth)...(legAngles.upperBound + Self.binWidth)
        var candidates: [Candidate] = []
        for i in legs.indices {
            for j in legs.indices where j > i {
                let (a, b) = (legs[i], legs[j])
                let separation = GPSFilter.signedDifference(from: a.course, to: b.course)
                guard pairAngles.contains(abs(separation)), min(a.time, b.time) >= Self.minimumLegTime,
                    a.time + b.time >= Self.minimumPairTime
                else { continue }
                let bisector = GPSFilter.normalize(a.course + separation / 2)
                var explained = a.time + b.time
                var supporting: [Double] = []
                if supportingLegs {
                    // Heaviest first; a course's time counts once where leg windows overlap.
                    for leg in legs.indices where leg != i && leg != j {
                        let course = legs[leg].course
                        let offset = abs(GPSFilter.signedDifference(from: bisector + 180, to: course))
                        guard Self.supportingLegOffsets.contains(offset),
                            supporting.allSatisfy({
                                abs(GPSFilter.signedDifference(from: $0, to: course))
                                    >= Self.binWidth * Double(2 * Self.legHalfWidth + 1)
                            })
                        else { continue }
                        supporting.append(course)
                        explained += legs[leg].time
                    }
                }
                let votes = Self.votes(for: bisector, turns: turns)
                candidates.append(
                    Candidate(
                        first: a.course, second: b.course, separation: abs(separation), bisector: bisector,
                        shorterLeg: min(a.time, b.time), pairTime: a.time + b.time, explained: explained,
                        supporting: supporting, votes: votes, order: candidates.count))
            }
        }
        guard !candidates.isEmpty else { return nil }

        var pool = candidates
        var side = WindEstimate.Side.unresolved
        // Without a prior every axis weighs the same; with one, an axis's time is
        // weighed by how well it matches: 1 at the prior, falling linearly to
        // `minimumPriorWeight` at `priorAgreement`.
        var priorWeight: (Candidate) -> Double = { _ in 1 }
        if let prior, prior.isFinite {
            let agreeing = candidates.filter {
                Self.axisDifference(prior, $0.bisector) <= WindEstimate.priorAgreement
            }
            if agreeing.isEmpty {
                side = .priorInconclusive(GPSFilter.normalize(prior))
            } else {
                pool = agreeing
                side = .resolvedByPrior
                priorWeight = {
                    1 - (1 - Self.minimumPriorWeight)
                        * min(1, Self.axisDifference(prior, $0.bisector) / WindEstimate.priorAgreement)
                }
            }
        }
        func weighted(_ candidate: Candidate) -> Double { candidate.explained * priorWeight(candidate) }
        pool.sort { (weighted($0), $0.pairTime, -$0.order) > (weighted($1), $1.pairTime, -$1.order) }
        let leader = pool[0]
        // The courses can fit more than one axis (a beat and a run 90° apart do). Tacks
        // and gybes turn across the wind's axis, with a speed dip; bear-aways and
        // round-ups at marks rarely dip, so they rarely vote. An axis's score is its
        // explained time × (votes + 1), among axes explaining at least `votingShare`
        // of the leader's time.
        let contenders = pool.filter { weighted($0) >= Self.votingShare * weighted(leader) }
        var chosen = leader
        for contender in contenders
        where Self.score(weighted(contender), votes: contender.votes)
            > Self.score(weighted(chosen), votes: chosen.votes)
        {
            chosen = contender
        }
        let others = contenders.filter { Self.axisDifference($0.bisector, chosen.bisector) > Self.sameAxis }
        var ambiguity = 1.0
        if weighted(chosen) < weighted(leader)
            || others.contains(where: { weighted($0) >= Self.rivalShare * weighted(chosen) })
        {
            // The turns, not the courses, chose: say so in the confidence.
            let otherVotes = others.map(\.votes).max() ?? 0
            ambiguity = Double(chosen.votes + 1) / Double(chosen.votes + otherVotes + 2)
        }

        let opposite = GPSFilter.normalize(chosen.bisector + 180)
        var direction = chosen.bisector
        if case .resolvedByPrior = side, let prior,
            abs(GPSFilter.signedDifference(from: prior, to: opposite)) <= WindEstimate.priorAgreement
        {
            direction = opposite
        }
        let share = totalTime > 0 ? min(1, chosen.explained / totalTime) : 0
        let confidence = share * min(1, chosen.shorterLeg / Self.fullConfidenceLegTime) * ambiguity
        let spread = (spread(Self.bin(of: chosen.first)) + spread(Self.bin(of: chosen.second))) / 2
        var estimate = WindEstimate(
            fromDegrees: direction, axisConfidence: confidence, axisUncertainty: max(Self.binWidth / 2, spread),
            legCourses: [chosen.first, chosen.second].sorted(), legAngle: chosen.separation, side: side,
            supportingLegCourses: chosen.supporting.sorted())
        estimate.candidateAxes = candidates.map(\.bisector)
        return estimate
    }

    /// The sailing estimate: from courses at `minimumSailingSpeed` or faster, or else
    /// from the light-air histogram (courses at `minimumLightAirSpeed` or faster), with
    /// its confidence capped.
    static func sailingEstimate(
        main: CourseHistogram, lightAir: CourseHistogram, prior: Double?, turns: [Double]
    ) -> WindEstimate? {
        if let estimate = main.windEstimate(prior: prior, legAngles: legAngleRange, turns: turns) { return estimate }
        guard var estimate = lightAir.windEstimate(prior: prior, legAngles: legAngleRange, turns: turns) else {
            return nil
        }
        estimate.lightAir = true
        estimate.axisConfidence = min(estimate.axisConfidence, WindEstimate.lightAirConfidenceCap)
        return estimate
    }

    /// Angle between two axes (lines), 0–90°.
    static func axisDifference(_ a: Double, _ b: Double) -> Double {
        let d = abs(GPSFilter.signedDifference(from: a, to: b))
        return min(d, 180 - d)
    }

    private static func bin(of course: Double) -> Int {
        Int(GPSFilter.normalize(course) / binWidth) % binCount
    }

    private func mass(around bin: Int) -> Double {
        let n = Self.binCount
        return (-Self.legHalfWidth...Self.legHalfWidth).reduce(0) { $0 + weights[((bin + $1) % n + n) % n] }
    }

    /// The legs: local maxima of the time within ±7.5° of a bin, each moved to the
    /// circular mean of the courses within ±12.5° (twice, so a plateau or a noisy leg
    /// settles on its mode), merged within a bin. A leg's time is its mass.
    private func legs() -> [(course: Double, time: Double)] {
        let n = Self.binCount
        let peaks = (0..<n).map { bin in (-1...1).reduce(0) { $0 + weights[((bin + $1) % n + n) % n] } }
        var legs: [(course: Double, time: Double)] = []
        for bin in 0..<n
        where peaks[bin] > 0 && peaks[bin] >= peaks[(bin + n - 1) % n] && peaks[bin] >= peaks[(bin + 1) % n] {
            guard var course = refined(bin, halfWidth: Self.legRefineHalfWidth) else { continue }
            for _ in 0..<2 {
                guard let next = refined(Self.bin(of: course), halfWidth: Self.legRefineHalfWidth) else { break }
                course = next
            }
            guard
                !legs.contains(where: { abs(GPSFilter.signedDifference(from: $0.course, to: course)) < Self.binWidth })
            else { continue }
            legs.append((course, mass(around: Self.bin(of: course))))
        }
        // Only legs with enough time pair or support; heaviest first.
        return legs.filter { $0.time >= Self.minimumLegTime }.sorted { $0.time > $1.time }
    }

    /// Time-weighted circular standard deviation of courses around a bin, degrees.
    private func spread(_ bin: Int) -> Double {
        let n = Self.binCount
        var (s, c, w) = (0.0, 0.0, 0.0)
        for offset in -Self.refineHalfWidth...Self.refineHalfWidth {
            let index = ((bin + offset) % n + n) % n
            s += sines[index]
            c += cosines[index]
            w += weights[index]
        }
        guard w > 0 else { return 0 }
        let resultant = min(1, (s * s + c * c).squareRoot() / w)
        return (-2 * log(max(resultant, 1e-12))).squareRoot() * 180 / .pi
    }

    /// Sailing time within ±12.5° of each of an estimate's legs, supporting legs
    /// included, s: how strongly the track supports that axis.
    func legTime(_ estimate: WindEstimate) -> Double {
        (estimate.legCourses + estimate.supportingLegCourses).reduce(0) { $0 + mass(around: Self.bin(of: $1)) }
    }

    /// Time-weighted circular mean course around a bin, degrees true.
    private func refined(_ bin: Int, halfWidth: Int = refineHalfWidth) -> Double? {
        let n = Self.binCount
        var (s, c) = (0.0, 0.0)
        for offset in -halfWidth...halfWidth {
            let index = ((bin + offset) % n + n) % n
            s += sines[index]
            c += cosines[index]
        }
        guard s != 0 || c != 0 else { return nil }
        return GPSFilter.normalize(atan2(s, c) * 180 / .pi)
    }
}

/// Velocity made good against the wind.
public enum SailingVMG {
    /// True wind angle: the wind's direction relative to the bow, degrees in (-180, 180].
    /// Positive when the wind comes over the starboard side (starboard tack).
    public static func trueWindAngle(course: Double, windFrom: Double) -> Double {
        GPSFilter.signedDifference(from: course, to: windFrom)
    }

    /// Speed toward the wind, m/s: `speed × cos(true wind angle)`. Negative downwind.
    public static func vmg(speed: Double, course: Double, windFrom: Double) -> Double {
        speed * cos(trueWindAngle(course: course, windFrom: windFrom) * .pi / 180)
    }

    /// Upwind is a true wind angle below this, degrees; downwind is above 180 minus it.
    /// Reaching in between counts toward neither VMG.
    public static let upwindLimit = 80.0
}

/// Time and Doppler distance on one tack.
public struct SailingTackTotals: Sendable, Hashable {
    public var time = 0.0
    public var distance = 0.0

    public init(time: Double = 0, distance: Double = 0) {
        self.time = time
        self.distance = distance
    }
}

/// The wind over a session (docs/metrics.md, "Sailing wind and VMG"): a starting
/// direction, the user's or the estimate's, moved by persistent shifts that consecutive
/// tacks and gybes show. Each turn's direction (`SailingTurn.through`) is a local sample
/// of the wind's axis. A sample further than `maximumTurnOffset` from the starting axis
/// (most likely a mark rounding) is ignored, and so is one beyond `deadband` without a
/// neighboring sample within `agreement` or a course-histogram axis (a pair of
/// sustained legs) within `agreement`. Consecutive samples within `agreement` form a
/// regime; each turn's offset is the median of its own and up to `neighbours` samples
/// either side in its regime, and offsets within `deadband` are taken as no shift. Between turns the offset is interpolated; before the first and after the last
/// it is held. With no shift the trace is the starting direction throughout.
public struct SailingWindTrace: Sendable, Hashable {
    public struct Point: Sendable, Hashable {
        /// Session time of the turn, s.
        public let t: Double
        /// The local wind there, degrees true.
        public let fromDegrees: Double
    }

    static let maximumTurnOffset = 70.0
    static let agreement = 15.0
    static let neighbours = 2
    /// Within ±10° (PLAN §5's wind tolerance) the starting direction stands.
    static let deadband = 10.0

    /// The starting direction, degrees true.
    public let anchor: Double
    /// The local wind at each turn that sampled it, in time order. Empty without a
    /// persistent shift.
    public let points: [Point]
    private let offsets: [Double]

    /// `supportedAxes` are the course histogram's candidate axes (`WindEstimate`), for
    /// an estimated start only: a dipping mark rounding between two sustained legs looks
    /// like a lone tack in another wind, and a direction the user entered overrules it.
    init(anchor: Double, turns: [SailingTurn] = [], supportedAxes: [Double] = []) {
        self.anchor = anchor
        var samples: [(t: Double, offset: Double)] = []
        for turn in turns.sorted(by: { $0.t < $1.t }) {
            // Either end of the axis: a gybe's direction is downwind.
            var offset = GPSFilter.signedDifference(from: anchor, to: turn.through)
            if offset > 90 { offset -= 180 } else if offset <= -90 { offset += 180 }
            if abs(offset) <= Self.maximumTurnOffset { samples.append((turn.t, offset)) }
        }
        // Every sample within the deadband: so is every median below, so there is no
        // shift. The common case, and the live tracker rebuilds the trace every refresh.
        guard samples.contains(where: { abs($0.offset) > Self.deadband }) else {
            points = []
            offsets = []
            return
        }
        // A sample counts when its neighbor agrees, when it agrees with the start, or
        // when two sustained legs either side of the same axis back it.
        let confirmed = samples.indices.filter { i in
            abs(samples[i].offset) <= Self.deadband
                || supportedAxes.contains {
                    CourseHistogram.axisDifference(anchor + samples[i].offset, $0) <= Self.agreement
                }
                || [i - 1, i + 1].contains {
                    samples.indices.contains($0) && abs(samples[$0].offset - samples[i].offset) <= Self.agreement
                }
        }.map { samples[$0] }
        // Regimes: consecutive confirmed samples within `agreement` of each other. The
        // median never reaches across a shift into the next regime.
        var regime = [Int](repeating: 0, count: confirmed.count)
        for i in confirmed.indices.dropFirst() {
            let joined = abs(confirmed[i].offset - confirmed[i - 1].offset) <= Self.agreement
            regime[i] = regime[i - 1] + (joined ? 0 : 1)
        }
        // One buffer for every window: the live tracker rebuilds the trace every refresh.
        var sorted: [Double] = []
        sorted.reserveCapacity(2 * Self.neighbours + 1)
        let local: [(t: Double, offset: Double)] = confirmed.indices.map { i in
            sorted.removeAll(keepingCapacity: true)
            for j in max(0, i - Self.neighbours)...min(confirmed.count - 1, i + Self.neighbours)
            where regime[j] == regime[i] {
                sorted.append(confirmed[j].offset)
            }
            sorted.sort()
            let median =
                sorted.count % 2 == 1
                ? sorted[sorted.count / 2] : (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2
            return (confirmed[i].t, abs(median) <= Self.deadband ? 0 : median)
        }
        guard local.contains(where: { $0.offset != 0 }) else {
            points = []
            offsets = []
            return
        }
        points = local.map { Point(t: $0.t, fromDegrees: GPSFilter.normalize(anchor + $0.offset)) }
        offsets = local.map(\.offset)
    }

    /// The wind at a session time, degrees true.
    public func fromDegrees(at t: Double) -> Double {
        guard let first = points.first, let last = points.last else { return anchor }
        if t <= first.t { return first.fromDegrees }
        if t >= last.t { return last.fromDegrees }
        var low = 0
        var high = points.count - 1
        while high - low > 1 {
            let middle = (low + high) / 2
            if points[middle].t <= t { low = middle } else { high = middle }
        }
        let fraction = (t - points[low].t) / (points[high].t - points[low].t)
        return GPSFilter.normalize(anchor + offsets[low] + (offsets[high] - offsets[low]) * fraction)
    }

    /// Largest difference between two traces, degrees, at either one's turns.
    func difference(from other: SailingWindTrace) -> Double {
        let times = points.map(\.t) + other.points.map(\.t) + [0]
        return times.map { abs(GPSFilter.signedDifference(from: fromDegrees(at: $0), to: other.fromDegrees(at: $0))) }
            .max() ?? 0
    }
}

/// Post-session sailing analysis: wind, maneuvers and VMG (docs/metrics.md).
public struct SailingAnalysis: Sendable {
    public enum WindSource: Sendable, Hashable {
        /// The user entered the direction.
        case user
        /// Estimated from the track.
        case estimate
        /// No direction: too little evidence and none entered.
        case none
    }

    /// The wind-from direction the analysis started from, degrees true.
    public var windFrom: Double?
    public var windSource: WindSource
    /// The track's own estimate, also when the user's direction was used.
    public var estimate: WindEstimate?
    /// The wind over time that maneuvers and VMG used: `windFrom` moved by persistent
    /// shifts. Nil without a direction.
    public var windTrace: SailingWindTrace?
    public var maneuvers: [SailingManeuver]
    /// Mean VMG while sailing upwind / downwind, m/s (downwind as a positive speed away
    /// from the wind). Nil without wind or time in that mode.
    public var upwindVMG: Double?
    public var downwindVMG: Double?
    /// Mean true wind angle while sailing upwind, degrees.
    public var pointingAngle: Double?
    /// Time and distance with the wind over the starboard / port side, outside maneuvers.
    public var starboard: SailingTackTotals
    public var port: SailingTackTotals
    /// Side-independent figures, for when only the wind's axis is known: mean |VMG| and
    /// mean angle to the axis (0–90°) while not reaching. Nil without such time.
    public var axisVMG: Double?
    public var axisAngle: Double?

    /// Whether the wind's side is known: the user entered it, or a forecast chose it.
    /// When false, upwind/downwind, tack/gybe and starboard/port must not be shown.
    public var windResolved: Bool {
        windSource == .user || (windSource == .estimate && estimate?.resolvedByPrior == true)
    }

    public var tackCount: Int { maneuvers.count { $0.event.type == .tack } }
    public var gybeCount: Int { maneuvers.count { $0.event.type == .gybe } }
}

extension SessionSelection {
    /// Wind, maneuvers and VMG for a sailing selection. A user direction (degrees true,
    /// 0...360) is the starting direction; otherwise the track's estimate, with
    /// `windPrior` (for example a modeled weather direction) choosing between axes and
    /// between each axis's two opposite directions. Persistent shifts seen in the turns
    /// move either (`SailingWindTrace`).
    public func sailingAnalysis(windFromDegreesTrue userWind: Double? = nil, windPrior: Double? = nil)
        -> SailingAnalysis
    {
        let runs = track.sport == .sailing ? sailingObservationRuns() : []
        let turns = SailingManeuverDetector.turns(in: runs)
        let validUser = userWind.flatMap { $0.isFinite && (0...360).contains($0) ? $0 : nil }
        let estimate = Self.sailingWindEstimate(runs, turns: turns, prior: windPrior ?? validUser)
        let wind = validUser ?? estimate?.fromDegrees
        let source: SailingAnalysis.WindSource = validUser != nil ? .user : (estimate != nil ? .estimate : .none)
        var analysis = SailingAnalysis(
            windFrom: wind, windSource: source, estimate: estimate, windTrace: nil, maneuvers: [], upwindVMG: nil,
            downwindVMG: nil, pointingAngle: nil, starboard: SailingTackTotals(), port: SailingTackTotals(),
            axisVMG: nil, axisAngle: nil)
        guard track.sport == .sailing, let wind else { return analysis }
        // A direction the user entered moves only for shifts two turns confirm.
        let trace = SailingWindTrace(
            anchor: wind, turns: turns, supportedAxes: validUser == nil ? estimate?.candidateAxes ?? [] : [])
        analysis.windTrace = trace
        analysis.maneuvers = SailingManeuverDetector.detect(
            in: runs, wind: trace.fromDegrees(at:), rules: analysis.windResolved ? .resolvedSailing : .sailing)

        var upwind = (time: 0.0, vmg: 0.0, angle: 0.0)
        var downwind = (time: 0.0, vmg: 0.0)
        var axis = (vmg: 0.0, angle: 0.0)
        var maneuverRanges = analysis.maneuvers.map(\.range).makeIterator()
        var maneuverRange = maneuverRanges.next()
        for run in runs {
            for (a, b) in zip(run, run.dropFirst()) {
                while let range = maneuverRange, range.upperBound <= a.t { maneuverRange = maneuverRanges.next() }
                // An interval that touches a turn belongs to the turn.
                if let range = maneuverRange, b.t > range.lowerBound { continue }
                // Every interval of the run counts, slow ones too, so light patches do
                // not bias the means toward the faster time.
                let dt = min(b.t - a.t, CourseHistogram.maximumFixWeight)
                guard dt > 0 else { continue }
                let speed = (a.speed + b.speed) / 2
                let angle = SailingVMG.trueWindAngle(course: a.course, windFrom: trace.fromDegrees(at: a.t))
                let vmg = speed * cos(angle * .pi / 180)
                if angle > 0 {
                    analysis.starboard.time += dt
                    analysis.starboard.distance += speed * dt
                } else {
                    analysis.port.time += dt
                    analysis.port.distance += speed * dt
                }
                if abs(angle) < SailingVMG.upwindLimit || abs(angle) > 180 - SailingVMG.upwindLimit {
                    axis.vmg += abs(vmg) * dt
                    axis.angle += min(abs(angle), 180 - abs(angle)) * dt
                }
                if abs(angle) < SailingVMG.upwindLimit {
                    upwind.time += dt
                    upwind.vmg += vmg * dt
                    upwind.angle += abs(angle) * dt
                } else if abs(angle) > 180 - SailingVMG.upwindLimit {
                    downwind.time += dt
                    downwind.vmg -= vmg * dt
                }
            }
        }
        if upwind.time > 0 {
            analysis.upwindVMG = upwind.vmg / upwind.time
            analysis.pointingAngle = upwind.angle / upwind.time
        }
        if downwind.time > 0 { analysis.downwindVMG = downwind.vmg / downwind.time }
        if upwind.time + downwind.time > 0 {
            analysis.axisVMG = axis.vmg / (upwind.time + downwind.time)
            analysis.axisAngle = axis.angle / (upwind.time + downwind.time)
        }
        return analysis
    }

    /// The track's wind estimate on its own (see `sailingAnalysis`).
    public func estimatedWind(prior: Double? = nil) -> WindEstimate? {
        guard track.sport == .sailing else { return nil }
        let runs = sailingObservationRuns()
        return Self.sailingWindEstimate(runs, turns: SailingManeuverDetector.turns(in: runs), prior: prior)
    }

    static func sailingWindEstimate(_ runs: [[SailingObservation]], turns: [SailingTurn], prior: Double?)
        -> WindEstimate?
    {
        CourseHistogram.sailingEstimate(
            main: courseHistogram(runs),
            lightAir: courseHistogram(runs, minimumSpeed: CourseHistogram.minimumLightAirSpeed),
            prior: prior, turns: turns.map(\.through))
    }

    static func courseHistogram(
        _ runs: [[SailingObservation]], minimumSpeed: Double = CourseHistogram.minimumSailingSpeed
    ) -> CourseHistogram {
        var histogram = CourseHistogram()
        for run in runs {
            for (a, b) in zip(run, run.dropFirst()) {
                histogram.add(a, until: b, minimumSpeed: minimumSpeed)
            }
        }
        return histogram
    }
}

extension CourseHistogram {
    /// Adds the interval from one observation to the next in its run: the first one's
    /// course, for the time between them (capped). A bridged fix's interpolated course,
    /// or a slower one, is no evidence. Live and session detail share it.
    mutating func add(_ observation: SailingObservation, until next: SailingObservation, minimumSpeed: Double) {
        guard !observation.bridged, observation.speed >= minimumSpeed else { return }
        add(course: observation.course, seconds: min(next.t - observation.t, Self.maximumFixWeight))
    }
}

/// One measurement of the wind's axis from a tack or gybe: the course midway between the
/// legs either side of it (`SailingTurn.through`), upwind for a tack and downwind for a
/// gybe, so only its axis is known. Courses on a steady leg measure nothing: they fit any
/// wind the boat could be sailing in.
public struct WindMeasurement: Sendable, Hashable {
    /// When the course passed through the axis, session s.
    public var t: Double
    /// Degrees true; either end of the axis.
    public var axis: Double
    /// The turn's approach-leg edge to departure-leg edge, session s (`t...t` if unknown).
    public var range: ClosedRange<Double>

    /// How close, s, two readings of a turn's start must be to be the same turn.
    public static let sameTurnStart = 0.5

    public init(t: Double, axis: Double, range: ClosedRange<Double>? = nil) {
        self.t = t
        self.axis = axis
        self.range = range ?? t...t
    }

    /// Whether `other` is this turn read again, in a later scan (the same turn revised,
    /// or found unchanged): equal, or their ranges overlap by more than an instant and
    /// start within `sameTurnStart`. Strict on purpose: two turns that only touch, or any
    /// doubt, are different turns, and a different turn is weighed afresh, which can only
    /// hide the laylines (Sol re-check of #306, 9d9bfd5, 2).
    public func isSameTurn(as other: WindMeasurement) -> Bool {
        if self == other { return true }
        let overlap = min(range.upperBound, other.range.upperBound) - max(range.lowerBound, other.range.lowerBound)
        return overlap > 0 && abs(range.lowerBound - other.range.lowerBound) <= Self.sameTurnStart
    }
}

/// Live sailing state for the sport page.
public struct LiveSailing: Sendable, Hashable {
    /// The track's wind estimate so far, its direction moved to the current local wind
    /// after a persistent shift; nil until two legs have enough time.
    public var wind: WindEstimate?
    /// Tacks and gybes so far, against the current estimate. Live the estimate has no
    /// prior, so a tack and a gybe can swap: show `maneuverCount` unless the wind's side
    /// is resolved.
    public var tacks: Int
    public var gybes: Int
    /// Current VMG and true wind angle from the current speed and smoothed course; nil
    /// without a wind estimate, speed or course.
    public var vmg: Double?
    public var trueWindAngle: Double?
    /// Every tack or gybe the estimator has taken in (its turns feed the estimate's votes and
    /// its shift trace) over the last `measurementHorizon` of fixes since it was found or last
    /// revised, in time order. Each is found up to a refresh (10 s) after its departure leg, and one scan
    /// can find several, so a consumer weighs each one, not only the latest. The estimate has
    /// measured nothing about the wind since the last; steady legs keep an old axis.
    public var windMeasurements: [WindMeasurement]

    /// How long a measurement stays in `windMeasurements` after the scan that found it, or
    /// that last revised it, s.
    public static let measurementHorizon = 120.0

    public var maneuverCount: Int { tacks + gybes }

    public init(
        wind: WindEstimate? = nil, tacks: Int = 0, gybes: Int = 0, vmg: Double? = nil, trueWindAngle: Double? = nil,
        windMeasurements: [WindMeasurement] = []
    ) {
        self.wind = wind
        self.tacks = tacks
        self.gybes = gybes
        self.vmg = vmg
        self.trueWindAngle = trueWindAngle
        self.windMeasurements = windMeasurements
    }
}

/// The causal side of the sailing analysis, fed by the session engine with accepted fixes.
/// It applies the post-session rules to what it has seen so far, so the counts converge on
/// session detail's. Every `refreshInterval` it finds turns in the recent observations (a
/// window reaching `rescanMargin` before the last scan), re-estimates the wind and its
/// trace, and looks for maneuvers in the same window, keeping the ones already found.
/// All observations are rescanned when the trace has moved more than `rescanWindChange`
/// since the maneuvers were found (at most every `minimumRescanInterval`). At the end the
/// turns, the estimate, the trace and the maneuvers are recomputed exactly as afterwards,
/// replacing what was counted live.
struct SailingTracker: Sendable {
    static let refreshInterval = 10.0
    /// Longer than a turn (20 s) plus both legs (5 s, or 12 s for a dead run) and the
    /// median's reach, s.
    static let rescanMargin = 60.0
    /// The wind may drift this far before the stored maneuvers are rescanned, degrees.
    static let rescanWindChange = 10.0
    /// A different axis replaces the shown one only after winning this many refreshes in
    /// a row by `axisSwitchMargin`, of leg time or, with more than twice the shown
    /// axis's turn votes, of score (leg time × (votes + 1)), so two near-equal axes
    /// cannot alternate.
    static let axisSwitchRefreshes = 6
    static let axisSwitchMargin = 1.1
    /// Full rescans run at most this often while live (the stop always runs one), s.
    static let minimumRescanInterval = 300.0

    /// Every observation and the run it belongs to (a change of run ID starts a new
    /// run), in a reference buffer that is copied only when shared, and counted then.
    private final class Store: @unchecked Sendable {
        // Mutated only through `SailingTracker.append`, after a uniqueness check.
        var observations: [SailingObservation] = []
        var runIDs: [Int] = []

        func copy() -> Store {
            let store = Store()
            store.observations = observations
            store.runIDs = runIDs
            return store
        }
    }

    private var store = Store()
    private var observations: [SailingObservation] { store.observations }
    private var runIDs: [Int] { store.runIDs }
    /// For tests: how often the history was copied because the tracker (inside its engine)
    /// was mutated while another copy still shared it. In place it stays 0.
    private(set) var storageCopies = 0
    private var builder = SailingEvidenceBuilder()
    /// The last accepted fix, usable or not: a longer gap than the replay route's breaks
    /// the run, as after the session.
    private var lastFixTime: Double?
    private var histogram = CourseHistogram()
    private var lightAirHistogram = CourseHistogram()
    private var turns: [SailingTurn] = []
    private var lastRefresh = -Double.infinity
    private var lastScan = -Double.infinity
    private var lastFullRescan = -Double.infinity
    /// The trace the stored maneuvers were last all found against.
    private var scanTrace: SailingWindTrace?
    /// A different axis waiting to replace the shown one, and for how many refreshes it has won.
    private var pendingAxis: (estimate: WindEstimate, refreshes: Int)?
    private var maneuvers: [SailingManeuver] = [] {
        // Counted when they change, not on every snapshot (once per fix): over a long
        // session that recount grew with the history. No `oldValue`, so an append stays
        // in place (SE-0268).
        didSet { tacks = maneuvers.count { $0.event.type == .tack } }
    }
    /// The estimate kept (with hysteresis; see `axisSwitchRefreshes`).
    private(set) var estimate: WindEstimate?
    /// The turns found or revised live in the last `LiveSailing.measurementHorizon` of fixes,
    /// as measurements of the wind's axis, with the scan that last changed each.
    private var recentMeasurements: [(found: Double, measurement: WindMeasurement)] = []
    /// Every turn found or revised in the last `measurementHorizon`, in time order (see
    /// `LiveSailing.windMeasurements`).
    var windMeasurements: [WindMeasurement] {
        recentMeasurements.map(\.measurement).sorted { $0.t < $1.t }
    }
    private(set) var trace: SailingWindTrace?
    /// For tests: how many times every observation was rescanned, and how many
    /// observations all scans visited.
    private(set) var fullRescans = 0
    private(set) var scannedObservations = 0

    /// The estimate as shown: its direction is the trace's latest.
    var wind: WindEstimate? {
        guard var estimate, let trace, let last = observations.last else { return estimate }
        estimate.fromDegrees = trace.fromDegrees(at: last.t)
        return estimate
    }

    /// Turns found so far. Live they are never removed, so the counts only grow.
    private(set) var tacks = 0
    var gybes: Int { maneuvers.count - tacks }

    /// One accepted fix. `course` is the receiver's raw course, as post-session.
    mutating func ingest(t: Double, speed: Double?, course: Double?, courseAccuracy: Double?) {
        if let lastFixTime, t - lastFixTime > SessionReplayTimeline.maxRouteGap { breakRun() }
        lastFixTime = max(lastFixTime ?? t, t)
        for observation in builder.add(t: t, speed: speed, course: course, courseAccuracy: courseAccuracy) {
            if let last = observations.last, runIDs.last == builder.runID {
                histogram.add(last, until: observation, minimumSpeed: CourseHistogram.minimumSailingSpeed)
                lightAirHistogram.add(last, until: observation, minimumSpeed: CourseHistogram.minimumLightAirSpeed)
            }
            if !isKnownUniquelyReferenced(&store) {
                store = store.copy()
                storageCopies += 1
            }
            store.observations.append(observation)
            store.runIDs.append(builder.runID)
        }
        if t - lastRefresh >= Self.refreshInterval { refresh(at: t, final: false) }
    }

    /// A pause, GPS anchor or unreliable course: evidence on either side is not joined.
    mutating func breakRun() {
        builder.breakRun()
    }

    /// A fix the GPS filter rejected: its course uncertainty can still break the run.
    mutating func reject(speed: Double?, courseAccuracy: Double?) {
        if SailingEvidenceBuilder.uncertainCourseBreaksRun(speed: speed, courseAccuracy: courseAccuracy) {
            breakRun()
        }
    }

    /// The session ended: a last full rescan, so a turn completed since the last periodic
    /// refresh is counted.
    mutating func finish(at t: Double) {
        breakRun()
        refresh(at: t, final: true)
    }

    private func estimateCandidate() -> WindEstimate? {
        CourseHistogram.sailingEstimate(
            main: histogram, lightAir: lightAirHistogram, prior: nil, turns: turns.map(\.through))
    }

    private func legTime(_ estimate: WindEstimate, as candidate: WindEstimate) -> Double {
        (candidate.lightAir ? lightAirHistogram : histogram).legTime(estimate)
    }

    private mutating func updateWind(final: Bool) {
        guard let candidate = estimateCandidate() else {
            if final {
                // The whole session gives no estimate: as afterwards, no wind.
                estimate = nil
                pendingAxis = nil
            }
            return
        }
        guard let current = estimate, !final, !(current.lightAir && !candidate.lightAir) else {
            // The first estimate, better evidence than light air, or the end: as after the session.
            estimate = candidate
            pendingAxis = nil
            return
        }
        if CourseHistogram.axisDifference(current.fromDegrees, candidate.fromDegrees) <= Self.rescanWindChange {
            // The same axis, drifting: follow it.
            estimate = candidate
            pendingAxis = nil
            return
        }
        // More time on its legs, or a clear majority of the turns (more than twice the
        // shown axis's votes) with a better score: one turn more on one of two near-equal
        // axes must not flip them back and forth.
        let directions = turns.map(\.through)
        let votes = (
            candidate: CourseHistogram.votes(for: candidate.fromDegrees, turns: directions),
            current: CourseHistogram.votes(for: current.fromDegrees, turns: directions)
        )
        let time = (candidate: legTime(candidate, as: candidate), current: legTime(current, as: candidate))
        let wins =
            time.candidate >= Self.axisSwitchMargin * time.current
            || (votes.candidate > 2 * votes.current
                && CourseHistogram.score(time.candidate, votes: votes.candidate)
                    >= Self.axisSwitchMargin * CourseHistogram.score(time.current, votes: votes.current))
        guard wins else {
            pendingAxis = nil
            return
        }
        let refreshes =
            pendingAxis.map {
                CourseHistogram.axisDifference($0.estimate.fromDegrees, candidate.fromDegrees)
                    <= Self.rescanWindChange
                    ? $0.refreshes + 1 : 1
            } ?? 1
        if refreshes >= Self.axisSwitchRefreshes {
            estimate = candidate
            pendingAxis = nil
        } else {
            pendingAxis = (candidate, refreshes)
        }
    }

    private mutating func refresh(at t: Double, final: Bool) {
        lastRefresh = t
        let first = final ? 0 : firstIndex(atOrAfter: lastScan - Self.rescanMargin)
        if final {
            // Exactly the turns session detail finds.
            turns = SailingManeuverDetector.turns(in: runs(from: 0))
        } else {
            for turn in SailingManeuverDetector.turns(in: runs(from: first)) {
                // The turns, their count and the estimate keep a turn's first reading.
                if !turns.contains(where: { $0.range.overlaps(turn.range) }) { turns.append(turn) }
                // Every scan's reading of every turn is passed on (Sol re-checks of #306,
                // ccdc976 1 and 9d9bfd5 1): a turn read again (`isSameTurn`), revised by
                // the fixes since or not, replaces its earlier reading, and a consumer
                // weighs it again; anything else is a new measurement.
                let measurement = WindMeasurement(t: turn.t, axis: turn.through, range: turn.range)
                let same = recentMeasurements.indices.filter {
                    recentMeasurements[$0].measurement.isSameTurn(as: measurement)
                }
                if same.count == 1 {
                    // A revision is a new reading, dated by this scan: it must reach the hold
                    // before the age limit below can drop it (Sol re-check of #306, 760a756: a
                    // GPS gap delayed the scan that revised a turn found two minutes before).
                    if recentMeasurements[same[0]].measurement != measurement {
                        recentMeasurements[same[0]] = (t, measurement)
                    }
                } else {
                    recentMeasurements.append((t, measurement))
                }
            }
            turns.sort { $0.t < $1.t }
            recentMeasurements.removeAll { t - $0.found > LiveSailing.measurementHorizon }
        }
        updateWind(final: final)
        guard let direction = estimate?.fromDegrees else {
            // The turns are scanned; without a wind there is nothing else to scan yet (and
            // at the end, as afterwards, no shifts and no maneuvers).
            if final {
                trace = nil
                scanTrace = nil
                maneuvers = []
            }
            lastScan = t
            return
        }
        let trace = SailingWindTrace(anchor: direction, turns: turns, supportedAxes: estimate?.candidateAxes ?? [])
        self.trace = trace
        let moved = scanTrace.map { trace.difference(from: $0) } ?? .infinity
        let rescanDue = moved > Self.rescanWindChange && t - lastFullRescan >= Self.minimumRescanInterval
        if final {
            // Exactly the maneuvers session detail finds: one counted live against an axis
            // the whole session no longer supports (a dipping rounding that outvoted it) goes.
            maneuvers = SailingManeuverDetector.detect(in: runs(from: 0), wind: trace.fromDegrees(at:))
            scanTrace = trace
            fullRescans += 1
        } else if scanTrace == nil || rescanDue {
            // Keep every turn already counted; add the ones this wind finds elsewhere.
            merge(SailingManeuverDetector.detect(in: runs(from: 0), wind: trace.fromDegrees(at:)))
            scanTrace = trace
            lastFullRescan = t
            fullRescans += 1
        } else {
            merge(SailingManeuverDetector.detect(in: runs(from: first), wind: trace.fromDegrees(at:)))
        }
        lastScan = t
    }

    private mutating func merge(_ found: [SailingManeuver]) {
        var added = false
        for maneuver in found
        where !maneuvers.contains(where: { $0.range.overlaps(maneuver.range) }) {
            maneuvers.append(maneuver)
            added = true
        }
        if added { maneuvers.sort { $0.event.t < $1.event.t } }
    }

    /// Observations from `start` on, split into runs.
    private mutating func runs(from start: Int) -> [[SailingObservation]] {
        scannedObservations += observations.count - start
        var result: [[SailingObservation]] = []
        var index = start
        while index < observations.count {
            let id = runIDs[index]
            var end = index
            while end < observations.count, runIDs[end] == id { end += 1 }
            result.append(Array(observations[index..<end]))
            index = end
        }
        return result
    }

    private func firstIndex(atOrAfter t: Double) -> Int {
        var (low, high) = (0, observations.count)
        while low < high {
            let mid = (low + high) / 2
            if observations[mid].t < t { low = mid + 1 } else { high = mid }
        }
        return low
    }
}
