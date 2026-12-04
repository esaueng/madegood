import Foundation

/// Paddle stroke detection from wrist motion (docs/PLAN.md §5, docs/metrics.md "Strokes").
///
/// Causal and streaming, so the same code runs live on the watch and phone and over a
/// whole recording afterwards. The pipeline:
///
/// 1. Motion samples are averaged into fixed 40 ms bins (25 Hz), whatever the sensor rate.
/// 2. Each of the six channels (rotation rate, and user acceleration scaled to a comparable
///    size) is band-passed to 0.3–3 Hz. The cadence (the wrist cycle's period, from the
///    autocorrelation of the six channels) lowers the low edge for slow paddling, so the
///    cycle's fundamental always passes and its second half does not count as a cycle.
/// 3. The filtered vector is projected onto its main axis of movement: the first principal
///    component over the last 3 s (at least 1.25 cycles when paddling is slower), refreshed
///    every 0.5 s, signed so the projection's
///    long-run skewness is positive (the same lobe at any sample rate or start time). A window
///    too quiet to hold a stroke has no axis: detection waits for movement to return.
/// 4. A wrist cycle is a positive lobe of that signal above an adaptive threshold (a share
///    of its running RMS, never below a noise floor), followed by a swing below a negative
///    hysteresis level. Cycles closer than the minimum gap are merged.
///
/// Kayak counts two strokes per wrist cycle (left and right); canoe and SUP count one, and
/// track the paddling side from the change in wrist orientation (gravity in the device frame).
public struct StrokeDetector: LiveAnalyzer {
    public struct Config: Sendable, Hashable {
        /// Width of the averaging bins, s (25 Hz).
        public var binInterval = 0.04
        /// Pass band of the stroke signal, Hz.
        public var lowCut = 0.3
        public var highCut = 3.0
        /// Lower low edges for slow paddling, Hz, highest first. The band's low edge is the
        /// highest of `lowCut` and these that is at most `lowCutPerCycle` / the cadence, so
        /// the fundamental of a wrist cycle (1 / its period) sits at least 1.33 times above
        /// it. At 0.3 Hz a 4 s cycle's fundamental lost more than its second harmonic, and the
        /// second half of each cycle counted as a cycle of its own.
        public var slowLowCuts = [0.2, 0.135, 0.09]
        public var lowCutPerCycle = 0.75
        /// The cadence: the lag of the first strong peak of the six channels' autocorrelation.
        /// Each lag is averaged with a time constant of this many lags, at least
        /// `cadenceMinimumTimeConstant` s, so a short cycle shows within seconds of a change
        /// of pace and a long one is still averaged over more than a cycle...
        public var cadenceTimeConstantLags = 1.5
        public var cadenceMinimumTimeConstant = 2.0
        /// ...looked for between these periods, s...
        public var cadenceShortestPeriod = 0.4
        public var cadenceLongestPeriod = 8.0
        /// ...on pairs of bins averaged (12.5 Hz), which is plenty for a cycle of 0.4 s or
        /// longer, re-estimated this often, s...
        public var cadenceUpdateInterval = 1.0
        /// ...when its highest peak correlates at least this much (otherwise the last cadence
        /// stays, as through a rest)...
        public var cadenceMinimumCorrelation = 0.3
        /// ...taking the shortest peak at least this share of the highest, so a cycle is not
        /// mistaken for two (a harmonic's peak at half the period is weaker) or for half of one.
        public var cadencePeakShare = 0.8
        /// A cadence more than this share away from the current one is taken only when the
        /// next estimate agrees within it: for a moment after an abrupt change of axis the
        /// short lags lose their correlation before the long ones do.
        public var cadenceChange = 0.15
        /// The low edge changes only when the cadence asks for one at least this share past
        /// the current edge, so a cadence near a boundary does not switch back and forth.
        public var lowCutHysteresis = 0.1
        /// Window of the principal-axis estimate, s, and how often it is refreshed. PLAN §5
        /// suggests 5 s; 3 s follows a canoe or SUP side switch within about a stroke,
        /// where 5 s missed a stroke or two at each switch on the synthetic tests.
        public var axisWindow = 3.0
        public var axisUpdateInterval = 0.5
        /// Slower paddling widens the window to this many cycles of the cadence (rounded to
        /// 0.5 s), up to `longestAxisWindow`, s: an axis fitted to less than a cycle turns
        /// within it, and each turn could move the peak to the other lobe.
        public var axisWindowCycles = 1.25
        public var longestAxisWindow = 10.0
        /// A window whose RMS along its main axis is below this holds nothing a cycle could
        /// come from (the threshold floor is 0.25): its axis would follow noise. There is no
        /// axis until movement returns; then a new one is fitted to it and detection runs over
        /// the window's bins that waited for it.
        public var quietAxisRMS = 0.15
        /// The axis's sign (which lobe of the wrist cycle is the peak) follows the long-run
        /// skewness of the projected signal. The second and third moments of the filtered
        /// channels are averaged with this time constant (evenly over the first bins after a
        /// start or gap), s, and each axis is evaluated on them...
        public var polarityTimeConstant = 60.0
        /// ...and the sign flips once that skewness is below minus this, so noise around zero
        /// does not flip it back and forth.
        public var polarityDeadBand = 0.05
        /// Third moments grow with the cube of the amplitude, so much stronger motion before
        /// (carrying the boat, or harder paddling) held the sign for minutes after it: gentle
        /// strokes after a carry were counted on their smaller lobe. When the axis window's
        /// movement (RMS over the six channels) has been weaker than the moments' by more than
        /// this factor at every axis estimate for a whole axis window, the moments restart from
        /// the window and the axis takes the sign of their skewness.
        public var momentRestartRatio = 3.0
        /// An axis further than this from the one whose sign was last decided (|cosine| below
        /// it) takes the sign of its skewness without the dead band: that axis says nothing
        /// about it. Measured from the last decision, not the previous estimate, so a turn
        /// gives the same sign however many steps it takes.
        public var axisTurnCosine = 0.7
        /// A restart or the end of the motion before a full axis window still decides the
        /// axis when the samples since the start or the restart span this much, s (first to
        /// last sample, whatever the bins' alignment), and detects strokes in them.
        public var minimumAxisWindow = 1.0
        /// User acceleration is divided by this before it is combined with rotation rate,
        /// m/s² per rad/s, so neither dominates just because of its unit.
        public var accelerationScale = 4.0
        /// Time constant of the running RMS behind the adaptive threshold, s.
        public var rmsTimeConstant = 3.0
        /// A cycle's peak must exceed this share of the running RMS...
        public var thresholdFactor = 0.5
        /// ...and this absolute floor, which keeps sensor noise at rest from counting.
        public var thresholdFloor = 0.25
        /// After a peak the signal must fall below -hysteresisFactor × threshold before
        /// the next cycle can start...
        public var hysteresisFactor = 0.3
        /// A lobe that has swung below that level ends a cycle once the signal also swings
        /// below minus this share of the lobe's height (the cycle's other half) or the next
        /// lobe starts, whichever comes first, so steady strokes count however small their
        /// recovery swing; if the window goes quiet first, the motion stopped after it and it
        /// is not a cycle (where the samples end, see `stretchEndPeriods`). Where a
        /// stretch of paddling starts and ends in the same phase of the cycle (a single
        /// cycle between rests, as at a stop), that lobe is cut in two, one part at each end,
        /// and its last part, followed only by the filters' tail, counted a second time.
        public var swingShare = 0.17
        /// Peaks closer than max(minCycleGap, minGapFraction × typical period) are one cycle, s.
        public var minCycleGap = 0.33
        public var minGapFraction = 0.45
        /// A lobe smaller than this share of the last counted one, and closer to it than
        /// minGapFraction × the cadence the autocorrelation shows now, is part of its cycle.
        public var innerLobeShare = 0.75
        /// Where the samples end (the end of the recording, a sensor gap), a lobe that swung
        /// below the hysteresis level and is still waiting for the cycle's other half or the
        /// next lobe counts when its peak is this many median periods after the last cycle's,
        /// or when it is the first since the start, the last gap or the last quiet window.
        public var stretchEndPeriods = 0.6...1.6
        /// A longer interval between cycles is a pause: it does not count toward the rate, s.
        /// Slower paddling raises it to `pauseCycles` times the cadence, up to
        /// `longestCyclePeriod`: a fixed 4 s left kayak below 30 spm (and canoe below 15)
        /// without a rate.
        public var maxCyclePeriod = 4.0
        public var pauseCycles = 1.6
        public var longestCyclePeriod = 10.0
        /// The rate uses the median of up to this many recent cycle periods.
        public var rateCycles = 6
        /// A sensor gap longer than this restarts the filters, the principal axis and the
        /// rate, s. Shorter gaps are filled by interpolating between the bins either side,
        /// never by holding the last value, which can turn a single spike into a lobe.
        public var restartAfterGap = 0.2
        /// Sides (canoe, SUP; see `SideTracker`): each cycle takes the side of the nearest
        /// remembered paddling orientation (mean gravity direction in the device frame). One
        /// further than this from every remembered orientation is new, on the other side from
        /// the orientation paddled most, degrees...
        public var sideSwitchAngle = 40.0
        /// ...and this many cycles in a row that are new or nearer an orientation of the other
        /// side, within `sideAgreementAngle` of their mean, confirm a switch.
        public var sideSwitchCycles = 3
        public var sideAgreementAngle = 30.0
        /// Orientations remembered; the one used longest ago is forgotten beyond this.
        public var sideOrientations = 4
        /// A cycle on an orientation moves it this share of the way toward the cycle, scaled
        /// down linearly to nothing at `sideSwitchAngle`.
        public var sideTrackingWeight = 0.2
        /// An orientation on the other side paddled for fewer than this many cycles is
        /// forgotten once this many cycles have passed without it.
        public var sideBriefOrientationCycles = 10

