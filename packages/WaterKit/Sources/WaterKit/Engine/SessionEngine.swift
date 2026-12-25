import Foundation

/// A causal analyzer that runs on the device during a session (docs/PLAN.md §4.3).
/// Samples arrive in time order per stream; `snapshot` is cheap to read after each one.
public protocol LiveAnalyzer: Sendable {
    associatedtype Metrics: Sendable
    mutating func ingest(_ sample: Sample)
    var snapshot: Metrics { get }
}

/// One lap of a session. Times are seconds since the session start; distances in meters.
public struct Lap: Sendable, Hashable, Codable {
    /// 1-based.
    public var index: Int
    public var start: Double
    public var end: Double
    public var movingTime: Double
    public var distance: Double
    /// True when the lap was closed by the distance auto-lap rather than by the user.
    public var isAuto: Bool

    public var duration: Double { end - start }
    /// Distance over moving time, m/s; nil before any moving time.
    public var averageSpeed: Double? { movingTime > 0 ? distance / movingTime : nil }
}

/// Sport-independent live metrics. All values SI; convert only for display.
public struct LiveMetrics: Sendable, Hashable {
    public enum PauseState: String, Sendable, Hashable, Codable {
        case moving, autoPaused, manuallyPaused
    }

    /// Time since the session start to the latest sample, s.
    public var elapsed: Double
    /// Time not paused, s. See docs/metrics.md, "Moving time".
    public var movingTime: Double
    /// Distance while not paused, m.
    public var distance: Double
    /// Moving time spent under way: intervals whose Doppler speed is at least
    /// `SessionEngine.underWaySpeed`, s. Motorboating reports it as engine time.
    public var underWayTime: Double = 0
    /// Moving time made of intervals with no trusted Doppler speed at either end, s: neither
    /// under way nor idle as far as the engine can tell. Part of `movingTime`, never of
    /// `underWayTime`.
    public var noSpeedTime: Double = 0
    /// Mean Doppler speed over the last few seconds, m/s.
    public var speed: Double?
    /// Distance over moving time, m/s.
    public var averageSpeed: Double?
    /// Best time-weighted mean Doppler speeds over 2 s and 10 s windows ending at a fix, m/s.
    public var maxSpeed2s: Double? {
        didSet {
            if maxSpeed2s != oldValue { maxSpeed2sRange = nil }
        }
    }
    public var maxSpeed10s: Double? {
        didSet {
            if maxSpeed10s != oldValue { maxSpeed10sRange = nil }
        }
    }
    /// Winning window bounds in seconds since session start. The start may be between
    /// fixes. Exact ties keep the earliest window. Nil when there is no winning window
    /// or the corresponding speed has been overridden.
    public fileprivate(set) var maxSpeed2sRange: ClosedRange<Double>? = nil
    /// The 10 s winning window, with the same time and tie conventions as `maxSpeed2sRange`.
    public fileprivate(set) var maxSpeed10sRange: ClosedRange<Double>? = nil
    /// Smoothed course over ground, degrees true.
    public var course: Double?
    public var latitude: Double?
    public var longitude: Double?
    public var heartRate: Double?
    /// Time of the latest valid reading, on the session clock.
    public fileprivate(set) var heartRateTime: Double? = nil
    public var heartRateAverage: Double?
    public var heartRateMax: Double?
    public var pauseState: PauseState
    /// Closed laps, oldest first.
    public var laps: [Lap]
    /// The lap in progress, closed at the latest sample.
    public var currentLap: Lap
    public var acceptedFixes: Int
    public var rejectedFixes: Int
    public var isFinished: Bool
    /// Speedsurfing categories, for sports whose profile tracks them (windsurfing).
    public var speedCategories: SpeedCategories? = nil
    /// Wind estimate, VMG and maneuvers, for sports whose profile tracks them (sailing).
    public var sailing: LiveSailing? = nil
    /// Fastest 500 m, 1 km and 5 km, for sports whose profile tracks them (paddling).
    public var paddlingBests: PaddlingDistanceBests? = nil
    /// The totals no later fix can take back (`SettledTotals`); nil before the first fix.
    public var settled: SettledTotals? = nil
}

/// Totals that are final: a pause dated back, a vehicle leg or a portage can roll the
/// session back to a moment before the latest fix, taking the steps since then away, but
/// never to before `through` (docs/metrics.md "Personal records", "New record alert"). The
/// new record alert reads these, so it never announces a record the engine then takes
/// back. Once the session is finished, everything is settled.
public struct SettledTotals: Sendable, Hashable {
    /// Session time through which no rollback can reach, s. A step that ended by then stays.
    public var through: Double
    /// Moving time and distance as of a moment at or before `through`: never more than the
    /// session will keep, s and m.
    public var movingTime: Double
    public var distance: Double
    /// The fastest 500 m, 1 km and 5 km over the steps that ended by `through`, for sports
    /// whose profile tracks them: never faster than the session will keep, whatever the
    /// steps since show (`PaddlingDistanceBests`).
    public var paddlingBests: PaddlingDistanceBests?

    public init(through: Double, movingTime: Double, distance: Double, paddlingBests: PaddlingDistanceBests? = nil) {
        self.through = through
        self.movingTime = movingTime
        self.distance = distance
        self.paddlingBests = paddlingBests
    }
}

extension Optional where Wrapped == SessionEngine {
    /// Runs `body` on the stored engine in place. The engine is moved out first, so the
    /// mutation does not copy its buffers (the sailing history grows all session; a
    /// copy-out/mutate/store-back of a still-referenced engine copied it on every fix).
    /// Returns nil, without calling `body`, when there is no engine.
    @discardableResult
    public mutating func update<T>(_ body: (inout SessionEngine) throws -> T) rethrows -> T? {
        guard var engine = self else { return nil }
        self = nil
        defer { self = engine }
        return try body(&engine)
    }
}

/// The sport-independent live session engine: GPS cleaning, auto-pause, laps and the
/// headline metrics. Sport analyzers (strokes, maneuvers) build on top of it.
public struct SessionEngine: LiveAnalyzer {
    /// Window for the displayed current speed, s.
    public static let currentSpeedWindow = 3.0
    /// Windows for the live maximum speeds, s.
    public static let maxSpeedWindows = (short: 2.0, long: 10.0)
    /// The current speed is blanked when the last fix with a speed is older than this, s.
    public static let staleSpeedAfter = 5.0
    /// An interval counts toward `underWayTime` at or above this mean Doppler speed, m/s
    /// (about 1.9 kn): faster than drifting or swinging at anchor.
    public static let underWaySpeed = 1.0
    /// A longer interval between accepted fixes is a GPS gap, s (docs/metrics.md "GPS
    /// cleaning"). Auto-pause holds and max-speed windows never span one; distance and
    /// moving time bridge it only when the boat was under way at both ends.
    public static let maxObservedGap = 5.0
    /// A gap is bridged only if the straight line across it is at least this share of what
    /// the slower end's speed covers in the time: shorter, and the boat may have stopped or
    /// turned back in it.
    public static let minGapStraightness = 0.5

    public let profile: SportProfile
    public private(set) var filter: GPSFilter
    /// The GPS decision and Doppler evidence used by the engine, for replay projection.
    private(set) var latestAcceptedGPS: (fix: GPSFix, isAnchor: Bool)?
    /// The pause state at the fix just ingested, if it was accepted: for one delivered after a
    /// pause tapped later than it, the state from before that pause. What follows the fixes
    /// (back to launch, say) then sees what a rebuilt session shows it.
    public private(set) var latestAcceptedPauseState: LiveMetrics.PauseState?
    /// Whether the latest accepted fix started a new GPS anchor (the first fix, a long gap,
    /// or recovering from rejected fixes): live aids that compare fixes rebase there.
    public var latestAcceptedIsAnchor: Bool { latestAcceptedGPS?.isAnchor ?? false }
    /// Events the engine created (auto-pause, auto-resume, auto-laps), for the recorder to
    /// store alongside the user's own events. User events are not repeated here.
    public private(set) var generatedEvents: [SessionEvent] = []

    private enum Mode { case moving, autoPaused, manuallyPaused }
    private struct Mark {
        var since: Double
        var movingTime: Double
        var distance: Double
        var underWayTime = 0.0
        /// Fixes observed in the hold so far.
        var fixes = 0
        var noSpeedTime = 0.0
    }
    private struct LapStart {
        var since: Double
        var movingTime: Double
        var distance: Double
        var underWayTime = 0.0
        var noSpeedTime = 0.0
        /// Distance at the last manual lap (or the start), where auto-laps count from.
        var autoLapOrigin: Double
    }

    struct MovementInterval: Sendable, Equatable {
        let elapsedRange: ClosedRange<Double>
        let distance: Double
        /// At or above `underWaySpeed`; nil when neither fix had a Doppler speed.
        let underWay: Bool?
        /// Time between the originating fixes, even if this interval is clipped at a lap.
        let sourceDuration: Double

