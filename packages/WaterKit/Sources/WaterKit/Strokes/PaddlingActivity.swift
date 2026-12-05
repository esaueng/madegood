import Foundation

/// What the wrist says about paddling, for moving time (docs/metrics.md "Moving time and
/// auto-pause", "Portage"): the wrist cycles that count as strokes and the foot strikes of
/// walking, each with the time it became known. `SessionEngine` reads it alongside GPS, so
/// a steady stroke rhythm keeps a slow boat moving and walking with the boat is left out.
///
/// It is derived from the motion stream, so it is never stored: live, `LiveStrokes` builds
/// it as motion arrives; after the session, `StrokeAnalysis.detect` builds it from the
/// recording. Both use `Builder`, so they find the same evidence, and the engine applies
/// each item only once its `knownAt` is `Rules.evidenceDelay` behind the fix, so it acts on
/// it at the same fix live and after the session.
public struct PaddlingActivity: Sendable, Hashable, Codable {
    /// A wrist cycle that passed `StrokeGate`.
    public struct Cycle: Sendable, Hashable, Codable {
        /// The cycle's peak, s.
        public var t: Double
        /// Time since the previous counted cycle, as `StrokeDetector.Cycle.period`; nil after
        /// a pause, a sensor gap or a cycle the gate left out.
        public var period: Double?
        /// When the detector confirmed it, s.
        public var knownAt: Double

        public init(t: Double, period: Double?, knownAt: Double) {
            self.t = t
            self.period = period
            self.knownAt = knownAt
        }
    }

    /// A foot strike (`FootStrikeDetector`).
    public struct Step: Sendable, Hashable, Codable {
        public var t: Double
        public var knownAt: Double

        public init(t: Double, knownAt: Double) {
            self.t = t
            self.knownAt = knownAt
        }
    }

    /// In `knownAt` order.
    public var cycles: [Cycle]
    /// In `knownAt` order.
    public var steps: [Step]

    public init(cycles: [Cycle] = [], steps: [Step] = []) {
        self.cycles = cycles
        self.steps = steps
    }

    public var isEmpty: Bool { cycles.isEmpty && steps.isEmpty }

    /// The same evidence on another clock, leaving out items `transform` returns nil for.
    public func mapTimes(_ transform: (_ t: Double, _ knownAt: Double) -> (t: Double, knownAt: Double)?)
        -> PaddlingActivity
    {
        var previousKept = true
        var cycles: [Cycle] = []
        for cycle in self.cycles {
            guard let mapped = transform(cycle.t, cycle.knownAt) else {
                previousKept = false
                continue
            }
            cycles.append(Cycle(t: mapped.t, period: previousKept ? cycle.period : nil, knownAt: mapped.knownAt))
            previousKept = true
        }
        let steps = self.steps.compactMap { step in
            transform(step.t, step.knownAt).map { Step(t: $0.t, knownAt: $0.knownAt) }
        }
        return PaddlingActivity(cycles: cycles, steps: steps)
    }

    /// The thresholds the engine applies to the evidence. The defaults are provisional:
    /// they are set from synthetic motion and published wrist measurements, and lean towards
    /// counting (a rhythm must be clear before it keeps a slow boat moving, and walking must
    /// be clear before it is left out). Real recordings of slow upstream paddling, swell and
    /// portages have to confirm them.
    public struct Rules: Sendable, Hashable {
        /// The engine uses an item once its `knownAt` is this far behind the fix, s, so a live
        /// motion stream slightly behind GPS still gives the same decisions as the replay.
        public var evidenceDelay = 1.0
        /// A steady stroke rhythm: this many counted cycles in a row…
        public var rhythmCycles = 3
        /// …whose last two periods are within this range of the median of the recent ones…
        public var rhythmPeriodRange = 0.6...1.6
        /// …and the last cycle no older than min(this, 2.5 periods) plus one period (and the
        /// evidence delay), as the live stroke rate blanks, s.
        public var rhythmTimeout = 4.0
        /// A resume on a rhythm is dated back to its first cycle, but at most this far, s.
        public var rhythmLookback = 30.0
        /// Portage (walking with the boat): foot strikes at this cadence, Hz…
        public var stepFrequency = 1.4...2.4
        /// …this many in a row (one missed strike does not break the run)…
        public var walkingSteps = 8
        /// …each interval within this share of their median…
        public var stepRegularity = 0.25
        /// …at a walking Doppler speed, m/s, when the leg is confirmed.
        public var walkingSpeed = 0.5...2.5
        /// Walking ends this many longest step intervals after the last strike.
        public var walkingTimeoutSteps = 2.0
        /// A walk is dated back over the strikes leading into it, but at most this far before
        /// its regular strikes, s: as far as a resume on a rhythm (`rhythmLookback`).
        public var walkingLookback = 30.0
        /// Whether walking legs are left out at all.
        public var detectsPortage = true

