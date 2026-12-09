// Run callouts (docs/metrics.md, "Run callouts"): at the end of each windsurfing run, a
// haptic and a sentence with the run's top speed and the session's 10 s best. The runs are
// the speed categories' own (`SpeedCategories.runs`), found live by the same tracker that
// session detail replays, so a callout's run is the run session detail has.

/// Bests from outside the session that a run also counts as beaten, m/s: the seam for
/// all-time records (#249). Nil is nothing to beat.
public struct RunCalloutBests: Sendable, Hashable {
    /// A run whose top (best 2 s) is faster than this is a new best.
    public var twoSecond: Double?
    /// A 10 s best that rises above this is a new best.
    public var tenSecond: Double?

    public init(twoSecond: Double? = nil, tenSecond: Double? = nil) {
        self.twoSecond = twoSecond
        self.tenSecond = tenSecond
    }

    public static let none = RunCalloutBests()
}

/// One run called out.
public struct RunCallout: Sendable, Hashable {
    /// 1 for the first run called out in the session.
    public var number: Int
    public var run: SpeedRun
    /// The session's best 10 s as of the run's end (from windows that ended by then), m/s;
    /// not a later one set while the end waited to be confirmed.
    public var sessionBest10s: Double?
    /// The run's top beat the best 2 s before it.
    public var isNewBest2s: Bool
    /// The session's 10 s best rose above the best before it.
    public var isNewBest10s: Bool

    public init(number: Int, run: SpeedRun, sessionBest10s: Double?, isNewBest2s: Bool, isNewBest10s: Bool) {
        self.number = number
        self.run = run
        self.sessionBest10s = sessionBest10s
        self.isNewBest2s = isNewBest2s
        self.isNewBest10s = isNewBest10s
    }

    /// The run's top speed (best 2 s), m/s.
    public var top: Double { run.top.speed }
    /// Either best was beaten: the distinct haptic, and "New best" first.
    public var isNewBest: Bool { isNewBest2s || isNewBest10s }
}

/// Turns the live engine's finished runs into callouts for one windsurfing recording. Feed
/// it every snapshot (`update(_:)`), so it sees each session best as it is set, with the
/// end of its window; it returns the runs that ended since the last one.
///
/// A run is called out when it has a 10 s window (as 5 × 10 s counts runs) and its top
/// reaches `minimumTop` (the planing speed), so getting going, slogging and a fall are
/// quiet. Each run is judged on its own span, never on bests set after it ended (a turn is
/// confirmed a fix or more later, and the next run may set a best meanwhile): it is a new
/// best when its top beats the session's best 2 s from windows that ended by the run's
/// start, or the session's best 10 s from windows that ended by its end beats the one by
/// its start, or either beats `bestsToBeat`. The first run called out has no session best
/// to beat.
public struct RunCallouts: Sendable {
    /// A run whose top is slower than this is not called out, m/s.
    public let minimumTop: Double
    /// Bests from outside the session (all-time records) that also count when beaten.
    public var bestsToBeat: RunCalloutBests
    /// Runs called out so far.
    public private(set) var count = 0
    /// Finished runs already looked at.
    private var seen = 0
    /// The session's best 2 s and 10 s each time it rose, with the end of its window, oldest
    /// first; entries older than the latest that ended by the last run looked at are dropped.
    private var history2s: [(speed: Double, end: Double)] = []
    private var history10s: [(speed: Double, end: Double)] = []

    public init(minimumTop: Double, bestsToBeat: RunCalloutBests = .none) {
        self.minimumTop = minimumTop
        self.bestsToBeat = bestsToBeat
    }

    /// Whether `run` is called out.
    public func qualifies(_ run: SpeedRun) -> Bool {
        run.best10s != nil && run.top.speed.isFinite && run.top.speed >= minimumTop
    }

    /// The runs that ended since the last snapshot, as callouts, oldest first (normally
    /// none or one; a turn confirmed by a stop ends two at once).
    public mutating func update(_ metrics: LiveMetrics) -> [RunCallout] {
        Self.record(metrics.maxSpeed2s, end: metrics.maxSpeed2sRange?.upperBound ?? metrics.elapsed, in: &history2s)
        Self.record(metrics.maxSpeed10s, end: metrics.maxSpeed10sRange?.upperBound ?? metrics.elapsed, in: &history10s)
        guard let runs = metrics.speedCategories?.runs, runs.count > seen else { return [] }
        var callouts: [RunCallout] = []
        for run in runs[seen...] where qualifies(run) {
            // Only once a run has been called out is there a session best worth beating.
            let before2s = Self.best(by: run.start, in: &history2s)
            let before10s = Self.best(by: run.start, in: &history10s)
            // The 10 s best as of this run's end. A 10 s window ending inside the run is its
            // own (a window across the turn before it included), so a rise counts once.
            let atEnd10s = Self.best(by: run.end, in: &history10s) ?? run.best10s?.speed
            let new2s = Self.beats(run.top.speed, [count > 0 ? before2s : nil, bestsToBeat.twoSecond])
            let new10s =
                atEnd10s.map { Self.beats($0, [count > 0 ? before10s : nil, bestsToBeat.tenSecond]) } ?? false
            count += 1
            callouts.append(
                RunCallout(
                    number: count, run: run, sessionBest10s: atEnd10s, isNewBest2s: new2s, isNewBest10s: new10s))
        }
        seen = runs.count
        return callouts
    }

    /// Relative margin that keeps a best equal to the one before (the same window, summed
    /// again) from counting as beating it.
    static let rounding = 1e-9

    /// Notes the session's best when it rose.
    private static func record(_ speed: Double?, end: Double, in history: inout [(speed: Double, end: Double)]) {
        guard let speed, speed.isFinite, speed > history.last?.speed ?? -.infinity else { return }
        history.append((speed, end))
    }

    /// The session's best from windows that ended by `time`, dropping entries no later query
    /// needs: runs come in time order, and each is asked at its start, then its end.
    private static func best(by time: Double, in history: inout [(speed: Double, end: Double)]) -> Double? {
        guard let index = history.lastIndex(where: { $0.end <= time + 1e-9 }) else { return nil }
        history.removeFirst(index)
        return history[0].speed
    }

    /// Whether `speed` beats the fastest of `bests`; false when there is none.
    private static func beats(_ speed: Double, _ bests: [Double?]) -> Bool {
        guard let best = bests.compactMap({ $0 }).filter(\.isFinite).max(), speed.isFinite else { return false }
        return speed > best * (1 + rounding)
    }
}