        init(elapsedRange: ClosedRange<Double>, distance: Double, underWay: Bool?, sourceDuration: Double? = nil) {
            self.elapsedRange = elapsedRange
            self.distance = distance
            self.underWay = underWay
            self.sourceDuration = sourceDuration ?? (elapsedRange.upperBound - elapsedRange.lowerBound)
        }

        var duration: Double { elapsedRange.upperBound - elapsedRange.lowerBound }

        func distance(over duration: Double) -> Double { distance * (duration / self.duration) }
    }

    /// The state to roll back to when a vehicle leg is confirmed (docs/metrics.md
    /// "Transport"): totals, windowed bests and heart rate as of the last slow fix.
    private struct Checkpoint {
        var since: Double
        var movingTime: Double
        var distance: Double
        var underWayTime: Double
        var noSpeedTime: Double
        var best2s: WindowBest?
        var best10s: WindowBest?
    }

    /// One accounted interval between fixes, kept for a short while so a resume on a stroke
    /// rhythm can be dated back to where the rhythm began.
    private struct Step {
        var start: Double
        var end: Double
        var dt: Double
        var distance: Double
        /// As `MovementInterval.underWay`: nil without a trusted speed at either end.
        var underWay: Bool?
        /// False for a bridged GPS gap (`Interval.observed`).
        var observed: Bool
    }

    /// Opt-in for post-session analysis, and for the distance bests live and in replay.
    private(set) var movementIntervals: [MovementInterval]?
    /// The distance bests over `movementIntervals` (`SportProfile.tracksDistanceBests`), with
    /// how many intervals it has read.
    private var distanceBests: PaddlingDistanceBestTracker?
    private var distanceBestsRead = 0
    /// The first interval a rollback (a vehicle leg, a pause dated back) removed or clipped
    /// since the bests last read them; the bests are found again from a saved state before it.
    private var distanceBestsChangedFrom: Int?
    /// The tracker as it was after reading `read` intervals, every `distanceBestsSaveEvery`
    /// intervals over the last `distanceBestsSaveSpan` seconds (plus one older), so a rollback
    /// re-reads a few intervals instead of the whole session.
    private var distanceBestsSaves: [(read: Int, end: Double, tracker: PaddlingDistanceBestTracker)] = []
    static let distanceBestsSaveEvery = 32
    static let distanceBestsSaveSpan = 300.0
    /// For tests: intervals the distance bests have read, re-reads after a rollback included.
    private(set) var distanceBestsWork = 0
    /// The distance bests over the intervals that ended by `settledFloor`, which no rollback
    /// can reach, so it only ever reads on (`SettledTotals.paddlingBests`).
    private var settledDistanceBests: PaddlingDistanceBestTracker?
    private var settledDistanceBestsRead = 0
    /// Totals at recent fixes, oldest first, back to the newest one at or before
    /// `settledFloor` (`SettledTotals`). A rollback drops those after the time it reaches.
    private var settledLog: [SettledTotals] = []
    private var pendingResumeIntervals: [MovementInterval] = []

    private var mode = Mode.moving
    private var movingTime = 0.0
    private var distance = 0.0
    private var underWayTime = 0.0
    private var noSpeedTime = 0.0
    private var lastAccepted: GPSFix?
    /// The trusted Doppler speed of `lastAccepted` (`GPSFilter.Config.trustedSpeed(of:)`).
    private var lastSpeed: Double?
    /// `lastAccepted`'s Doppler reading, trusted or not: still the best bound for its step.
    private var lastReading: Double?
    /// The latest manual pause or resume received.
    private var latestPauseEvent = -Double.infinity
    /// This engine as it was before the first pause, resume or lap since the latest fix (empty
    /// or one: a struct cannot hold itself), and the samples from that event on. A fix
    /// measured before one of those events can still come (`ingestLate`).
    private var engineBeforeEvents: [SessionEngine] = []
    private var samplesSinceEvents: [Sample] = []
    /// How long after one of those events a fix from before it is put back in its place, s:
    /// far longer than a fix takes to come, and an end to what is kept while there is no GPS
    /// (`forgetOldEvents`). A fix even later counts for nothing if it is from before a pause
    /// or resume.
    static let lateFixTime = 300.0
    private var course: Double?
    /// While moving: totals when the speed first fell below the pause threshold.
    private var slow: Mark?
    /// While auto-paused: time and totals accumulated since the speed first rose.
    private var fast: Mark? {
        didSet {
            if fast == nil { pendingResumeIntervals.removeAll(keepingCapacity: true) }
        }
    }
    /// Recent accepted fixes with a trusted speed (in `speed`), for the current speed.
    private var recent: [GPSFix] = []
    /// The current run of fixes with a trusted speed, for the max-speed windows: no GPS
    /// gap, re-anchor, manual pause or vehicle leg between them.
    private var run: [GPSFix] = []
    private typealias WindowBest = (mean: Double, range: ClosedRange<Double>)
    private var best2s: WindowBest?
    private var best10s: WindowBest?
    private var latestTime = 0.0
    private var heartRate: HRSample?
    /// Valid readings in time order, for the average and max over moving time.
    private var heartRates: [HRSample] = []
    /// Readings before this index are older than `heartRateSettleTime`: no pause can be dated
    /// back over them any more, so they are summed once.
    private var settledHeartRates = 0
    private var settledHeartRate = (sum: 0.0, count: 0, max: nil as Double?)
    private var laps: [Lap] = []
    private var lapStart = LapStart(since: 0, movingTime: 0, distance: 0, autoLapOrigin: 0)
    private var autoLapsSinceManual = 0
    private var acceptedFixes = 0
    private var rejectedFixes = 0
    private var finished = false
    /// Set by a manual resume: the interval from the last fix spans the pause, so the
    /// next fix starts a new interval instead of closing that one.
    private var intervalBroken = false
    private var retainedSpanStart: Double?
    private var categoryTracker: SpeedCategoryTracker?
    private var sailingTracker: SailingTracker?
    /// Transport: the last fix slower than the profile's `stoppedBelow` (or the first fix).
    private var transportCheckpoint: Checkpoint?
    /// The stop, when it came during an auto-pause or leg: a reading at it is in that pause.
    private var stoppedWhileAutoPaused: Double?
    /// Transport: the first and latest fix of the current run above the speed limit.
    private var transportRunStart: Double?
    private var transportRunLast: Double?
    /// Transport: a checkpoint at every fix for the last `lookback` + hold, to bound the rollback.
    private var transportHistory: [Checkpoint] = []
    /// Transport: the first fix after each of the user's resumes in that window, where a
    /// rolled-back leg records an auto pause so the resume does not reopen it.
    private var transportResumeFixes: [Double] = []
    private var awaitingResumeFix = false
    /// Set while in a vehicle: where the leg was dated back to.
    private var transportSince: Double?
    /// Whether the leg going on is a portage (walking) rather than a vehicle.
    private var legIsPortage = false
    private var closedTransportIntervals: [ClosedRange<Double>] = []
    private var closedPortageIntervals: [ClosedRange<Double>] = []
    /// Replay-only: intervals cut out by a trim.
    private var removedIntervals: [ClosedRange<Double>] = []

    // Motion evidence (docs/metrics.md "Moving time and auto-pause", "Portage").
    private var pendingCycles: [PaddlingActivity.Cycle] = []
    private var nextCycle = 0
    private var pendingSteps: [PaddlingActivity.Step] = []
    private var nextStep = 0
    private var rhythm: StrokeRhythm?
    private var walking: WalkingRhythm?
    /// Recently accounted intervals (moving or auto-paused), oldest first.
    private var recentSteps: [Step] = []
    /// While auto-paused: where the pause was dated back to, or where a leg ended.
    private var autoPausedSince: Double?
    /// While moving on a stroke rhythm below the pause speed: the slow fixes since its last
    /// stroke, and that stroke.
    private var slowDuringRhythm: [Mark] = []
    private var lastRhythmCycle: Double?

    /// Vehicle legs and portages left out of the session, in seconds since the session start
    /// (docs/metrics.md "Transport", "Portage"). An open leg ends at the latest sample.
    public var transportIntervals: [ClosedRange<Double>] {
        guard let transportSince else { return closedTransportIntervals }
        return closedTransportIntervals + [transportSince...max(transportSince, latestTime)]
    }

    /// The portages among `transportIntervals`.
    public var portageIntervals: [ClosedRange<Double>] {
        guard let transportSince, legIsPortage else { return closedPortageIntervals }
        return closedPortageIntervals + [transportSince...max(transportSince, latestTime)]
    }