        public init() {}
    }

    /// One detected wrist cycle. Kayak cycles hold two strokes, canoe and SUP cycles one.
    public struct Cycle: Sendable, Hashable {
        /// Time of the cycle's peak, s (same clock as the samples).
        public var t: Double
        /// Time since the previous cycle when it counts toward the rate (not across a
        /// pause or sensor gap), s.
        public var period: Double?
        /// Paddling side, 0 or 1, for single-blade sports; nil for kayak. Side 0 is the side
        /// paddled first, not left or right: the watch cannot tell which wrist it is on.
        public var side: Int?
        /// Height of the cycle's lobe on the main axis (rad/s, with acceleration scaled by
        /// `accelerationScale`), for `StrokeGate`.
        public var peak: Double = 0
    }

    public struct Metrics: Sendable, Hashable {
        public var strokeCount: Int
        /// Strokes per minute from the recent cycles; nil before three cycles in a row or
        /// once paddling has stopped.
        public var strokeRate: Double?
        /// Confirmed side switches (canoe, SUP).
        public var sideSwitches: Int
        public var lastStrokeAt: Double?

        public init(strokeCount: Int = 0, strokeRate: Double? = nil, sideSwitches: Int = 0, lastStrokeAt: Double? = nil) {
            self.strokeCount = strokeCount
            self.strokeRate = strokeRate
            self.sideSwitches = sideSwitches
            self.lastStrokeAt = lastStrokeAt
        }
    }

    public let config: Config
    public let strokesPerCycle: Int
    public let tracksSide: Bool
    /// Every detected cycle, when created with `recordsCycles` (post-session analysis).
    public private(set) var cycles: [Cycle] = []
    private let recordsCycles: Bool

    // Binning
    private var binIndex: Int?
    private var binSum = [Double](repeating: 0, count: 9)
    private var binCount = 0
    private var lastBin: [Double]?
    /// Missing bins waiting for the next bin, to be interpolated when it closes.
    private var pendingGap: (firstIndex: Int, count: Int)?
    /// Manual pause (docs/metrics.md "Strokes"): a cycle whose peak falls in a pause
    /// interval [pause, resume) does not count, and no period spans a pause.
    private var pausedSince: Double?
    /// Closed manual pauses, oldest first, on the samples' clock.
    public private(set) var manualPauses: [Range<Double>] = []
    // Gaps
    private var lastSampleTime: Double?
    /// Restarts after sensor gaps (for tests).
    private(set) var restarts = 0
    // Filtering: one band per low edge (`lowCuts`), all running, so a change of edge has no
    // transient.
    private let lowCuts: [Double]
    /// Six channels per band, band after band.
    private var highPass: [Biquad] = []
    private var lowPass: [Biquad] = []
    private var filtersPrimed = false
    /// The band in use (an index into `lowCuts`).
    private(set) var band = 0
    // Cadence
    /// The wrist cycle's period from the autocorrelation, s; nil until one is found. It
    /// stays through rests and sensor gaps.
    private(set) var cadence: Double?
    /// The last estimate (nil when there was none): a cadence more than
    /// `cadenceChange` away from the current one is taken only when two estimates in a row
    /// agree on it.
    private var lastCadenceEstimate: Double?
    /// The axis window has been too quiet for an axis since the last axis. The
    /// autocorrelation starts afresh when it goes quiet: as the bout before decays, a
    /// multiple of the cycle outlives the cycle, and the next bout would start on it.
    private var quiet = false
    /// Quiet, and the lowest band quiet too over the longest cycle (a rest): no cadence is
    /// read, so rocking at rest cannot set it.
    private var resting = false
    /// The lowest band's recent pairs of bins (the cadence's steps), and their running
    /// autocorrelation by lag (in steps).
    private var cadenceHistory: BinRing
    /// The lowest band's sum over the bins of the current pair, and how many there are.
    private var cadencePair = [Double](repeating: 0, count: 6)
    private var cadencePairBins = 0
    private var correlation: [Double] = []
    /// The energy averaged the same way as each lag, to normalize it.
    private var correlationEnergy: [Double] = []
    /// Products averaged into each lag since the start or the last gap.
    private var correlationCounts: [Int] = []
    /// Each lag's weight once it is settled (1 / its time constant in steps).
    private let correlationWeights: [Double]
    private var binsSinceCadence = 0
    /// Bins the first axis has been held back for the cadence (nil when it is not held), and
    /// how many there were when it came.
    private var heldBins: Int?
    private var heldBinsAtAxis = 0
    // Principal axis
    /// Recent bins, every band side by side (6 channels each).
    private var window: BinRing
    /// Time of the newest bin in `window`.
    private var windowEnd = 0.0
    private var binsSinceAxis = 0
    private var axis: [Double]?
    /// The axis when its sign was last decided (a first axis, a turn or a flip).
    private var signReference: [Double]?
    /// Running second (6 × 6) and third (6 × 6 × 6) moments of the filtered channels (their
    /// distinct entries, `Moments`, band after band), and how many bins they hold since the
    /// start or the last gap.
    private var secondMoments: [Double] = []
    private var thirdMoments: [Double] = []
    /// The filtered bin, every band side by side, reused.
    private var bands: [Double] = []
    private var momentBins = 0
    /// Since when the axis window has been much weaker than the moments (`momentRestartRatio`).
    private var weakerThanMomentsSince: Double?
    /// Restarts of the moments after much stronger motion (for tests).
    private(set) var momentRestarts = 0
    /// Times the sign was decided (a flip, a turned axis, a new axis after a quiet window)
    /// since the last peak: an interval between peaks either side of one may span a change of
    /// lobe, so it is not a period. All of them, not only the latest: a turn and a flip can
    /// both come before a cycle ends.
    private var signDecisions: [Double] = []
    /// Every sign decision, when created with `recordsCycles` (for tests).
    private(set) var signDecisionLog: [Double] = []
    /// Polarity flips and turned axes that took their own sign (for tests).
    private(set) var polarityFlips = 0
    private(set) var axisTurns = 0
    /// Quiet windows that left the detector without an axis (for tests).
    private(set) var quietWindows = 0
    /// Time of the last bin run through detection.
    private var lastProjected: Double?
    /// Time of the first sample since the start or the last restart.
    private var stretchStart: Double?
    /// Bins run through the filters (for tests).
    private(set) var processedBins = 0
    // Detection
    private var meanSquare = 0.0
    private var inLobe = false
    private var lobePeak = (t: 0.0, value: 0.0)
    /// A lobe that swung below the hysteresis level without the cycle's other half, waiting
    /// for it (`swingShare`) or the next lobe to make it a cycle.
    private var pendingLobe: EndedLobe?
    /// When the current lobe rose above the threshold, and when the last counted cycle's did.
    private var lobeStart = 0.0
    private var lastLobeStart: Double?
    /// The previous two projected values, for locating a peak between bins.
    private var previous: (older: Double, old: Double)?
    private var peakIsPrevious = false
    private var gravitySum = Vector3.zero
    private var gravityCount = 0
    private var cycleGravity = Vector3.zero
    private var lastPeak: Double?
    private var periods: [Double] = []
    /// Cycles counted since the start, the last sensor gap or the last quiet window.
    private var stretchCycles = 0
    /// The last counted cycle's lobe height.
    private var lastCycleHeight = 0.0
    private var latestTime: Double?
    private var strokeCount = 0
    // Sides
    private var sides: SideTracker