        public init() {}
    }
}

/// Leaves out wrist cycles far weaker than the session's strokes: the boat rolling in swell
/// or chop moves the wrist with a regular rhythm, but much less than paddling does
/// (docs/metrics.md "Strokes"). A cycle counts when its lobe is at least `fraction` of the
/// median lobe of the last `window` counted cycles. Until `minimumReference` have counted,
/// and again once none has for `lifetime`, every cycle does: nothing is left out before the
/// session has paddled, and a long stretch of much gentler paddling is left out for at most
/// `lifetime`. It keeps every lobe of the last `lifetime`, not only the window, so when a
/// walk's arm swings are forgotten the window falls back to the strokes before them.
///
/// Causal, so live and post-session counts agree, and provisional: the fraction is set
/// between the simulator's paddling (median lobes 1.9–2.8) and synthetic swell and chop
/// (0.4 for a 0.3 Hz roll at 0.5 rad/s or 0.8 Hz chop, 0.7 for 0.4 Hz at 0.8 rad/s), and
/// needs real rough-water recordings.
public struct StrokeGate: Sendable, Hashable {
    public var fraction = 0.35
    public var window = 30
    public var minimumReference = 6
    /// s.
    public var lifetime = 300.0
    private struct Reference: Sendable, Hashable {
        var t: Double
        var peak: Double
    }
    private var recent: [Reference] = []

    public init() {}

    /// The lobe a cycle at `t` must reach; nil when every cycle counts.
    public func threshold(at t: Double) -> Double? {
        guard recent.count >= minimumReference, let last = recent.last, t - last.t <= lifetime else { return nil }
        return fraction * StrokeDetector.median(recent.suffix(window).map(\.peak))
    }

    /// Whether a cycle at `t` with this lobe counts.
    public func admits(peak: Double, at t: Double) -> Bool {
        threshold(at: t).map { peak >= $0 } ?? true
    }

    /// Adds a counted cycle's lobe to the reference.
    public mutating func learn(peak: Double, at t: Double) {
        if let stale = recent.firstIndex(where: { t - $0.t <= lifetime }) {
            recent.removeFirst(stale)
        } else {
            recent.removeAll()
        }
        recent.append(Reference(t: t, peak: peak))
    }

    /// Takes the lobes of cycles from `t` on out of the reference: they turned out not to
    /// be strokes (a walk, found some strikes after it began).
    public mutating func forget(from t: Double) {
        recent.removeAll { $0.t >= t }
    }
}

/// Foot strikes in wrist motion, for portage detection (docs/metrics.md "Portage"). Each
/// step on land sends a short jolt up the arm; paddling moves the wrist smoothly. The
/// vertical user acceleration (along gravity), averaged into 40 ms bins, is high-passed
/// at 4 Hz, which keeps the jolt and drops the slower paddling and arm-swing motion, and a
/// strike is the top of a jolt above the threshold. Causal and streaming like
/// `StrokeDetector`.
public struct FootStrikeDetector: Sendable {
    public struct Config: Sendable, Hashable {
        public var binInterval = 0.04
        /// High-pass corner, Hz.
        public var highPass = 4.0
        /// A strike's jolt reaches at least this, m/s²…
        public var threshold = 1.2
        /// …and strikes are at least this far apart, s (a jolt rings for less).
        public var minGap = 0.3
        /// A jolt is followed for at most this long before its top is taken, s.
        public var peakWindow = 0.12
        /// A longer gap between samples restarts the filter, s.
        public var restartAfterGap = 0.2