    /// The user's pause, resume and stop events so far, for `autoPausedIntervals`.
    private var userPauseEvents: [SessionEvent] = []

    /// Auto-pauses and vehicle legs so far, merged and in time order, found the way
    /// `SessionReplay.autoPausedIntervals` finds them after the session: what live stroke
    /// counting leaves out, so the live count matches session detail (docs/metrics.md
    /// "Strokes"). One still open has no upper bound (+infinity). Intervals can appear or
    /// grow back in time, because auto-pauses and vehicle legs are dated back.
    public var autoPausedIntervals: [ClosedRange<Double>] {
        let events = (userPauseEvents + generatedEvents).sorted { $0.t < $1.t }
        return SessionReplay.autoPausedIntervals(
            events: events, transport: transportIntervals, removed: removedIntervals, end: .infinity)
    }

    public init(profile: SportProfile, filter: GPSFilter.Config = GPSFilter.Config()) {
        self.profile = profile
        self.filter = GPSFilter(config: filter)
        if profile.tracksSpeedCategories { categoryTracker = SpeedCategoryTracker() }
        if profile.tracksSailing { sailingTracker = SailingTracker() }
        if profile.tracksDistanceBests {
            distanceBests = PaddlingDistanceBestTracker()
            settledDistanceBests = PaddlingDistanceBestTracker()
            movementIntervals = []
        }
        if let rules = profile.activity {
            rhythm = StrokeRhythm(rules: rules)
            walking = WalkingRhythm(rules: rules)
        }
    }

    init(profile: SportProfile, recordsMovement: Bool) {
        self.init(profile: profile)
        if recordsMovement { movementIntervals = [] }
    }

    public init(sport: Sport) {
        self.init(profile: .standard(for: sport))
    }

    /// Replay-only boundary between retained spans. Keep totals and winning speed
    /// windows, while starting the GPS and pause analysis afresh after the edit.
    mutating func skipRemovedInterval(_ interval: ClosedRange<Double>) {
        forgetEngineBeforeEvents()
        if lapStart.since < interval.lowerBound {
            closeLap(at: interval.lowerBound, isAuto: false)
        }
        lapStart = LapStart(
            since: interval.upperBound, movingTime: movingTime, distance: distance, underWayTime: underWayTime,
            noSpeedTime: noSpeedTime,
            autoLapOrigin: distance)
        autoLapsSinceManual = 0
        retainedSpanStart = interval.upperBound
        removedIntervals.append(interval)
        if let since = transportSince {
            closedTransportIntervals.append(since...max(since, interval.lowerBound))
            if legIsPortage { closedPortageIntervals.append(since...max(since, interval.lowerBound)) }
        }
        transportSince = nil
        legIsPortage = false
        rhythm?.reset()
        walking?.reset()
        recentSteps.removeAll(keepingCapacity: true)
        autoPausedSince = nil
        transportRunStart = nil
        transportCheckpoint = nil
        transportHistory.removeAll(keepingCapacity: true)
        transportResumeFixes.removeAll(keepingCapacity: true)
        awaitingResumeFix = false
        filter = GPSFilter(config: filter.config)
        lastAccepted = nil
        lastSpeed = nil
        lastReading = nil
        course = nil
        recent.removeAll(keepingCapacity: true)
        run.removeAll(keepingCapacity: true)
        categoryTracker?.breakRun()
        sailingTracker?.breakRun()
        intervalBroken = false
        mode = .moving
        slow = nil
        fast = nil
        slowDuringRhythm.removeAll()
        heartRate = nil
    }

    public mutating func ingest(_ sample: Sample) {
        latestAcceptedGPS = nil
        latestAcceptedPauseState = nil
        guard !finished, sample.t.isFinite else { return }
        latestTime = max(latestTime, sample.t)
        switch sample {
        case .gps(let fix):
            if samplesSinceEvents.contains(where: { Self.changesAccounting($0) && $0.t >= fix.t }) {
                ingestLate(fix)
                return
            }
            // Fixes come in their own order, so none from before those events is still to come.
            forgetEngineBeforeEvents()
        case .event(let event) where event.type == .stop:
            forgetEngineBeforeEvents()
        case .hr, .event:
            forgetOldEvents()
            if engineBeforeEvents.isEmpty, Self.changesAccounting(sample) { engineBeforeEvents = [self] }
            if !engineBeforeEvents.isEmpty { samplesSinceEvents.append(sample) }
        case .motion, .heading: break
        }
        switch sample {
        case .gps(let fix):
            ingestFix(fix)
            if latestAcceptedGPS != nil { latestAcceptedPauseState = pauseState }
        case .hr(let hr): ingestHeartRate(hr)
        case .event(let event): ingestEvent(event)
        case .motion, .heading: break
        }
        settleHeartRates()
        updateDistanceBests()
        logSettled()
    }

    /// A pause, resume or lap: what a fix counts for depends on which side of it the fix is.
    private static func changesAccounting(_ sample: Sample) -> Bool {
        guard case .event(let event) = sample else { return false }
        return event.type == .pause || event.type == .resume || event.type == .lap
    }

    /// A fix delivered after a pause, resume or lap tapped at or after its own time: Core
    /// Location hands a fix over up to a second or so after measuring it, and a tap does not
    /// wait for it. Goes back to before those events and reads the samples again in time order,
    /// as the replay does (at equal times, the fix first), so both say the same.
    private mutating func ingestLate(_ fix: GPSFix) {
        // Not after the last fix either: out of order among the fixes, which nothing here can
        // put right. Not the filter's to count toward a new anchor.
        if let last = filter.last, fix.t <= last.t {
            rejectedFixes += 1
            engineBeforeEvents[0].rejectedFixes += 1
            return
        }
        let (now, samples) = (latestTime, samplesSinceEvents)
        self = engineBeforeEvents[0]
        for sample in samples where sample.t < fix.t { ingest(sample) }
        ingest(.gps(fix))
        let (accepted, pauseState) = (latestAcceptedGPS, latestAcceptedPauseState)
        for sample in samples where sample.t >= fix.t { ingest(sample) }
        (latestAcceptedGPS, latestAcceptedPauseState) = (accepted, pauseState)
        latestTime = max(latestTime, now)
    }

    /// Drops the events a fix can no longer come late for (`lateFixTime`), so that heart rate
    /// does not pile up while there is no GPS: the engine kept moves on to just before the
    /// first event still recent, or goes with the last one.
    private mutating func forgetOldEvents() {
        guard let first = samplesSinceEvents.first, latestTime - first.t > Self.lateFixTime else { return }
        guard
            let next = samplesSinceEvents.firstIndex(where: {
                Self.changesAccounting($0) && latestTime - $0.t <= Self.lateFixTime
            })
        else {
            forgetEngineBeforeEvents()
            return
        }
        for sample in samplesSinceEvents[..<next] { engineBeforeEvents[0].ingest(sample) }
        engineBeforeEvents[0].forgetEngineBeforeEvents()
        samplesSinceEvents.removeFirst(next)
    }

    /// For tests: how many samples are kept for a late fix.
    var samplesKeptForALateFix: Int { samplesSinceEvents.count }

    private mutating func forgetEngineBeforeEvents() {
        engineBeforeEvents.removeAll()
        samplesSinceEvents.removeAll()
    }

    /// The earliest time a later fix could roll the session back to, s (`SettledTotals`):
    /// an auto-pause dates back to the first slow fix of the stop going on; a vehicle leg to
    /// the last slow fix, at most `lookback` before a hold of `after` (over gaps up to
    /// `maxGap`); a portage to the fix before the walk, kept for `portageHistory`.
    private var settledFloor: Double? {
        guard let last = lastAccepted?.t else { return nil }
        var floor = last
        if let slow { floor = min(floor, slow.since) }
        if let first = slowDuringRhythm.first { floor = min(floor, first.since) }
        if let transport = profile.transport { floor = min(floor, last - transport.lookback - transport.after - transport.maxGap) }
        if profile.activity?.detectsPortage == true { floor = min(floor, last - Self.portageHistory) }
        return floor
    }

    /// Notes the totals through the latest fix, and forgets those no rollback can reach.
    private mutating func logSettled() {
        guard let last = lastAccepted?.t, let floor = settledFloor else { return }
        let entry = SettledTotals(through: last, movingTime: movingTime, distance: distance)
        if let previous = settledLog.last, previous.through >= last {
            settledLog[settledLog.count - 1] = entry
        } else {
            settledLog.append(entry)
        }
        if let keep = settledLog.lastIndex(where: { $0.through <= floor }), keep > 0 {
            settledLog.removeFirst(keep)
        }
        updateSettledDistanceBests(through: floor)
    }