    public init(sport: Sport, config: Config = Config(), recordsCycles: Bool = false) {
        self.config = config
        strokesPerCycle = sport == .kayak ? 2 : 1
        tracksSide = sport == .canoe || sport == .sup
        self.recordsCycles = recordsCycles
        sides = SideTracker(config: config)
        let lowCuts = [config.lowCut] + config.slowLowCuts.filter { $0 > 0 && $0 < config.lowCut }.sorted(by: >)
        self.lowCuts = lowCuts
        let windowBins = Int((max(config.axisWindow, config.longestAxisWindow) / config.binInterval).rounded())
        window = BinRing(width: 6 * lowCuts.count, capacity: windowBins)
        let step = Double(Self.cadenceBins) * config.binInterval
        let lags = Int((config.cadenceLongestPeriod / step).rounded(.up)) + 1
        cadenceHistory = BinRing(width: 6, capacity: lags + 1)
        correlationWeights = (0...lags).map { lag in
            let timeConstant = max(config.cadenceMinimumTimeConstant, config.cadenceTimeConstantLags * Double(lag) * step)
            return min(1, step / timeConstant)
        }
        bands = [Double](repeating: 0, count: 6 * lowCuts.count)
        resetFilters()
        resetMoments()
    }

    /// Motion samples, and the user's pause and resume events. Pause events the engine
    /// generated (`{"auto": true}`, auto-pause) are ignored: strokes count through
    /// auto-pause. Feed events in time order with the motion.
    public mutating func ingest(_ sample: Sample) {
        switch sample {
        case .motion(let motion): ingest(motion)
        case .event(let event): ingest(event)
        default: break
        }
    }

    public mutating func ingest(_ event: SessionEvent) {
        guard event.t.isFinite, event.data?["auto"] != .bool(true) else { return }
        switch event.type {
        case .pause:
            if pausedSince == nil { pausedSince = event.t }
        case .resume:
            guard let start = pausedSince else { return }
            pausedSince = nil
            manualPauses.append(start..<max(start, event.t))
        default:
            break
        }
    }

    /// Whether the user's manual pause is on.
    public var isPaused: Bool { pausedSince != nil }

    /// Whether `t` is inside a manual pause [pause, resume).
    public func isPaused(at t: Double) -> Bool {
        if let pausedSince, t >= pausedSince { return true }
        return manualPauses.contains { $0.contains(t) }
    }

    /// Whether a manual pause lies between two times.
    func pauseSpans(_ from: Double, _ to: Double) -> Bool {
        if let pausedSince, pausedSince < to { return true }
        return manualPauses.contains { $0.lowerBound < to && $0.upperBound > from }
    }

    public mutating func ingest(_ sample: MotionSample) {
        let values = [
            sample.rotationRate.x, sample.rotationRate.y, sample.rotationRate.z,
            sample.userAcceleration.x / config.accelerationScale,
            sample.userAcceleration.y / config.accelerationScale,
            sample.userAcceleration.z / config.accelerationScale,
            sample.gravity.x, sample.gravity.y, sample.gravity.z,
        ]
        guard sample.t.isFinite, values.allSatisfy(\.isFinite) else { return }
        let index = Int((sample.t / config.binInterval).rounded(.down))
        if let current = binIndex, index < current { return }
        latestTime = max(latestTime ?? sample.t, sample.t)
        // The real time since the previous sample, not the count of empty bins.
        let previousSampleTime = lastSampleTime
        let gap = previousSampleTime.map { sample.t - $0 } ?? 0
        lastSampleTime = max(lastSampleTime ?? sample.t, sample.t)
        if stretchStart == nil { stretchStart = sample.t }
        if let current = binIndex {
            if index > current {
                closeBin(current)
                let missing = index - current - 1
                if gap > config.restartAfterGap {
                    restart(stretchEnd: previousSampleTime ?? sample.t)
                    stretchStart = sample.t
                } else if missing > 0 {
                    pendingGap = (current + 1, missing)
                }
                binIndex = index
            }
        } else {
            binIndex = index
        }
        for channel in values.indices { binSum[channel] += values[channel] }
        binCount += 1
    }

    /// Moves the clock forward without a sample, so the rate blanks when the sensor is quiet.
    public mutating func advance(to t: Double) {
        guard t.isFinite else { return }
        latestTime = max(latestTime ?? t, t)
    }

    /// Ends the motion: closes the last bin, so a cycle that ended in it counts, and decides
    /// the axis if a full window never came, so strokes in a short last stretch count. Call it
    /// once the last sample is in (session detail and the live count both do).
    public mutating func finish() {
        if let index = binIndex, binCount > 0 { closeBin(index) }
        if let lastSampleTime { settlePendingAxis(stretchEnd: lastSampleTime) }
        endStretch()
    }

    public var snapshot: Metrics {
        Metrics(strokeCount: strokeCount, strokeRate: strokeRate, sideSwitches: sides.switches, lastStrokeAt: lastPeak)
    }

    private var strokeRate: Double? {
        guard periods.count >= 2, let lastPeak, let latestTime else { return nil }
        let period = Self.median(periods)
        guard latestTime - lastPeak <= min(longestPeriod, 2.5 * period) + period else { return nil }
        return Self.rate(periods: periods, strokesPerCycle: strokesPerCycle)
    }

    /// The longest interval between cycles that is not a pause, s: `maxCyclePeriod`, or
    /// `pauseCycles` cadences for slower paddling.
    var longestPeriod: Double {
        guard let cadence else { return config.maxCyclePeriod }
        return min(config.longestCyclePeriod, max(config.maxCyclePeriod, config.pauseCycles * cadence))
    }