        public init() {}
    }

    public let config: Config
    private var binIndex: Int?
    private var acceleration = Vector3.zero
    private var gravity = Vector3.zero
    private var count = 0
    private var lastSampleTime: Double?
    private var filter: Biquad
    private var primed = false
    private var candidate: (t: Double, value: Double, start: Double)?
    private var lastStrike: Double?

    public init(config: Config = Config()) {
        self.config = config
        filter = Biquad.highPass(cutoff: config.highPass, sampleRate: 1 / config.binInterval)
    }

    /// Adds a sample; returns a strike confirmed by it, if any.
    public mutating func ingest(_ sample: MotionSample) -> Double? {
        let values = [
            sample.userAcceleration.x, sample.userAcceleration.y, sample.userAcceleration.z,
            sample.gravity.x, sample.gravity.y, sample.gravity.z,
        ]
        guard sample.t.isFinite, values.allSatisfy(\.isFinite) else { return nil }
        let index = Int((sample.t / config.binInterval).rounded(.down))
        if let current = binIndex, index < current { return nil }
        let gap = lastSampleTime.map { sample.t - $0 } ?? 0
        lastSampleTime = max(lastSampleTime ?? sample.t, sample.t)
        var strike: Double?
        if let current = binIndex, index > current {
            strike = closeBin(current)
            if gap > config.restartAfterGap {
                filter = Biquad.highPass(cutoff: config.highPass, sampleRate: 1 / config.binInterval)
                primed = false
                candidate = nil
            }
        }
        binIndex = index
        acceleration = Vector3(
            x: acceleration.x + sample.userAcceleration.x, y: acceleration.y + sample.userAcceleration.y,
            z: acceleration.z + sample.userAcceleration.z)
        gravity = Vector3(
            x: gravity.x + sample.gravity.x, y: gravity.y + sample.gravity.y, z: gravity.z + sample.gravity.z)
        count += 1
        return strike
    }

    /// Closes the last bin at the end of the motion; returns a strike that confirms. Once:
    /// the bin is empty afterwards.
    public mutating func finish() -> Double? {
        guard let binIndex else { return nil }
        return closeBin(binIndex)
    }

    private mutating func closeBin(_ index: Int) -> Double? {
        guard count > 0 else { return nil }
        defer {
            acceleration = .zero
            gravity = .zero
            count = 0
        }
        guard let down = StrokeDetector.normalized(gravity) else { return nil }
        let n = Double(count)
        let vertical = (acceleration.x * down.x + acceleration.y * down.y + acceleration.z * down.z) / n
        if !primed {
            filter.prime(vertical)
            primed = true
        }
        let value = abs(filter.step(vertical))
        let t = (Double(index) + 0.5) * config.binInterval
        var strike: Double?
        if let current = candidate {
            if value > current.value {
                candidate = (t, value, current.start)
            } else if value < config.threshold || t - current.start >= config.peakWindow {
                strike = current.t
                lastStrike = current.t
                candidate = nil
            }
        } else if value >= config.threshold, lastStrike.map({ t - $0 >= config.minGap }) ?? true {
            candidate = (t, value, t)
        }
        return strike
    }
}

extension PaddlingActivity {
    /// Builds the evidence from motion as it arrives: the stroke detector (whose cycles
    /// the gate filters) and the foot-strike detector, with each item stamped with the
    /// time of the sample that confirmed it.
    public struct Builder: Sendable {
        public private(set) var detector: StrokeDetector
        public private(set) var activity = PaddlingActivity()
        /// The detector's cycles that passed the gate, in order (strokes come from these).
        public private(set) var admittedCycles: [StrokeDetector.Cycle] = []
        private var gate = StrokeGate()
        private var footStrikes = FootStrikeDetector()
        private var walking = WalkingRhythm(rules: Rules())
        private var seenCycles = 0
        private var previousAdmitted = true

        public init(sport: Sport, config: StrokeDetector.Config = StrokeDetector.Config()) {
            detector = StrokeDetector(sport: sport, config: config, recordsCycles: true)
        }