    /// Reads the intervals that ended by `floor` into the settled distance bests.
    private mutating func updateSettledDistanceBests(through floor: Double) {
        guard var tracker = settledDistanceBests, let intervals = movementIntervals else { return }
        var read = settledDistanceBestsRead
        guard read < intervals.count, intervals[read].elapsedRange.upperBound <= floor else { return }
        settledDistanceBests = nil
        while read < intervals.count, intervals[read].elapsedRange.upperBound <= floor {
            tracker.add(intervals[read])
            read += 1
        }
        settledDistanceBestsRead = read
        settledDistanceBests = tracker
    }

    private var settledTotals: SettledTotals? {
        if finished {
            return SettledTotals(
                through: latestTime, movingTime: movingTime, distance: distance, paddlingBests: distanceBests?.bests)
        }
        // A late fix can still date an auto-pause back past a pause just tapped.
        if let before = engineBeforeEvents.first { return before.settledTotals }
        guard let floor = settledFloor, let entry = settledLog.last(where: { $0.through <= floor }) else { return nil }
        return SettledTotals(
            through: floor, movingTime: entry.movingTime, distance: entry.distance,
            paddlingBests: settledDistanceBests?.bests)
    }

    /// Reads the moving steps added since the last sample into the distance bests. Steps are
    /// only ever removed from the end (a rollback); then the bests go back to a saved state
    /// from before the first step removed and read on from there, so they never keep a step
    /// the totals dropped, and a routine pause re-reads a few dozen steps, not the session.
    private mutating func updateDistanceBests() {
        guard var tracker = distanceBests, let intervals = movementIntervals else { return }
        var read = distanceBestsRead
        if let changed = distanceBestsChangedFrom ?? (read > intervals.count ? intervals.count : nil), changed < read {
            while let save = distanceBestsSaves.last, save.read > changed { distanceBestsSaves.removeLast() }
            if let save = distanceBestsSaves.last {
                tracker = save.tracker
                read = save.read
            } else {
                tracker = PaddlingDistanceBestTracker()
                read = 0
            }
        }
        distanceBestsChangedFrom = nil
        guard read < intervals.count else {
            distanceBests = tracker
            distanceBestsRead = read
            return
        }
        // Moved out first, so adding to it does not copy its buffers.
        distanceBests = nil
        while read < intervals.count {
            tracker.add(intervals[read])
            read += 1
            distanceBestsWork += 1
            if read % Self.distanceBestsSaveEvery == 0 {
                let end = intervals[read - 1].elapsedRange.upperBound
                distanceBestsSaves.append((read, end, tracker))
                // Keep the saves a rollback can reach, and one older.
                let keep = end - Self.distanceBestsSaveSpan
                if let first = distanceBestsSaves.lastIndex(where: { $0.end < keep }), first > 0 {
                    distanceBestsSaves.removeFirst(first)
                }
            }
        }
        distanceBestsRead = read
        distanceBests = tracker
    }

    /// Motion evidence for moving time (docs/metrics.md "Moving time and auto-pause"), in
    /// `knownAt` order on the session clock; it may run ahead of the fixes. Each item is used
    /// at the first fix at least `PaddlingActivity.Rules.evidenceDelay` after its `knownAt`,
    /// so the replay, given the whole recording's evidence at once, decides as live did.
    /// Ignored without `SportProfile.activity`.
    public mutating func ingest(activity: PaddlingActivity) {
        guard profile.activity != nil else { return }
        if !engineBeforeEvents.isEmpty { engineBeforeEvents[0].ingest(activity: activity) }
        Self.merge(activity.cycles, into: &pendingCycles, from: &nextCycle)
        Self.merge(activity.steps, into: &pendingSteps, from: &nextStep)
    }

    private static func merge<Item: KnownAt>(_ items: [Item], into pending: inout [Item], from next: inout Int) {
        guard !items.isEmpty else { return }
        if next > 1_024, next * 2 > pending.count {
            pending.removeFirst(next)
            next = 0
        }
        let sorted = pending.last.map { last in items.allSatisfy { $0.knownAt >= last.knownAt } } ?? true
        pending += items
        if !sorted || !zip(items, items.dropFirst()).allSatisfy({ $0.knownAt <= $1.knownAt }) {
            pending[next...].sort { $0.knownAt < $1.knownAt }
        }
    }

    /// Hands the evidence known by `t` (less the delay) to the rhythm and walking trackers.
    private mutating func applyEvidence(at t: Double) {
        guard let rules = profile.activity else { return }
        let known = t - rules.evidenceDelay
        // After a cut, evidence from before it is not part of this span.
        let spanStart = retainedSpanStart ?? -.infinity
        while nextCycle < pendingCycles.count, pendingCycles[nextCycle].knownAt <= known {
            if pendingCycles[nextCycle].t >= spanStart { rhythm?.add(pendingCycles[nextCycle]) }
            nextCycle += 1
        }
        while nextStep < pendingSteps.count, pendingSteps[nextStep].knownAt <= known {
            if pendingSteps[nextStep].t >= spanStart { walking?.add(pendingSteps[nextStep]) }
            nextStep += 1
        }
    }

    /// Where the steady stroke rhythm going on at `t` began, or nil without one.
    private func rhythmSince(at t: Double) -> Double? { rhythm?.steadySince(at: t) }

    /// Moves the session clock forward without a sample, so time-based values (elapsed
    /// time, blanking a stale current speed) stay current while the sensors are quiet.
    public mutating func advance(to t: Double) {
        guard !finished, t.isFinite else { return }
        latestTime = max(latestTime, t)
    }

    public var snapshot: LiveMetrics {
        let heartRates = heartRateOverMovingTime
        return LiveMetrics(
            elapsed: latestTime, movingTime: movingTime, distance: distance, underWayTime: underWayTime,
            noSpeedTime: noSpeedTime,
            speed: currentSpeed, averageSpeed: movingTime > 0 ? distance / movingTime : nil,
            maxSpeed2s: best2s?.mean, maxSpeed10s: best10s?.mean,
            maxSpeed2sRange: best2s?.range, maxSpeed10sRange: best10s?.range, course: course,
            latitude: lastAccepted?.latitude, longitude: lastAccepted?.longitude,
            heartRate: heartRate?.bpm, heartRateTime: heartRate?.t,
            heartRateAverage: heartRates.average, heartRateMax: heartRates.max,
            pauseState: pauseState, laps: laps, currentLap: lap(endingAt: latestTime, isAuto: false),
            acceptedFixes: acceptedFixes, rejectedFixes: rejectedFixes, isFinished: finished,
            speedCategories: speedCategories, sailing: sailing, paddlingBests: distanceBests?.bests,
            settled: settledTotals)
    }

    /// For tests: see `SailingTracker.storageCopies`.
    var sailingStorageCopies: Int { sailingTracker?.storageCopies ?? 0 }

    private var sailing: LiveSailing? {
        guard let sailingTracker else { return nil }
        var live = LiveSailing(
            wind: sailingTracker.wind, tacks: sailingTracker.tacks, gybes: sailingTracker.gybes,
            windMeasurements: sailingTracker.windMeasurements)
        if let wind = sailingTracker.wind?.fromDegrees, let course, let speed = currentSpeed {
            live.trueWindAngle = SailingVMG.trueWindAngle(course: course, windFrom: wind)
            live.vmg = SailingVMG.vmg(speed: speed, course: course, windFrom: wind)
        }
        return live
    }

    private var speedCategories: SpeedCategories? {
        guard var categories = categoryTracker?.categories else { return nil }
        // The 2 s and 10 s categories are the session's max speeds, window for window.
        categories.peak2s = best2s.map { SpeedBest(speed: $0.mean, range: $0.range) }
        categories.best10s = best10s.map { SpeedBest(speed: $0.mean, range: $0.range) }
        return categories
    }

    private var pauseState: LiveMetrics.PauseState {
        switch mode {
        case .moving: transportSince == nil ? .moving : .autoPaused
        case .autoPaused: .autoPaused
        case .manuallyPaused: .manuallyPaused
        }
    }

    // MARK: - GPS