    /// Bins in the principal-axis window: `axisWindow`, or `axisWindowCycles` cadences
    /// (to the nearest 0.5 s) for slower paddling.
    private var axisBins: Int {
        var seconds = config.axisWindow
        if let cadence {
            let cycles = (config.axisWindowCycles * cadence * 2).rounded() / 2
            seconds = max(seconds, min(config.longestAxisWindow, cycles))
        }
        return Int((seconds / config.binInterval).rounded())
    }

    /// The most bins the window ever holds.
    private var windowCapacity: Int { window.capacity }

    /// Strokes per minute from recent cycle periods: the mean period, leaving out periods
    /// far from the median (a missed or split cycle). The mean of consecutive periods
    /// cancels most of the timing error of the individual peaks.
    static func rate(periods: [Double], strokesPerCycle: Int) -> Double? {
        guard !periods.isEmpty else { return nil }
        let median = median(periods)
        let typical = periods.filter { $0 >= 0.6 * median && $0 <= 1.6 * median }
        let mean = typical.reduce(0, +) / Double(typical.count)
        return mean > 0 ? 60 * Double(strokesPerCycle) / mean : nil
    }

    // MARK: - Pipeline

    private mutating func closeBin(_ index: Int) {
        guard binCount > 0 else { return }
        let mean = binSum.map { $0 / Double(binCount) }
        binSum = [Double](repeating: 0, count: binSum.count)
        binCount = 0
        if let gap = pendingGap, let before = lastBin {
            for offset in 0..<gap.count {
                let fraction = Double(offset + 1) / Double(gap.count + 1)
                let filled = zip(before, mean).map { $0 + ($1 - $0) * fraction }
                process(filled, at: (Double(gap.firstIndex + offset) + 0.5) * config.binInterval)
            }
        }
        pendingGap = nil
        lastBin = mean
        process(mean, at: (Double(index) + 0.5) * config.binInterval)
    }

    private mutating func restart(stretchEnd: Double) {
        // Strokes in a stretch shorter than the axis window still count.
        settlePendingAxis(stretchEnd: stretchEnd)
        endStretch()
        restarts += 1
        resetFilters()
        window.removeAll()
        restartCadence()
        heldBins = nil
        binsSinceAxis = 0
        inLobe = false
        previous = nil
        meanSquare = 0
        lastBin = nil
        pendingGap = nil
        lastProjected = nil
        // The watch may sit differently after a gap: find the axis afresh from the new
        // window (and run detection over it once it exists).
        axis = nil
        quiet = false
        resting = false
        signReference = nil
        resetMoments()
        weakerThanMomentsSince = nil
        // A gap is a pause: the next cycle's period does not count.
        lastPeak = nil
        lastLobeStart = nil
        signDecisions.removeAll()
        periods.removeAll()
        stretchCycles = 0
        gravitySum = .zero
        gravityCount = 0
    }

    /// The samples end here (the end of the recording, or a sensor gap), not the motion. A
    /// lobe that swung below the hysteresis level and is waiting for the cycle's other half
    /// or the next lobe counts when it is the stretch's first, or when it comes where the
    /// cycles before it put the next one (`stretchEndPeriods` of their median period after
    /// the last); a lobe still above that level (its peak may be still to come) counts only
    /// when it is the stretch's first. Otherwise, a second lobe without a rhythm (the other
    /// end of a single cycle between rests, cut where the samples end) or a lobe inside a
    /// cycle (a J-stroke's pry), it does not.
    private mutating func endStretch() {
        if inLobe {
            inLobe = false
            if stretchCycles == 0 { cycleEnded(endLobe()) }
        }
        guard let pending = pendingLobe else { return }
        var continuesRhythm = false
        if let lastPeak, !periods.isEmpty {
            continuesRhythm = config.stretchEndPeriods.contains((pending.peak - lastPeak) / Self.median(periods))
        }
        if stretchCycles == 0 || continuesRhythm {
            confirmPendingLobe()
        } else {
            dropPendingLobe()
        }
    }

    private mutating func resetFilters() {
        let rate = 1 / config.binInterval
        highPass = lowCuts.flatMap { cut in (0..<6).map { _ in Biquad.highPass(cutoff: cut, sampleRate: rate) } }
        lowPass = lowCuts.flatMap { _ in (0..<6).map { _ in Biquad.lowPass(cutoff: config.highCut, sampleRate: rate) } }
        filtersPrimed = false
    }

    private mutating func resetMoments() {
        secondMoments = [Double](repeating: 0, count: Moments.pairs.count * lowCuts.count)
        thirdMoments = [Double](repeating: 0, count: Moments.triples.count * lowCuts.count)
        momentBins = 0
    }

    private mutating func process(_ bin: [Double], at t: Double) {
        if !filtersPrimed {
            for index in highPass.indices {
                highPass[index].prime(bin[index % 6])
                lowPass[index].prime(0)
            }
            filtersPrimed = true
        }
        highPass.withUnsafeMutableBufferPointer { highPass in
            lowPass.withUnsafeMutableBufferPointer { lowPass in
                bands.withUnsafeMutableBufferPointer { bands in
                    for index in 0..<bands.count {
                        bands[index] = lowPass[index].step(highPass[index].step(bin[index % 6]))
                    }
                }
            }
        }
        gravitySum.x += bin[6]
        gravitySum.y += bin[7]
        gravitySum.z += bin[8]
        gravityCount += 1
        processedBins += 1
        accumulateMoments()
        trackCadence(at: t)

        windowEnd = t
        window.append(bands)
        binsSinceAxis += 1
        if let held = heldBins { heldBins = held + 1 }
        let hadAxis = axis != nil
        // The first axis waits for a full window: a second of settling filters does not show
        // the movement reliably. Without an axis (at the start, or after a quiet window) every
        // bin may bring one.
        if window.count >= axisBins,
            !hadAxis || Double(binsSinceAxis) * config.binInterval >= config.axisUpdateInterval
        {
            if !hadAxis, waitsForCadence, let fit = principalComponent(),
                fit.variance.squareRoot() >= config.quietAxisRMS
            {
                // At the start the first axis also waits for the cadence, up to a full
                // window buffer, so a slow stroke is not split on the usual band before the
                // cadence moves the band. Detection then runs over every bin it waited for.
                if heldBins == nil { heldBins = 0 }
            } else {
                heldBinsAtAxis = hadAxis ? 0 : (heldBins ?? 0)
                heldBins = nil
                updateAxis(at: t)
            }
            binsSinceAxis = 0
        }
        guard let axis else { return }
        if hadAxis {
            project(Array(bands[(band * 6)..<(band * 6 + 6)]), on: axis, at: t)
        } else {
            replayWindow(on: axis, held: heldBinsAtAxis)
            heldBinsAtAxis = 0
        }
    }

    /// Whether the first axis since the start still waits for the cadence: none yet, nothing
    /// detected since the start or the last gap, and room in the window buffer.
    private var waitsForCadence: Bool {
        cadence == nil && lastProjected == nil && window.count < windowCapacity
    }

    // MARK: - Cadence