        public mutating func ingest(_ sample: MotionSample) {
            detector.ingest(sample)
            if let strike = footStrikes.ingest(sample) {
                let step = Step(t: strike, knownAt: sample.t)
                activity.steps.append(step)
                walking.add(step)
            }
            forgetWalk(at: sample.t)
            collectCycles(knownAt: sample.t)
        }

        /// The user's pause and resume, for the detector.
        public mutating func ingest(_ event: SessionEvent) {
            detector.ingest(event)
        }

        public mutating func advance(to t: Double) {
            detector.advance(to: t)
        }

        /// Ends the motion after `last`: the stroke detector closes its last bin and settles
        /// an axis still waiting for a full window (`StrokeDetector.finish()`), and the
        /// foot-strike detector closes its last bin, so a strike that bin confirms counts.
        /// What each finds is known at the middle of its own bin after `last`'s, where a
        /// closing sample would land.
        public mutating func finish(after last: MotionSample) {
            func closing(_ binInterval: Double) -> Double {
                ((last.t / binInterval).rounded(.down) + 1.5) * binInterval
            }
            detector.finish()
            let stepKnownAt = closing(footStrikes.config.binInterval)
            if let strike = footStrikes.finish() {
                let step = Step(t: strike, knownAt: stepKnownAt)
                activity.steps.append(step)
                walking.add(step)
            }
            forgetWalk(at: stepKnownAt)
            collectCycles(knownAt: closing(detector.config.binInterval))
        }

        private mutating func collectCycles(knownAt: Double) {
            let cycles = detector.cycles
            guard cycles.count > seenCycles else { return }
            let isWalking = walking.walkingSince(at: knownAt) != nil
            for var cycle in cycles[seenCycles...] {
                guard gate.admits(peak: cycle.peak, at: cycle.t) else {
                    previousAdmitted = false
                    continue
                }
                if !isWalking { gate.learn(peak: cycle.peak, at: cycle.t) }
                if !previousAdmitted { cycle.period = nil }
                previousAdmitted = true
                admittedCycles.append(cycle)
                activity.cycles.append(Cycle(t: cycle.t, period: cycle.period, knownAt: max(knownAt, cycle.t)))
            }
            seenCycles = cycles.count
        }

        /// An arm swing is no reference for strokes: once a walk is found, the cycles since
        /// it began (however long it took to confirm) leave the gate's reference.
        private mutating func forgetWalk(at t: Double) {
            guard let walkStart = walking.walkingSince(at: t) else { return }
            gate.forget(from: walkStart - Self.walkLead)
        }

        /// Cycles this close before a walk's first strike are part of it, s.
        static let walkLead = 1.0

        /// Admitted cycles with their current side (side switches relabel earlier cycles).
        public var cyclesWithSides: [StrokeDetector.Cycle] {
            guard detector.tracksSide else { return admittedCycles }
            var sides: [Double: Int] = [:]
            for cycle in detector.cycles { sides[cycle.t] = cycle.side }
            return admittedCycles.map { cycle in
                var cycle = cycle
                cycle.side = sides[cycle.t] ?? cycle.side
                return cycle
            }
        }
    }
}

/// The engine's view of the stroke rhythm, from evidence cycles in order.
struct StrokeRhythm: Sendable {
    let rules: PaddlingActivity.Rules
    private var periods: [Double] = []
    private var runCycles = 0
    private var runStart: Double?
    private var lastCycle: Double?

    init(rules: PaddlingActivity.Rules) { self.rules = rules }

    mutating func add(_ cycle: PaddlingActivity.Cycle) {
        if let period = cycle.period, runStart != nil {
            runCycles += 1
            periods.append(period)
            if periods.count > 6 { periods.removeFirst() }
        } else {
            runCycles = 1
            periods.removeAll()
            runStart = cycle.t
        }
        lastCycle = cycle.t
    }

    mutating func reset() {
        periods.removeAll()
        runCycles = 0
        runStart = nil
        lastCycle = nil
    }

    /// The latest cycle known.
    var lastCycleTime: Double? { lastCycle }