    private mutating func ingestFix(_ fix: GPSFix) {
        // Motion evidence is applied at every fix, as it arrives, so live and replay
        // decide alike (`ingest(activity:)`).
        applyEvidence(at: fix.t)
        // A fix from before the session started (a cached fix, delivered as recording
        // begins) is not part of the session: it would add time, distance and speed from
        // before the start.
        guard fix.t >= 0 else {
            rejectedFixes += 1
            return
        }
        // A fix delivered after a manual pause or resume stamped later than it is put back in
        // its place (`ingestLate`), unless a fix from after that event came first: out of order
        // among the fixes themselves. What it connects to is then unknown, so it counts for
        // nothing (no distance, time, speed window, lap or vehicle check). Replay sees samples
        // in time order and never meets this. The GPS filter still sees it if it is newer than
        // the last fix it has, so it keeps following the boat.
        guard fix.t >= latestPauseEvent else {
            // Only a fix newer than the filter's last one: an older one would count as a
            // rejection toward a false re-anchor.
            if filter.last.map({ fix.t > $0.t }) ?? true { _ = filter.ingest(fix) }
            rejectedFixes += 1
            return
        }
        guard case .accepted(let accepted) = filter.ingest(fix) else {
            rejectedFixes += 1
            // A rejected fix can still say the course was unreliable (as post-session).
            sailingTracker?.reject(speed: fix.speed, courseAccuracy: fix.courseAccuracy)
            return
        }
        acceptedFixes += 1
        let reading = fix.speed.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        var replayFix = accepted.fix
        replayFix.speed = reading
        latestAcceptedGPS = (replayFix, accepted.isAnchor)
        course = accepted.course
        let previous = lastAccepted
        let previousSpeed = lastSpeed
        let previousReading = lastReading
        // Everything below uses only a trusted Doppler reading; an unreliable one is unknown.
        let speed = accepted.speed
        var fix = fix
        fix.speed = speed
        lastAccepted = fix
        lastSpeed = speed
        lastReading = reading
        if awaitingResumeFix {
            awaitingResumeFix = false
            transportResumeFixes.append(fix.t)
        }
        if transportSince != nil {
            continueTransport(fix)
            return
        }

        let userPaused = mode == .manuallyPaused
        // After a manual resume the interval spans the pause, so this fix starts afresh.
        var step = Interval.none
        var intervalStart = fix.t
        if let previous, !intervalBroken {
            step = interval(
                from: previous, previousSpeed, to: fix, speed,
                readings: [previousReading, reading].compactMap { $0 }, isAnchor: accepted.isAnchor)
            intervalStart = previous.t
        }
        intervalBroken = false
        account(step, speed: speed, at: fix.t, intervalStart: intervalStart)
        updateSpeeds(fix, speed: speed, isAnchor: accepted.isAnchor, userPaused: userPaused)
        recordCheckpoint(fix, speed: speed)
        if checkTransport(fix, speed: speed, isAnchor: accepted.isAnchor) { return }
        if checkPortage(fix, speed: speed) { return }
        if accepted.isAnchor || mode == .manuallyPaused { sailingTracker?.breakRun() }
        if mode != .manuallyPaused {
            sailingTracker?.ingest(t: fix.t, speed: speed, course: fix.course, courseAccuracy: fix.courseAccuracy)
        }
        if !userPaused {
            if let speed {
                categoryTracker?.ingest(
                    t: fix.t, speed: speed, latitude: fix.latitude, longitude: fix.longitude,
                    isAnchor: accepted.isAnchor, course: fix.course, courseAccuracy: fix.courseAccuracy)
            } else if accepted.isAnchor {
                // The position jump still breaks alpha's start-to-end check.
                categoryTracker?.noteAnchor(t: fix.t, latitude: fix.latitude, longitude: fix.longitude)
            }
        }
        // Auto-laps fall at whole multiples of the lap distance from the last manual lap,
        // so one lap's overshoot is not added to the next. The epsilon absorbs rounding
        // in the summed great-circle steps.
        if let lapDistance = profile.autoLapDistance, lapDistance > 0, mode == .moving,
            distance + 1e-6 >= lapStart.autoLapOrigin + lapDistance * Double(autoLapsSinceManual + 1)
        {
            autoLapsSinceManual += 1
            closeLap(at: fix.t, isAuto: true)
        }
    }

    /// What one interval between accepted fixes adds to the totals (docs/metrics.md
    /// "Distance" and "Moving time").
    private struct Interval {
        /// Time and distance credited, s and m.
        var dt: Double
        var step: Double
        /// At or above `underWaySpeed`; nil when neither end had a trusted Doppler speed.
        var underWay: Bool?
        /// Short enough, and not to a re-anchor, for auto-pause holds to count it.
        var observed: Bool
        /// The fix it starts at has a trusted speed, so an auto-resume may date back to it.
        var startSpeedKnown = false

        static let none = Interval(dt: 0, step: 0, underWay: false, observed: false)
    }

    /// The interval from `previous` to `fix`, with their trusted Doppler speeds.
    ///
    /// A step counts at most the distance the Doppler readings allow (the faster of the
    /// two, or the one known, times the time), so position jitter while stopped adds
    /// nothing. Untrusted readings still bound the step: they are the best evidence there is.
    /// A GPS gap (longer than `maxObservedGap`, or to a re-anchor) counts only when both ends
    /// were under way (trusted speeds) and the straight line between them is consistent with
    /// moving all the way: no longer than the GPS filter's jump limit for those speeds, and
    /// at least `minGapStraightness` of what the slower one covers in the gap. The boat was
    /// moving before and after, so that line is the least it covered. Otherwise its time is
    /// unknown and its distance is not counted.
    private func interval(
        from previous: GPSFix, _ previousSpeed: Double?, to fix: GPSFix, _ speed: Double?, readings: [Double],
        isAnchor: Bool
    ) -> Interval {
        let dt = fix.t - previous.t
        guard dt > 0 else { return .none }
        let observed = !isAnchor && dt <= Self.maxObservedGap
        let chord = Geo.distance(
            lat1: previous.latitude, lon1: previous.longitude, lat2: fix.latitude, lon2: fix.longitude)
        let fastest = readings.max()
        if !observed {
            let config = filter.config
            guard let previousSpeed, let speed, min(previousSpeed, speed) >= Self.underWaySpeed,
                chord <= config.jumpSpeedFactor * max(previousSpeed, speed) * dt + (previous.horizontalAccuracy ?? 0)
                    + (fix.horizontalAccuracy ?? 0) + config.jumpMargin,
                chord >= Self.minGapStraightness * min(previousSpeed, speed) * dt
            else { return .none }
        }
        // The interval's speed is the mean of its two Doppler readings (or the one known).
        let intervalSpeed: Double? =
            switch (previousSpeed, speed) {
            case (let a?, let b?): (a + b) / 2
            case (let a?, nil): a
            case (nil, let b?): b
            case (nil, nil): nil
            }
        // Without a trusted speed at either end, whether the boat was under way is unknown
        // (`noSpeedTime`), even if an untrusted reading still bounds the step.
        let underWay: Bool? = intervalSpeed.map { (mean: Double) -> Bool in mean >= Self.underWaySpeed }
        // Without any Doppler reading there is nothing to bound the step with.
        let step = fastest.map { min(chord, $0 * dt) } ?? chord
        return Interval(
            dt: dt, step: step, underWay: underWay, observed: observed, startSpeedKnown: previousSpeed != nil)
    }