    /// Adds a bin of the lowest band to the running autocorrelation, and re-estimates the
    /// cadence every `cadenceUpdateInterval`. The sum over the six channels does not depend
    /// on the axis, its sign or the watch's orientation.
    private mutating func trackCadence(at t: Double) {
        let lowest = bands.count - 6
        for channel in 0..<6 { cadencePair[channel] += bands[lowest + channel] }
        cadencePairBins += 1
        // Pairs of bins by their index on the clock, so every sample rate pairs the same bins.
        let index = Int((t / config.binInterval).rounded(.down))
        guard index % Self.cadenceBins == Self.cadenceBins - 1 else { return }
        let x = cadencePair.map { $0 / Double(cadencePairBins) }
        cadencePair = [Double](repeating: 0, count: 6)
        cadencePairBins = 0
        let lags = correlationWeights.count - 1
        cadenceHistory.append(x)
        if correlation.count < lags + 1 {
            correlation = [Double](repeating: 0, count: lags + 1)
            correlationEnergy = [Double](repeating: 0, count: lags + 1)
            correlationCounts = [Int](repeating: 0, count: lags + 1)
        }
        let newest = cadenceHistory.count - 1
        let reach = min(lags, newest)
        let history = cadenceHistory
        var energy = 0.0
        for channel in 0..<6 { energy += x[channel] * x[channel] }
        history.withRows { rows in
            correlation.withUnsafeMutableBufferPointer { correlation in
                correlationEnergy.withUnsafeMutableBufferPointer { correlationEnergy in
                    correlationCounts.withUnsafeMutableBufferPointer { counts in
                        correlationWeights.withUnsafeBufferPointer { weights in
                            for lag in 0...reach {
                                let y = history.offset(ofRow: newest - lag)
                                var dot = 0.0
                                for channel in 0..<6 { dot += x[channel] * rows[y + channel] }
                                // Evenly over a lag's first products, so it is not undercounted
                                // while the history fills.
                                counts[lag] += 1
                                let weight = max(1 / Double(counts[lag]), weights[lag])
                                correlation[lag] += weight * (dot - correlation[lag])
                                correlationEnergy[lag] += weight * (energy - correlationEnergy[lag])
                            }
                        }
                    }
                }
            }
        }
        binsSinceCadence += Self.cadenceBins
        if Double(binsSinceCadence) * config.binInterval >= config.cadenceUpdateInterval {
            binsSinceCadence = 0
            // A lag needs a second of products before it counts.
            let step = Double(Self.cadenceBins) * config.binInterval
            let reliable = correlationCounts.lastIndex { Double($0) * step >= 1 } ?? 0
            if resting {
                lastCadenceEstimate = nil
            } else {
                estimateCadence(lags: min(lags, reliable))
            }
        }
    }

    /// Bins averaged into each step of the cadence's autocorrelation (by their index on the
    /// clock, so every sample rate pairs the same bins).
    private static let cadenceBins = 2

    /// The first autocorrelation peak at least `cadencePeakShare` of the highest one, when
    /// the highest correlates at least `cadenceMinimumCorrelation`; then the band follows.
    private mutating func estimateCadence(lags: Int) {
        let estimate = cadenceEstimate(lags: lags)
        defer { lastCadenceEstimate = estimate }
        guard let estimate else { return }
        if let cadence, abs(estimate - cadence) > config.cadenceChange * cadence {
            guard let last = lastCadenceEstimate, abs(estimate - last) <= config.cadenceChange * last else { return }
            // A change of pace: periods of the old pace would hold the rate there (until
            // half of the recent ones were new) and are left out of it.
            periods.removeAll { $0 < 0.6 * estimate || $0 > 1.6 * estimate }
        }
        cadence = estimate
        selectBand(for: estimate)
    }

    /// The cadence the autocorrelation shows now, if any.
    private func cadenceEstimate(lags: Int) -> Double? {
        let step = Double(Self.cadenceBins) * config.binInterval
        let first = max(1, Int((config.cadenceShortestPeriod / step).rounded(.down)))
        guard lags - 1 > first else { return nil }
        let r = zip(correlation, correlationEnergy).map { $1 > 1e-9 ? $0 / $1 : 0 }
        var peaks: [Int] = []
        for lag in first..<lags where r[lag] > r[lag - 1] && r[lag] >= r[lag + 1] { peaks.append(lag) }
        guard let highest = peaks.map({ r[$0] }).max(), highest >= config.cadenceMinimumCorrelation,
            let lag = peaks.first(where: { r[$0] >= config.cadencePeakShare * highest })
        else { return nil }
        var offset = 0.0
        let curvature = r[lag - 1] - 2 * r[lag] + r[lag + 1]
        if curvature < 0 { offset = max(-0.5, min(0.5, 0.5 * (r[lag - 1] - r[lag + 1]) / curvature)) }
        let period = (Double(lag) + offset) * step
        // Not before the lags reach a cycle twice as long (or the longest looked for): early
        // on, half of a slow cycle is the only peak there is.
        guard Double(lags) * step >= min(2.2 * period, config.cadenceLongestPeriod) else { return nil }
        return period
    }

    /// The highest low edge at most `lowCutPerCycle` / `period`, changing only past the
    /// hysteresis.
    private mutating func selectBand(for period: Double) {
        let margin = 1 + config.lowCutHysteresis
        let wanted = config.lowCutPerCycle / period
        if lowCuts[band] > wanted * margin {
            band = lowCuts.firstIndex { $0 <= wanted } ?? lowCuts.count - 1
        } else if band > 0, lowCuts[band - 1] <= wanted / margin {
            band = lowCuts.firstIndex { $0 <= wanted / margin } ?? band
        }
    }

    /// A new axis after none (the start, a restart or a quiet window): run detection over the
    /// window's bins that were waiting for it, oldest first, so the first stroke still counts.
    private mutating func replayWindow(on axis: [Double], held: Int = 0) {
        let count = min(window.count, axisBins + held)
        let first = window.count - count
        // After a quiet window, not at the start or after a gap (where nothing was detected
        // yet): there the first replayed bin would otherwise count as the one before.
        var resumed = lastProjected == nil
        for offset in 0..<count {
            let t = windowEnd - Double(count - 1 - offset) * config.binInterval
            // Bins already run through detection on the axis before the quiet window.
            if let lastProjected, t < lastProjected + config.binInterval / 2 { continue }
            if !resumed {
                // After a quiet window detection starts afresh, and an interval across the
                // quiet stretch is not a period: the axis and its sign are new.
                resumed = true
                inLobe = false
                previous = nil
                meanSquare = 0
                decideSign(at: t)
            }
            project(window.row(first + offset, from: band * 6, count: 6), on: axis, at: t)
        }
    }

    /// A restart or the end before the first full window: decide the axis from the bins there
    /// are, when the samples since the start or the restart span at least
    /// `minimumAxisWindow`, and detect over them.
    private mutating func settlePendingAxis(stretchEnd: Double) {
        guard axis == nil, window.count >= 2, let stretchStart,
            stretchEnd - stretchStart >= config.minimumAxisWindow
        else { return }
        let held = heldBins ?? 0
        heldBins = nil
        updateAxis(at: windowEnd)
        binsSinceAxis = 0
        if let axis { replayWindow(on: axis, held: held) }
    }

    /// Adds the filtered bin (every band) to the running moments behind the axis's sign.
    private mutating func accumulateMoments() {
        momentBins += 1
        let settled = min(1, config.binInterval / config.polarityTimeConstant)
        let weight = max(1 / Double(momentBins), settled)
        let bandCount = lowCuts.count
        let pairs = Moments.pairs
        let triples = Moments.triples
        bands.withUnsafeBufferPointer { x in
            secondMoments.withUnsafeMutableBufferPointer { second in
                thirdMoments.withUnsafeMutableBufferPointer { third in
                    for band in 0..<bandCount {
                        let base = band * 6
                        var entry = band * pairs.count
                        for (i, j) in pairs {
                            second[entry] += weight * (x[base + i] * x[base + j] - second[entry])
                            entry += 1
                        }
                        entry = band * triples.count
                        for (i, j, k) in triples {
                            third[entry] += weight * (x[base + i] * x[base + j] * x[base + k] - third[entry])
                            entry += 1
                        }
                    }
                }
            }
        }
    }