    /// The start of the steady rhythm going on at `t`, or nil when there is none.
    func steadySince(at t: Double) -> Double? {
        guard runCycles >= rules.rhythmCycles, periods.count >= 2, let lastCycle, let runStart else { return nil }
        let median = StrokeDetector.median(periods)
        let range = (rules.rhythmPeriodRange.lowerBound * median)...(rules.rhythmPeriodRange.upperBound * median)
        guard periods.suffix(2).allSatisfy({ range.contains($0) }) else { return nil }
        let timeout = min(rules.rhythmTimeout, 2.5 * median) + median + rules.evidenceDelay
        guard t - lastCycle <= timeout else { return nil }
        return max(runStart, t - rules.rhythmLookback)
    }
}

/// The engine's view of walking, from foot strikes in order.
struct WalkingRhythm: Sendable {
    let rules: PaddlingActivity.Rules
    /// The current run of strikes: consecutive ones a step apart, or two steps (one missed
    /// strike, never two in a row), oldest first.
    private var run: [Double] = []
    /// Intervals of single steps in the run, most recent last.
    private var intervals: [Double] = []
    /// Whether the run's last interval was a missed strike.
    private var missed = false
    /// The first strike of the strikes leading up to now with no gap longer than a step,
    /// even uneven ones.
    private var strideStart: Double?
    private var lastStrike: Double?
    /// Where the current run's walk begins, set when the run first becomes regular: the
    /// first of the strikes leading into its regular strikes over gaps a step could make
    /// (never over a missed strike or a longer gap), at most `walkingLookback` before them.
    private var walkStart: Double?

    init(rules: PaddlingActivity.Rules) { self.rules = rules }

    private var shortest: Double { 1 / rules.stepFrequency.upperBound }
    private var longest: Double { 1 / rules.stepFrequency.lowerBound }

    mutating func add(_ step: PaddlingActivity.Step) {
        // Only a gap a step could make (the slowest step, measured to the foot-strike
        // detector's bin): jolts further apart, such as the paddle knocking the boat, are not
        // the start of a walk.
        if let lastStrike, step.t - lastStrike <= longest + FootStrikeDetector.Config().binInterval {
            strideStart = strideStart ?? lastStrike
        } else {
            strideStart = step.t
        }
        lastStrike = step.t
        if let last = run.last {
            let interval = step.t - last
            if (shortest...longest).contains(interval) {
                intervals.append(interval)
                missed = false
            } else if !missed, ((2 * shortest)...(2 * longest)).contains(interval) {
                // Jolts two steps apart after a walk (the paddle knocking the boat) would
                // otherwise keep it going as missed strikes.
                missed = true
            } else {
                run.removeAll()
                intervals.removeAll()
                missed = false
                walkStart = nil
            }
        }
        run.append(step.t)
        if intervals.count > 32 { intervals.removeFirst(intervals.count - 32) }
        if walkStart == nil, isRegular {
            let regular = run[max(0, run.count - rules.walkingSteps)]
            // The chain of step gaps reaches back past the regular strikes only when it is
            // unbroken up to now; the run's own first strike may lie across a missed strike.
            let leadIn = strideStart.map { min($0, regular) } ?? regular
            walkStart = max(leadIn, regular - rules.walkingLookback)
        }
    }

    /// Whether the run's last intervals make a walk, whenever its last strike was.
    private var isRegular: Bool {
        let needed = rules.walkingSteps - 1
        guard rules.detectsPortage, intervals.count >= needed else { return false }
        let recent = Array(intervals.suffix(needed))
        let median = StrokeDetector.median(recent)
        return recent.allSatisfy { abs($0 - median) <= rules.stepRegularity * median }
    }

    mutating func reset() {
        run.removeAll()
        intervals.removeAll()
        missed = false
        strideStart = nil
        lastStrike = nil
        walkStart = nil
    }

    /// The first strike of the walk going on at `t` (with the uneven steps that led into it,
    /// back at most `walkingLookback` before its regular strikes), or nil when there is none.
    func walkingSince(at t: Double) -> Double? {
        guard isRegular, let last = run.last, let walkStart else { return nil }
        guard t - last <= rules.walkingTimeoutSteps * longest + rules.evidenceDelay else { return nil }
        return walkStart
    }
}

/// Evidence stamped with when it became known.
protocol KnownAt {
    var knownAt: Double { get }
}

extension PaddlingActivity.Cycle: KnownAt {}
extension PaddlingActivity.Step: KnownAt {}