    /// Adds one interval between accepted fixes to the totals and runs auto-pause.
    private mutating func account(_ interval: Interval, speed: Double?, at t: Double, intervalStart: Double) {
        let config = profile.autoPause
        let (dt, step, underWay) = (interval.dt, interval.step, interval.underWay)
        if !interval.observed {
            // Hold timers must not be satisfied by time nobody observed.
            slow = nil
            fast = nil
            slowDuringRhythm.removeAll()
        }
        switch mode {
        case .manuallyPaused:
            return
        case .moving:
            movingTime += dt
            distance += step
            if underWay == true { underWayTime += dt } else if underWay == nil { noSpeedTime += dt }
            if dt > 0 {
                // Every credited interval splits at lap marks, a bridged gap included.
                let movement = MovementInterval(elapsedRange: intervalStart...t, distance: step, underWay: underWay)
                allocateAcrossLaps(movement)
                // Bridged gaps are left out here: paddling splits and planing need observed steps.
                if interval.observed { movementIntervals?.append(movement) }
                rememberStep(
                    Step(
                        start: intervalStart, end: t, dt: dt, distance: step, underWay: underWay,
                        observed: interval.observed))
            }
            guard config.enabled else { return }
            // A fix without a trusted speed breaks the hold, as a gap does.
            guard let speed else {
                slow = nil
                slowDuringRhythm.removeAll()
                return
            }
            if speed < config.pauseBelow {
                let here = Mark(
                    since: t, movingTime: movingTime, distance: distance, underWayTime: underWayTime,
                    noSpeedTime: noSpeedTime)
                // A steady stroke rhythm is paddling, whatever the speed over ground
                // (upstream, holding station, surfing a standing wave). Its slow fixes are
                // kept, so once it stops the pause dates back to the first slow fix after
                // its last stroke, not to when the rhythm timed out.
                if rhythmSince(at: t) != nil {
                    lastRhythmCycle = rhythm?.lastCycleTime
                    slow = nil
                    slowDuringRhythm.removeAll { $0.since < lastRhythmCycle ?? -.infinity }
                    slowDuringRhythm.append(here)
                    return
                }
                let mark =
                    slow ?? slowDuringRhythm.first { $0.since >= lastRhythmCycle ?? -.infinity } ?? here
                slowDuringRhythm.removeAll()
                slow = mark
                if t - mark.since >= config.pauseAfter {
                    // Date the pause back to when the boat slowed down, but not past the
                    // start of the current lap: closed laps keep their totals.
                    let mark =
                        lapStart.since > mark.since
                        ? Mark(
                            since: lapStart.since, movingTime: lapStart.movingTime, distance: lapStart.distance,
                            underWayTime: lapStart.underWayTime, noSpeedTime: lapStart.noSpeedTime)
                        : mark
                    movingTime = mark.movingTime
                    distance = mark.distance
                    underWayTime = mark.underWayTime
                    noSpeedTime = mark.noSpeedTime
                    rollBackMovement(to: mark.since)
                    restateCheckpoints(pausedFrom: mark)
                    mode = .autoPaused
                    autoPausedSince = mark.since
                    slow = nil
                    generatedEvents.append(SessionEvent(t: mark.since, type: .pause, data: ["auto": true]))
                }
            } else {
                slow = nil
                slowDuringRhythm.removeAll()
            }
        case .autoPaused:
            if dt > 0 {
                rememberStep(
                    Step(
                        start: intervalStart, end: t, dt: dt, distance: step, underWay: underWay,
                        observed: interval.observed))
            }
            if let rhythmStart = rhythmSince(at: t) {
                resumeOnRhythm(from: rhythmStart, at: t)
                return
            }
            guard let speed, speed >= config.resumeAbove else {
                fast = nil
                return
            }
            // The hold dates back to the start of the interval in which the speed rose, when
            // that start had a known speed. After a gap, or from an unknown speed, it starts at
            // this fix and the interval is not credited.
            let datesBack = interval.observed && interval.startSpeedKnown
            var mark = fast ?? Mark(since: datesBack ? intervalStart : t, movingTime: 0, distance: 0)
            if datesBack {
                mark.movingTime += dt
                mark.distance += step
                if underWay == true { mark.underWayTime += dt } else if underWay == nil { mark.noSpeedTime += dt }
                if dt > 0 {
                    pendingResumeIntervals.append(
                        MovementInterval(elapsedRange: intervalStart...t, distance: step, underWay: underWay))
                }
            }
            mark.fixes += 1
            fast = mark
            // One fix after a long interval is not a hold: it needs a second fast fix.
            if mark.fixes >= 2, t - mark.since >= config.resumeAfter {
                // Date the resume back to when the boat started moving again.
                movingTime += mark.movingTime
                distance += mark.distance
                underWayTime += mark.underWayTime
                noSpeedTime += mark.noSpeedTime
                for interval in pendingResumeIntervals { allocateAcrossLaps(interval) }
                creditCheckpoints(pendingResumeIntervals)
                movementIntervals?.append(contentsOf: pendingResumeIntervals)
                mode = .moving
                fast = nil
                autoPausedSince = nil
                generatedEvents.append(SessionEvent(t: mark.since, type: .resume, data: ["auto": true]))
            }
        }
    }

    private mutating func rememberStep(_ step: Step) {
        guard profile.activity != nil else { return }
        recentSteps.append(step)
        let keep = step.end - 2 * (profile.activity?.rhythmLookback ?? 0) - 60
        if let first = recentSteps.firstIndex(where: { $0.end >= keep }), first > 0 { recentSteps.removeFirst(first) }
    }

    /// Resumes on a steady stroke rhythm that began at `rhythmStart`: dated back to the start
    /// of the interval it began in (not before the pause, the current lap, or an earlier run
    /// of fast fixes), adding the time and distance since. A GPS gap's time is unknown
    /// (docs/metrics.md "GPS cleaning"), so a resume is never dated into or across one: with
    /// a gap since the rhythm began, it resumes at the first fix after the last gap, as a
    /// speed resume does.
    private mutating func resumeOnRhythm(from rhythmStart: Double, at t: Double) {
        let floor = max(autoPausedSince ?? -.infinity, lapStart.since)
        var since = max(rhythmStart, floor)
        // Back to the start of the observed interval the rhythm began in.
        if let containing = recentSteps.first(where: { $0.end > since }), containing.observed,
            containing.start <= since, containing.start >= floor
        {
            since = containing.start
        }
        if let fast, fast.since < since, fast.since >= floor { since = fast.since }
        // Never into or across a GPS gap: after the last one since then, start at the first
        // fix after it. A bridged gap is an unobserved step; an unbridged one leaves no step,
        // so the next step starts after the previous one ended (or none reaches this fix).
        let from = since
        var reached = from
        for step in recentSteps where step.end > from {
            if step.start > reached { since = step.start }
            if !step.observed { since = step.end }
            reached = step.end
        }
        if reached < t { since = t }
        var credited: [MovementInterval] = []
        for step in recentSteps where step.start >= since {
            movingTime += step.dt
            distance += step.distance
            if step.underWay == true { underWayTime += step.dt } else if step.underWay == nil { noSpeedTime += step.dt }
            let interval = MovementInterval(
                elapsedRange: step.start...step.end, distance: step.distance, underWay: step.underWay)
            allocateAcrossLaps(interval)
            // Bridged gaps are left out here, as when moving.
            if step.observed { movementIntervals?.append(interval) }
            credited.append(interval)
        }
        creditCheckpoints(credited)
        mode = .moving
        fast = nil
        slow = nil
        slowDuringRhythm.removeAll()
        autoPausedSince = nil
        generatedEvents.append(SessionEvent(t: since, type: .resume, data: ["auto": true]))
    }

    /// Updates the current speed and the max-speed windows with an accepted fix and its
    /// trusted speed. A window covers one run of trusted readings: a re-anchor, a GPS gap
    /// (longer than `maxObservedGap`) or a manual pause ends the run, and no interval in a
    /// window is longer than the window either. A reading in between that is missing or
    /// untrusted is interpolated across, as a missing fix is. Within the run, a window may
    /// start and end between fixes.
    private mutating func updateSpeeds(_ fix: GPSFix, speed: Double?, isAnchor: Bool, userPaused: Bool) {
        if speed != nil { appendRecent(fix) }
        let gap = run.last.map { fix.t - $0.t > Self.maxObservedGap } ?? false
        if isAnchor || gap || userPaused {
            breakRun()
        }
        guard speed != nil, !userPaused else { return }
        run.append(fix)
        // Keep the fix at or before the cutoff too: a window can start between it and the next.
        let keep = fix.t - 2 * Self.maxSpeedWindows.long
        if let firstKept = run.lastIndex(where: { $0.t <= keep }), firstKept > 0 {
            run.removeFirst(firstKept)
        }
        let profile = SpeedProfile(run)
        // Windows that end since the previous fix in the run.
        let segment = profile.t.count - 2
        for (window, keyPath) in [
            (Self.maxSpeedWindows.short, \SessionEngine.best2s), (Self.maxSpeedWindows.long, \.best10s),
        ] {
            guard
                let candidate = profile.bestWindow(
                    window, endingInSegment: segment, maxGap: min(window, Self.maxObservedGap))
            else { continue }
            if let best = self[keyPath: keyPath], !(best.mean < candidate.speed) { continue }
            self[keyPath: keyPath] = (candidate.speed, candidate.range)
        }
    }

    /// Ends the run of readings the max-speed windows and speedsurfing categories use.
    private mutating func breakRun() {
        run.removeAll(keepingCapacity: true)
        categoryTracker?.breakRun()
    }

    private mutating func appendRecent(_ fix: GPSFix) {
        recent.append(fix)
        // Keep the fix at or before the cutoff too: a window can start between it and the next.
        let keep = fix.t - 2 * Self.maxSpeedWindows.long
        if let firstKept = recent.lastIndex(where: { $0.t <= keep }), firstKept > 0 {
            recent.removeFirst(firstKept)
        }
    }

    // MARK: - Transport

    private var checkpointNow: Checkpoint {
        Checkpoint(
            since: lastAccepted?.t ?? latestTime, movingTime: movingTime, distance: distance,
            underWayTime: underWayTime, noSpeedTime: noSpeedTime, best2s: best2s, best10s: best10s)
    }

    /// Keeps the checkpoints a vehicle leg or portage rolls back to, after a fix has been
    /// accounted.
    private mutating func recordCheckpoint(_ fix: GPSFix, speed: Double?) {
        let portage = profile.activity?.detectsPortage == true
        guard profile.transport != nil || portage else { return }
        // An anchor does not move the checkpoint: a vehicle leg can run through a GPS gap
        // (a tunnel), and the rollback must still reach the stop before it.
        let now = checkpointNow
        let stoppedBelow = profile.transport?.stoppedBelow ?? Transport.Config().stoppedBelow
        if transportCheckpoint == nil || (speed.map { $0 < stoppedBelow } ?? false) {
            transportCheckpoint = now
        }
        transportHistory.append(now)
        let span = profile.transport.map { $0.lookback + $0.after + $0.maxGap } ?? 0
        let keep = fix.t - max(span, portage ? Self.portageHistory : 0)
        if let firstKept = transportHistory.firstIndex(where: { $0.since >= keep }), firstKept > 0 {
            transportHistory.removeFirst(firstKept)
        }
        transportResumeFixes.removeAll { $0 < keep }
    }