    /// Skewness of the projection on `vector` over the running moments.
    private func skewness(along vector: [Double]) -> Double {
        var m2 = 0.0
        var m3 = 0.0
        let pairs = Moments.pairs
        let triples = Moments.triples
        for (entry, (i, j)) in pairs.enumerated() {
            m2 += Moments.pairCounts[entry] * secondMoments[band * pairs.count + entry] * vector[i] * vector[j]
        }
        for (entry, (i, j, k)) in triples.enumerated() {
            m3 += Moments.tripleCounts[entry] * thirdMoments[band * triples.count + entry] * vector[i] * vector[j]
                * vector[k]
        }
        guard m2 > 0 else { return 0 }
        return m3 / (m2 * m2.squareRoot())
    }

    private mutating func project(_ filtered: [Double], on axis: [Double], at t: Double) {
        var x = 0.0
        for channel in 0..<6 { x += axis[channel] * filtered[channel] }
        meanSquare += (config.binInterval / config.rmsTimeConstant) * (x * x - meanSquare)
        lastProjected = t
        detect(x, at: t)
    }

    /// The level a lobe must rise above to start a cycle.
    private var threshold: Double { max(config.thresholdFloor, config.thresholdFactor * meanSquare.squareRoot()) }

    private mutating func detect(_ x: Double, at t: Double) {
        defer { previous = (previous?.old ?? x, x) }
        if inLobe {
            if x > lobePeak.value {
                lobePeak = (t, x)
                peakIsPrevious = true
            } else if peakIsPrevious, let previous {
                peakIsPrevious = false
                // The bin before was the top: fit a parabola through it and its neighbours.
                let curvature = previous.older - 2 * previous.old + x
                if curvature < 0 {
                    let offset = 0.5 * (previous.older - x) / curvature
                    lobePeak.t += max(-0.5, min(0.5, offset)) * config.binInterval
                }
            }
            if x < -config.hysteresisFactor * threshold {
                inLobe = false
                let lobe = endLobe()
                if x < -config.swingShare * lobe.height {
                    cycleEnded(lobe)
                } else {
                    pendingLobe = lobe
                }
            }
        } else if let pending = pendingLobe, x < -config.swingShare * pending.height {
            // The cycle's other half.
            pendingLobe = nil
            cycleEnded(pending)
        } else if x > threshold {
            // The next lobe: the one before it was a stroke, however small its other half.
            confirmPendingLobe()
            inLobe = true
            lobeStart = t
            lobePeak = (t, x)
            peakIsPrevious = true
        }
    }

    /// A lobe whose swing ended it: its peak, height and start, and the wrist's gravity since
    /// the cycle before (which starts afresh for the next one).
    private struct EndedLobe {
        var peak: Double
        var height: Double
        var start: Double
        var gravitySum: Vector3
        var gravityCount: Int
    }

    private mutating func endLobe() -> EndedLobe {
        defer {
            gravitySum = .zero
            gravityCount = 0
        }
        return EndedLobe(
            peak: lobePeak.t, height: lobePeak.value, start: lobeStart, gravitySum: gravitySum,
            gravityCount: gravityCount)
    }

    /// The pending lobe is a cycle (the next lobe started, or the stretch ended).
    private mutating func confirmPendingLobe() {
        guard let pending = pendingLobe else { return }
        pendingLobe = nil
        cycleEnded(pending)
    }

    /// The pending lobe is not a cycle: its gravity goes to the next one.
    private mutating func dropPendingLobe() {
        guard let pending = pendingLobe else { return }
        pendingLobe = nil
        gravitySum = Vector3(
            x: gravitySum.x + pending.gravitySum.x, y: gravitySum.y + pending.gravitySum.y,
            z: gravitySum.z + pending.gravitySum.z)
        gravityCount += pending.gravityCount
    }

    private mutating func cycleEnded(_ lobe: EndedLobe) {
        let peak = lobe.peak
        if isPaused(at: peak) {
            // Paddled during a manual pause: not counted, and not a period either side.
            return
        }
        // The recent periods, or the cadence (or its latest estimate, before a change is
        // confirmed) when shorter: after a change to faster paddling the cadence follows
        // within seconds, while periods only change as cycles count, and a gap from the
        // slower periods would merge the faster cycles.
        var typical = periods.isEmpty ? nil : Self.median(periods)
        if let median = typical {
            typical = [median, cadence, lastCadenceEstimate].compactMap { $0 }.min()
        }
        let minimumGap = max(config.minCycleGap, config.minGapFraction * (typical ?? 0))
        // A smaller lobe inside the cycle the cadence shows now (a J-stroke's pry, a wobble in
        // the recovery). The autocorrelation does not depend on which lobes counted, so once
        // one such lobe has counted, the short periods it made cannot keep the next one in.
        // Only smaller lobes: after a change to faster paddling the estimate can read the
        // old, slower cycle for a few seconds, and the faster strokes are not smaller.
        var insideCycle = false
        if let estimate = lastCadenceEstimate, let lastPeak {
            insideCycle =
                lobe.height < config.innerLobeShare * lastCycleHeight
                && peak - lastPeak < config.minGapFraction * estimate
        }
        if let lastPeak, peak - lastPeak < minimumGap || insideCycle {
            // Part of the previous cycle: a harmonic, or a wobble at the catch. Its gravity
            // goes to the next cycle.
            gravitySum = Vector3(
                x: gravitySum.x + lobe.gravitySum.x, y: gravitySum.y + lobe.gravitySum.y,
                z: gravitySum.z + lobe.gravitySum.z)
            gravityCount += lobe.gravityCount
            return
        }
        var period: Double?
        if let lastPeak {
            let interval = peak - lastPeak
            // From the start of the last cycle's lobe (that bin included), not its peak: a
            // lobe that rose at or after a decision's bin but peaked after it may be the
            // jump the new sign made, not a stroke on either lobe.
            let from = min(lastPeak, lastLobeStart ?? lastPeak)
            let spansSignDecision = signDecisions.contains { from <= $0 && $0 <= peak }
            if interval > longestPeriod || pauseSpans(lastPeak, peak) {
                periods.removeAll()
            } else if !spansSignDecision {
                period = interval
                periods.append(interval)
                if periods.count > config.rateCycles { periods.removeFirst(periods.count - config.rateCycles) }
            }
        }
        lastPeak = peak
        lastCycleHeight = lobe.height
        stretchCycles += 1
        lastLobeStart = lobe.start
        signDecisions.removeAll { $0 < min(peak, lobe.start) }
        strokeCount += strokesPerCycle
        if lobe.gravityCount > 0 {
            let count = Double(lobe.gravityCount)
            cycleGravity = Vector3(
                x: lobe.gravitySum.x / count, y: lobe.gravitySum.y / count, z: lobe.gravitySum.z / count)
        }
        if recordsCycles {
            cycles.append(Cycle(t: peak, period: period, side: tracksSide ? sides.side : nil, peak: lobe.height))
        }
        if tracksSide {
            // A confirmed switch moves the cycles that started it to the new side.
            let moved = sides.add(Self.normalized(cycleGravity), tag: recordsCycles ? cycles.count - 1 : nil)
            for index in moved { cycles[index].side = sides.side }
        }
    }

    /// The window's principal axis in the band in use and the variance along it; nil when
    /// the window holds too little movement to define one.
    private func principalComponent(in band: Int? = nil, seconds: Double? = nil) -> (
        vector: [Double], variance: Double, trace: Double
    )? {
        let bins = seconds.map { Int(($0 / config.binInterval).rounded()) } ?? axisBins
        let rowCount = min(window.count, bins)
        guard rowCount > 0 else { return nil }
        let count = Double(rowCount)
        let first = (band ?? self.band) * 6
        var mean = [Double](repeating: 0, count: 6)
        var covariance = [[Double]](repeating: [Double](repeating: 0, count: 6), count: 6)
        let window = window
        window.withRows { rows in
            let rowOffsets = (window.count - rowCount)..<window.count
            for index in rowOffsets {
                let row = window.offset(ofRow: index) + first
                for channel in 0..<6 { mean[channel] += rows[row + channel] / count }
            }
            for index in rowOffsets {
                let row = window.offset(ofRow: index) + first
                for i in 0..<6 {
                    let di = rows[row + i] - mean[i]
                    for j in i..<6 { covariance[i][j] += di * (rows[row + j] - mean[j]) }
                }
            }
        }
        var trace = 0.0
        for i in 0..<6 {
            for j in i..<6 {
                covariance[i][j] /= count
                covariance[j][i] = covariance[i][j]
            }
            trace += covariance[i][i]
        }
        guard trace > 1e-9, let vector = Self.principalAxis(of: covariance) else { return nil }
        var variance = 0.0
        for i in 0..<6 { for j in 0..<6 { variance += vector[i] * covariance[i][j] * vector[j] } }
        return (vector, variance, trace)
    }

    private mutating func updateAxis(at t: Double) {
        // Too little movement to define an axis: keep the last one.
        guard let fit = principalComponent() else { return }
        var vector = fit.vector
        if fit.variance.squareRoot() < config.quietAxisRMS {
            // Nothing in the window a cycle could come from: its axis would follow noise, and
            // the first stroke after a rest would be projected on it, differently at each
            // sample rate. No axis until movement returns; then one is fitted to that movement
            // and detection runs over the window's bins.
            if axis != nil {
                quietWindows += 1
                // The signal has come to rest: a lobe still waiting for its swing below the
                // hysteresis level ends here, as noise would have ended it, so whether it
                // counts does not depend on how noisy the rest is. A lobe that would still
                // need the cycle's other half (`swingShare` of its height, deeper than that
                // level), or that swung below that level and is still waiting for it, does
                // not count: the motion stopped after it. Neither depends on the noise.
                if inLobe {
                    inLobe = false
                    let lobe = endLobe()
                    if config.swingShare * lobe.height <= config.hysteresisFactor * threshold {
                        cycleEnded(lobe)
                    } else {
                        pendingLobe = lobe
                    }
                }
                dropPendingLobe()
                stretchCycles = 0
            }
            axis = nil
            weakerThanMomentsSince = nil
            if !quiet {
                // The window has gone quiet: the autocorrelation starts afresh, as after a
                // gap. Kept, the bout before it lasted longest at the longest lags, and the
                // next bout started on one of them (8 s for a 2 s cycle).
                quiet = true
                restartCadence()
            }
            // A rest, with no cadence read, when the lowest band is quiet too over the longest
            // cycle looked for: rocking at rest could set it. Not when only the current band
            // is quiet: a gentle slow stroke can be quiet on a band picked for a faster
            // cadence, and the cadence that moves the band down has to be found.
            let lowest = principalComponent(in: lowCuts.count - 1, seconds: config.cadenceLongestPeriod)
            resting = !(lowest.map { $0.variance.squareRoot() >= config.quietAxisRMS } ?? false)
            return
        }
        // The eigenvector's sign is arbitrary, and it decides which lobe of the wrist cycle
        // is its peak: the other lobe is a few hundred ms away. Carrying the first sign along
        // made that choice depend on where the recording started, the sample rate and the
        // bin phase. The sign follows the signal instead: the projection's long-run skewness,
        // over the running moments (so it depends on the axis and the motion, not on the
        // steps the estimates took to get there), is positive.
        let restartsMoments = isWeakerThanMoments(fit.trace, at: t)
        if restartsMoments { restartMoments() }
        var skew = skewness(along: vector)
        let alignment = signReference.map { zip($0, vector).reduce(0) { $0 + $1.0 * $1.1 } } ?? 0
        if restartsMoments {
            // The moments now describe the movement in the window only: their skewness decides
            // the sign, as for a first axis.
            if skew < 0 { vector = vector.map { -$0 } }
            momentRestarts += 1
            decideSign(at: t)
            signReference = vector
        } else if abs(alignment) >= config.axisTurnCosine {
            // Near the axis whose sign was last decided: keep that sign while the skewness
            // does not clearly disagree.
            if alignment < 0 {
                vector = vector.map { -$0 }
                skew = -skew
            }
            if skew < -config.polarityDeadBand {
                vector = vector.map { -$0 }
                polarityFlips += 1
                decideSign(at: t)
                signReference = vector
            }
        } else {
            // A first axis, or one that has turned away from the last decision: the sign of
            // its skewness. A turned axis may move the peak to the other lobe.
            if skew < 0 { vector = vector.map { -$0 } }
            if signReference != nil {
                axisTurns += 1
                decideSign(at: t)
            }
            signReference = vector
        }
        axis = vector
        quiet = false
        resting = false
    }

    /// Whether the window (`trace`: its total variance in the band in use) has been weaker
    /// than the moments by more than `momentRestartRatio` for a whole axis window.
    private mutating func isWeakerThanMoments(_ trace: Double, at t: Double) -> Bool {
        var momentTrace = 0.0
        for (entry, (i, j)) in Moments.pairs.enumerated() where i == j {
            momentTrace += secondMoments[band * Moments.pairs.count + entry]
        }
        let ratio = config.momentRestartRatio
        guard trace * ratio * ratio < momentTrace else {
            weakerThanMomentsSince = nil
            return false
        }
        guard let since = weakerThanMomentsSince else {
            weakerThanMomentsSince = t
            return false
        }
        guard t - since >= Double(axisBins) * config.binInterval - config.binInterval / 2 else { return false }
        weakerThanMomentsSince = nil
        return true
    }

    /// The moments of the axis window's bins only, evenly, as after a start.
    private mutating func restartMoments() {
        resetMoments()
        let rowCount = min(window.count, axisBins)
        guard rowCount > 0 else { return }
        let pairs = Moments.pairs
        let triples = Moments.triples
        let window = window
        let bandCount = lowCuts.count
        window.withRows { rows in
            for index in (window.count - rowCount)..<window.count {
                let row = window.offset(ofRow: index)
                momentBins += 1
                let weight = 1 / Double(momentBins)
                for band in 0..<bandCount {
                    let base = row + band * 6
                    var entry = band * pairs.count
                    for (i, j) in pairs {
                        secondMoments[entry] += weight * (rows[base + i] * rows[base + j] - secondMoments[entry])
                        entry += 1
                    }
                    entry = band * triples.count
                    for (i, j, k) in triples {
                        thirdMoments[entry] +=
                            weight * (rows[base + i] * rows[base + j] * rows[base + k] - thirdMoments[entry])
                        entry += 1
                    }
                }
            }
        }
    }

    /// Clears the autocorrelation; the cadence stays until a new one is found.
    private mutating func restartCadence() {
        cadenceHistory.removeAll()
        cadencePair = [Double](repeating: 0, count: 6)
        cadencePairBins = 0
        correlation.removeAll(keepingCapacity: true)
        correlationEnergy.removeAll(keepingCapacity: true)
        correlationCounts.removeAll(keepingCapacity: true)
        binsSinceCadence = 0
        lastCadenceEstimate = nil
    }