    /// A pause dated back to `mark` took away what came after it, which checkpoints taken
    /// since then (before the pause was confirmed) still count: a leg rolled back to one
    /// would restore it.
    private mutating func restateCheckpoints(pausedFrom mark: Mark) {
        func restate(_ checkpoint: inout Checkpoint) {
            guard checkpoint.since >= mark.since else { return }
            checkpoint.movingTime = mark.movingTime
            checkpoint.distance = mark.distance
            checkpoint.underWayTime = mark.underWayTime
            checkpoint.noSpeedTime = mark.noSpeedTime
        }
        for index in transportHistory.indices { restate(&transportHistory[index]) }
        if var checkpoint = transportCheckpoint {
            restate(&checkpoint)
            transportCheckpoint = checkpoint
        }
    }

    /// A resume dated back credits the intervals since, which checkpoints taken in the
    /// pause (with its totals) leave out: a leg rolled back to one would lose them.
    private mutating func creditCheckpoints(_ intervals: [MovementInterval]) {
        guard !intervals.isEmpty else { return }
        func credit(_ checkpoint: inout Checkpoint) {
            for interval in intervals where interval.elapsedRange.upperBound <= checkpoint.since {
                checkpoint.movingTime += interval.duration
                checkpoint.distance += interval.distance
                if interval.underWay == true {
                    checkpoint.underWayTime += interval.duration
                } else if interval.underWay == nil {
                    checkpoint.noSpeedTime += interval.duration
                }
            }
        }
        for index in transportHistory.indices { credit(&transportHistory[index]) }
        if var checkpoint = transportCheckpoint {
            credit(&checkpoint)
            transportCheckpoint = checkpoint
        }
    }

    /// How far back a portage can be dated, s: well past the strikes needed to confirm one.
    static let portageHistory = 75.0

    /// Watches for a vehicle leg after a fix has been accounted. Returns true when this fix
    /// confirmed one, which rolls the session back to the last slow fix.
    private mutating func checkTransport(_ fix: GPSFix, speed: Double?, isAnchor: Bool) -> Bool {
        guard let config = profile.transport else { return false }
        guard let speed, speed > config.above else {
            transportRunStart = nil
            return false
        }
        // The hold only counts time it observed.
        if isAnchor || transportRunLast.map({ fix.t - $0 > config.maxGap }) ?? true { transportRunStart = nil }
        let runStart = transportRunStart ?? fix.t
        transportRunStart = runStart
        transportRunLast = fix.t
        guard fix.t - runStart >= config.after else { return false }
        var checkpoint = transportCheckpoint ?? lapStartCheckpoint
        if checkpoint.since < runStart - config.lookback,
            let bounded = transportHistory.first(where: { $0.since >= runStart - config.lookback })
        {
            checkpoint = bounded
        }
        startLeg(from: checkpoint, portage: false)
        return true
    }

    private var lapStartCheckpoint: Checkpoint {
        Checkpoint(
            since: lapStart.since, movingTime: lapStart.movingTime, distance: lapStart.distance,
            underWayTime: lapStart.underWayTime, noSpeedTime: lapStart.noSpeedTime, best2s: nil, best10s: nil)
    }

    /// Watches for a portage (docs/metrics.md "Portage"): walking, from regular foot strikes,
    /// at a walking speed. Returns true when this fix confirmed one, which rolls the session
    /// back to the fix before the first strike, as for a vehicle leg.
    private mutating func checkPortage(_ fix: GPSFix, speed: Double?) -> Bool {
        guard let rules = profile.activity, rules.detectsPortage, mode != .manuallyPaused,
            let walkStart = walking?.walkingSince(at: fix.t), let speed, rules.walkingSpeed.contains(speed)
        else { return false }
        let checkpoint =
            transportHistory.last(where: { $0.since <= walkStart }) ?? transportHistory.first ?? lapStartCheckpoint
        startLeg(from: checkpoint, portage: true)
        return true
    }

    /// Rolls back to `checkpoint` (never past the start of the current lap, so closed laps
    /// keep their totals), and pauses until the vehicle stops or the walk ends.
    private mutating func startLeg(from checkpoint: Checkpoint, portage: Bool) {
        let data: [String: JSONValue] = portage ? ["auto": true, "portage": true] : ["auto": true, "transport": true]
        transportHistory.removeAll(keepingCapacity: true)
        let since = max(checkpoint.since, lapStart.since)
        let target =
            lapStart.since > checkpoint.since
            ? (lapStart.movingTime, lapStart.distance, lapStart.underWayTime, lapStart.noSpeedTime)
            : (checkpoint.movingTime, checkpoint.distance, checkpoint.underWayTime, checkpoint.noSpeedTime)
        // Whatever the mode now: a manual pause tapped in the vehicle before the leg was
        // confirmed must not keep the driving counted before it.
        let countedSince = movingTime > target.0 || distance > target.1
        movingTime = target.0
        distance = target.1
        underWayTime = target.2
        noSpeedTime = target.3
        rollBackMovement(to: since)
        if countedSince || mode == .moving {
            // An auto-resume at or after the checkpoint was the vehicle setting off: the
            // earlier pause simply continues. Otherwise the session pauses there.
            if let last = generatedEvents.last, last.type == .resume, last.data?["auto"] == .bool(true),
                last.t >= since
            {
                generatedEvents.removeLast()
            } else {
                generatedEvents.append(SessionEvent(t: since, type: .pause, data: data))
            }
        }
        // A manual resume inside the rolled-back leg would reopen it for everything that
        // reads pause and resume events (heart-rate zones, strokes): pause again at the
        // fix after it, where the engine's own accounting restarted.
        for resumed in transportResumeFixes where resumed > since {
            generatedEvents.append(SessionEvent(t: resumed, type: .pause, data: data))
        }
        transportResumeFixes.removeAll(keepingCapacity: true)
        if mode == .moving { mode = .autoPaused }
        slow = nil
        fast = nil
        slowDuringRhythm.removeAll()
        // Max speeds leave out the whole leg, including the part before the speed limit
        // was crossed (heart rate leaves the leg out through `autoPausedIntervals`).
        best2s = checkpoint.best2s
        best10s = checkpoint.best10s
        transportSince = since
        legIsPortage = portage
        transportRunStart = nil
        autoPausedSince = since
        recentSteps.removeAll(keepingCapacity: true)
    }

    /// A fix while in a vehicle or on a portage (its speed already the trusted one): nothing counts until one is slower than
    /// `stoppedBelow`, or the walk has ended.
    private mutating func continueTransport(_ fix: GPSFix) {
        guard let since = transportSince else { return }
        let speed = fix.speed
        let ended =
            legIsPortage
            ? walking?.walkingSince(at: fix.t) == nil
            : speed.map { $0 < (profile.transport?.stoppedBelow ?? Transport.Config().stoppedBelow) } ?? false
        guard ended else {
            // Shown as the current speed, but never part of a max-speed window.
            if speed != nil { appendRecent(fix) }
            return
        }
        closedTransportIntervals.append(since...fix.t)
        if legIsPortage { closedPortageIntervals.append(since...fix.t) }
        let data: [String: JSONValue] =
            legIsPortage ? ["auto": true, "portage": true] : ["auto": true, "transport": true]
        transportSince = nil
        legIsPortage = false
        // Windows restart here, so none spans the leg. While manually paused they
        // restart at the first fix after the resume instead.
        recent = [fix]
        breakRun()
        if mode != .manuallyPaused { run = [fix] }
        if mode == .autoPaused, !profile.autoPause.enabled {
            mode = .moving
            generatedEvents.append(SessionEvent(t: fix.t, type: .resume, data: data))
        }
        slow = nil
        fast = nil
        slowDuringRhythm.removeAll()
        autoPausedSince = fix.t
        recentSteps.removeAll(keepingCapacity: true)
        transportCheckpoint = checkpointNow
    }

    private var currentSpeed: Double? {
        // A stale speed is worse than none: blank it when the GPS has gone quiet.
        guard let last = recent.last, latestTime - last.t <= Self.staleSpeedAfter else { return nil }
        let window = recent.filter { last.t - $0.t < Self.currentSpeedWindow }.compactMap(\.speed)
        return window.isEmpty ? nil : window.reduce(0, +) / Double(window.count)
    }

    // MARK: - Heart rate