    /// The sign was decided at `t`: the peak may be on the other lobe after it.
    private mutating func decideSign(at t: Double) {
        // A period is at most `longestCyclePeriod`, and a peak found now is at most the
        // longest window before `t`: older decisions cannot fall inside one, so the list stays
        // short while no strokes end it.
        let oldest = t - max(config.axisWindow, config.longestAxisWindow)
            - max(config.maxCyclePeriod, config.longestCyclePeriod)
        signDecisions.removeAll { $0 < oldest }
        signDecisions.append(t)
        if recordsCycles { signDecisionLog.append(t) }
    }

    // MARK: - Helpers

    /// The unit eigenvector of a symmetric matrix with the largest eigenvalue, by the cyclic
    /// Jacobi method: robust whatever the matrix, unlike power iteration, which stalls when
    /// its seed is orthogonal to the answer. Nil for a non-finite matrix.
    static func principalAxis(of matrix: [[Double]]) -> [Double]? {
        let n = matrix.count
        guard n > 0, matrix.allSatisfy({ $0.count == n && $0.allSatisfy(\.isFinite) }) else { return nil }
        var a = matrix
        var v = (0..<n).map { i in (0..<n).map { j in i == j ? 1.0 : 0.0 } }
        for _ in 0..<50 {
            var off = 0.0
            for i in 0..<n { for j in (i + 1)..<n { off += a[i][j] * a[i][j] } }
            if off < 1e-22 { break }
            for p in 0..<n {
                for q in (p + 1)..<n where abs(a[p][q]) > 1e-300 {
                    let theta = (a[q][q] - a[p][p]) / (2 * a[p][q])
                    let t = (theta >= 0 ? 1.0 : -1.0) / (abs(theta) + (theta * theta + 1).squareRoot())
                    let c = 1 / (t * t + 1).squareRoot()
                    let s = t * c
                    for k in 0..<n {
                        let akp = a[k][p]
                        let akq = a[k][q]
                        a[k][p] = c * akp - s * akq
                        a[k][q] = s * akp + c * akq
                    }
                    for k in 0..<n {
                        let apk = a[p][k]
                        let aqk = a[q][k]
                        a[p][k] = c * apk - s * aqk
                        a[q][k] = s * apk + c * aqk
                    }
                    for k in 0..<n {
                        let vkp = v[k][p]
                        let vkq = v[k][q]
                        v[k][p] = c * vkp - s * vkq
                        v[k][q] = s * vkp + c * vkq
                    }
                }
            }
        }
        let largest = (0..<n).max { a[$0][$0] < a[$1][$1] } ?? 0
        let vector = (0..<n).map { v[$0][largest] }
        let norm = vector.reduce(0) { $0 + $1 * $1 }.squareRoot()
        guard norm > 0, norm.isFinite else { return nil }
        return vector.map { $0 / norm }
    }

    static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        let middle = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
    }

    static func normalized(_ v: Vector3) -> Vector3? {
        let length = (v.x * v.x + v.y * v.y + v.z * v.z).squareRoot()
        guard length > 1e-9, length.isFinite else { return nil }
        return Vector3(x: v.x / length, y: v.y / length, z: v.z / length)
    }

    /// Angle between two unit vectors, degrees.
    static func angle(_ a: Vector3, _ b: Vector3) -> Double {
        let dot = min(1, max(-1, a.x * b.x + a.y * b.y + a.z * b.z))
        return acos(dot) * 180 / .pi
    }
}

/// The distinct entries of the symmetric second (6 × 6) and third (6 × 6 × 6) moment
/// tensors of six channels, and how many entries of the full tensor each stands for.
enum Moments {
    static let pairs: [(Int, Int)] = (0..<6).flatMap { i in (i..<6).map { (i, $0) } }
    static let triples: [(Int, Int, Int)] = (0..<6).flatMap { i in
        (i..<6).flatMap { j in (j..<6).map { (i, j, $0) } }
    }
    static let pairCounts: [Double] = pairs.map { $0.0 == $0.1 ? 1 : 2 }
    static let tripleCounts: [Double] = triples.map { i, j, k in
        i == j && j == k ? 1 : (i == j || j == k || i == k ? 3 : 6)
    }
}

/// The last `capacity` rows of `width` values, in one flat array.
struct BinRing: Sendable {
    let width: Int
    let capacity: Int
    private var storage: [Double]
    /// The oldest row's index in `storage`, in rows.
    private var start = 0
    private(set) var count = 0

    init(width: Int, capacity: Int) {
        self.width = width
        self.capacity = max(1, capacity)
        storage = [Double](repeating: 0, count: width * self.capacity)
    }

    /// Adds a row, dropping the oldest when full.
    mutating func append<C: Collection>(_ row: C) where C.Element == Double {
        let slot = count < capacity ? (start + count) % capacity : start
        if count < capacity { count += 1 } else { start = (start + 1) % capacity }
        var index = slot * width
        for value in row.prefix(width) {
            storage[index] = value
            index += 1
        }
    }

    mutating func removeAll() {
        start = 0
        count = 0
    }

    /// Where row `index` (0 = the oldest) starts in the storage that `withRows` passes.
    func offset(ofRow index: Int) -> Int { ((start + index) % capacity) * width }

    func withRows<R>(_ body: (UnsafeBufferPointer<Double>) -> R) -> R { storage.withUnsafeBufferPointer(body) }

    /// `count` values of row `index` (0 = the oldest) from `from`.
    func row(_ index: Int, from: Int, count: Int) -> [Double] {
        let base = offset(ofRow: index) + from
        return Array(storage[base..<(base + count)])
    }
}

/// A second-order IIR section (RBJ cookbook, Butterworth Q), direct form II transposed.
struct Biquad: Sendable, Hashable {
    var b0: Double, b1: Double, b2: Double, a1: Double, a2: Double
    var z1 = 0.0, z2 = 0.0
    /// Gain at 0 Hz, used to start the filter in its steady state.
    var dcGain: Double { (b0 + b1 + b2) / (1 + a1 + a2) }

    static func lowPass(cutoff: Double, sampleRate: Double) -> Biquad {
        let (cosine, alpha) = parameters(cutoff: cutoff, sampleRate: sampleRate)
        let a0 = 1 + alpha
        return Biquad(
            b0: (1 - cosine) / 2 / a0, b1: (1 - cosine) / a0, b2: (1 - cosine) / 2 / a0,
            a1: -2 * cosine / a0, a2: (1 - alpha) / a0)
    }

    static func highPass(cutoff: Double, sampleRate: Double) -> Biquad {
        let (cosine, alpha) = parameters(cutoff: cutoff, sampleRate: sampleRate)
        let a0 = 1 + alpha
        return Biquad(
            b0: (1 + cosine) / 2 / a0, b1: -(1 + cosine) / a0, b2: (1 + cosine) / 2 / a0,
            a1: -2 * cosine / a0, a2: (1 - alpha) / a0)
    }

    private static func parameters(cutoff: Double, sampleRate: Double) -> (cosine: Double, alpha: Double) {
        let omega = 2 * Double.pi * cutoff / sampleRate
        return (cos(omega), sin(omega) / (2 * 0.5.squareRoot()))
    }

    /// Sets the state as if `x` had been the input forever.
    mutating func prime(_ x: Double) {
        let y = dcGain * x
        z2 = b2 * x - a2 * y
        z1 = b1 * x - a1 * y + z2
    }

    mutating func step(_ x: Double) -> Double {
        let y = b0 * x + z1
        z1 = b1 * x - a1 * y + z2
        z2 = b2 * x - a2 * y
        return y
    }
}