    /// A reading this old cannot be reclassified: no pause, resume or leg is dated back
    /// this far, s.
    static let heartRateSettleTime = 300.0

    private mutating func ingestHeartRate(_ sample: HRSample) {
        guard sample.bpm.isFinite, sample.bpm > 0 else { return }
        heartRate = sample
        // Average and max are over moving time (docs/metrics.md "Heart rate"), which pauses
        // and legs dated back can still change, so readings are kept and classified when
        // read, until they settle.
        if let last = heartRates.last, sample.t < last.t {
            let index = heartRates.firstIndex { $0.t > sample.t } ?? heartRates.endIndex
            if index < settledHeartRates {
                if !Self.contains(movingTimeGaps, sample.t) { add(sample.bpm, to: &settledHeartRate) }
                return
            }
            heartRates.insert(sample, at: index)
        } else {
            heartRates.append(sample)
        }
    }

    private mutating func settleHeartRates() {
        let before = latestTime - Self.heartRateSettleTime
        guard settledHeartRates < heartRates.count, heartRates[settledHeartRates].t < before else { return }
        let gaps = movingTimeGaps
        while settledHeartRates < heartRates.count, heartRates[settledHeartRates].t < before {
            let reading = heartRates[settledHeartRates]
            if !Self.contains(gaps, reading.t) { add(reading.bpm, to: &settledHeartRate) }
            settledHeartRates += 1
        }
        if settledHeartRates > 4_096 {
            heartRates.removeFirst(settledHeartRates)
            settledHeartRates = 0
        }
    }

    private func add(_ bpm: Double, to total: inout (sum: Double, count: Int, max: Double?)) {
        total.sum += bpm
        total.count += 1
        total.max = Swift.max(total.max ?? bpm, bpm)
    }

    /// Average and max heart rate over moving time.
    private var heartRateOverMovingTime: (average: Double?, max: Double?) {
        var total = settledHeartRate
        if settledHeartRates < heartRates.count {
            let gaps = movingTimeGaps
            for reading in heartRates[settledHeartRates...] where !Self.contains(gaps, reading.t) {
                add(reading.bpm, to: &total)
            }
        }
        return (total.count > 0 ? total.sum / Double(total.count) : nil, total.max)
    }

    /// Manual pauses, auto-pauses and legs so far, in time order (may overlap).
    private var movingTimeGaps: [ClosedRange<Double>] {
        var manual: [ClosedRange<Double>] = []
        var pausedSince: Double?
        for event in userPauseEvents {
            switch event.type {
            case .pause: if pausedSince == nil { pausedSince = event.t }
            case .resume:
                if let since = pausedSince { manual.append(since...max(since, event.t)) }
                pausedSince = nil
            case .stop:
                // A pause the stop ends takes in a reading at the stop itself.
                if let since = pausedSince { manual.append(since...Double.infinity) }
                pausedSince = nil
            default: break
            }
        }
        if let since = pausedSince { manual.append(since...Double.infinity) }
        let auto = autoPausedIntervals.map { $0.upperBound == stoppedWhileAutoPaused ? $0.lowerBound...Double.infinity : $0 }
        return (manual + auto).sorted { $0.lowerBound < $1.lowerBound }
    }

    /// Whether `t` is in one of `gaps`: from its start, not at its end.
    private static func contains(_ gaps: [ClosedRange<Double>], _ t: Double) -> Bool {
        gaps.contains { $0.lowerBound <= t && t < $0.upperBound }
    }

    // MARK: - Events

    private mutating func ingestEvent(_ event: SessionEvent) {
        if event.type == .pause || event.type == .resume || event.type == .stop { userPauseEvents.append(event) }
        if event.type == .pause || event.type == .resume { latestPauseEvent = max(latestPauseEvent, event.t) }
        switch event.type {
        case .pause:
            sailingTracker?.breakRun()
            // Max speeds leave out what the user paused, as distance and time do.
            breakRun()
            mode = .manuallyPaused
            slow = nil
            fast = nil
            slowDuringRhythm.removeAll()
            autoPausedSince = nil
            recentSteps.removeAll(keepingCapacity: true)
        case .resume:
            sailingTracker?.breakRun()
            // At a cut boundary there is no pre-pause fix to disconnect in this span.
            if mode == .manuallyPaused, event.t != retainedSpanStart { intervalBroken = true }
            if let since = transportSince {
                // The user's resume ends a vehicle leg, as it ends any pause, so the events
                // say what the engine counts. A vehicle still going is confirmed again from
                // the next fix, which starts a new interval and a new checkpoint.
                closedTransportIntervals.append(since...max(since, event.t))
                if legIsPortage { closedPortageIntervals.append(since...max(since, event.t)) }
                transportSince = nil
                legIsPortage = false
                transportRunStart = nil
                transportCheckpoint = nil
                recent.removeAll(keepingCapacity: true)
                breakRun()
                if event.t != retainedSpanStart { intervalBroken = true }
            }
            if mode != .moving { mode = .moving }
            autoPausedSince = nil
            recentSteps.removeAll(keepingCapacity: true)
            if profile.transport != nil || profile.activity?.detectsPortage == true { awaitingResumeFix = true }
            slow = nil
            fast = nil
            slowDuringRhythm.removeAll()
        case .lap:
            closeLap(at: event.t, isAuto: false)
        case .stop:
            sailingTracker?.finish(at: event.t)
            if mode == .autoPaused || transportSince != nil { stoppedWhileAutoPaused = event.t }
            finished = true
        default:
            break
        }
    }

    /// A lap closes immediately, before its final GPS interval may be known. When
    /// the analyzer credits that interval, assign its time and distance by overlap.
    private mutating func allocateAcrossLaps(_ interval: MovementInterval) {
        let start = interval.elapsedRange.lowerBound
        let end = interval.elapsedRange.upperBound
        guard start < lapStart.since else { return }
        for index in laps.indices.reversed() {
            let lap = laps[index]
            guard lap.end > start else { break }
            let overlap = min(lap.end, end) - max(lap.start, start)
            if overlap > 0 {
                laps[index].movingTime += overlap
                laps[index].distance += interval.distance(over: overlap)
            }
        }
        let beforeCurrent = min(lapStart.since, end) - start
        lapStart.movingTime += beforeCurrent
        lapStart.distance += interval.distance(over: beforeCurrent)
        lapStart.autoLapOrigin += interval.distance(over: beforeCurrent)
        if interval.underWay == true {
            lapStart.underWayTime += beforeCurrent
        } else if interval.underWay == nil {
            lapStart.noSpeedTime += beforeCurrent
        }
    }

    /// A rollback clamped to a lap boundary keeps the portion already credited to
    /// the closed lap, even when the boundary falls inside an accepted step.
    private mutating func rollBackMovement(to time: Double) {
        // The totals are back to what they were at `time` (the callers set them first).
        settledLog.removeAll { $0.through > time }
        settledLog.append(SettledTotals(through: time, movingTime: movingTime, distance: distance))
        // How many intervals stay as they were: the distance bests go back to before the rest.
        var kept = movementIntervals?.count ?? 0
        defer {
            if kept < distanceBestsRead { distanceBestsChangedFrom = min(distanceBestsChangedFrom ?? kept, kept) }
            // Never expected (the settled bests stop at the floor, which no rollback passes);
            // if it happens, they start over rather than keep a step the totals dropped.
            if kept < settledDistanceBestsRead, settledDistanceBests != nil {
                settledDistanceBests = PaddlingDistanceBestTracker()
                settledDistanceBestsRead = 0
            }
        }
        while let last = movementIntervals?.last, last.elapsedRange.upperBound > time {
            movementIntervals?.removeLast()
            kept -= 1
            let start = last.elapsedRange.lowerBound
            if start < time {
                movementIntervals?.append(
                    MovementInterval(
                        elapsedRange: start...time, distance: last.distance(over: time - start),
                        underWay: last.underWay, sourceDuration: last.sourceDuration))
                break
            }
        }
    }

    private mutating func closeLap(at t: Double, isAuto: Bool) {
        laps.append(lap(endingAt: t, isAuto: isAuto))
        if !isAuto { autoLapsSinceManual = 0 }
        lapStart = LapStart(
            since: t, movingTime: movingTime, distance: distance, underWayTime: underWayTime,
            noSpeedTime: noSpeedTime,
            autoLapOrigin: isAuto ? lapStart.autoLapOrigin : distance)
        if isAuto { generatedEvents.append(SessionEvent(t: t, type: .lap, data: ["auto": true])) }
    }

    private func lap(endingAt t: Double, isAuto: Bool) -> Lap {
        Lap(
            index: laps.count + 1, start: lapStart.since, end: max(t, lapStart.since),
            movingTime: max(0, movingTime - lapStart.movingTime), distance: max(0, distance - lapStart.distance),
            isAuto: isAuto)
    }
}
