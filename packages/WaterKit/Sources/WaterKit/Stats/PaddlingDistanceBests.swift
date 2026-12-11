// Paddling distance bests (docs/metrics.md "Paddling distance bests"): the shortest time to
// cover 500 m, 1 km and 5 km, over the same accepted, observed moving steps as the 1 km
// replay splits. Live and replay run the same tracker over the engine's steps, so a best
// set during a session is the one session detail shows.

/// The fastest span of one distance, on the session clock. Values stay in metres and
/// seconds regardless of the display units.
public struct PaddlingDistanceBest: Sendable, Hashable {
    /// m: 500, 1000 or 5000.
    public var distance: Double
    /// Elapsed time over the span, s. A span never includes a pause or a gap, so this is
    /// also its moving time.
    public var time: Double
    /// The span's bounds, s since session start. Either may fall inside a step.
    public var range: ClosedRange<Double>

    public init(distance: Double, time: Double, range: ClosedRange<Double>) {
        self.distance = distance
        self.time = time
        self.range = range
    }

    /// Distance over time, m/s.
    public var averageSpeed: Double { distance / time }
}

/// The paddling distance bests of one session. A best is nil until the session has a
/// stretch of that length without a break.
public struct PaddlingDistanceBests: Sendable, Hashable {
    /// The distances tracked, m.
    public static let distances: [Double] = [500, 1000, 5000]

    public var best500m: PaddlingDistanceBest?
    public var best1km: PaddlingDistanceBest?
    public var best5km: PaddlingDistanceBest?

    public init(
        best500m: PaddlingDistanceBest? = nil, best1km: PaddlingDistanceBest? = nil,
        best5km: PaddlingDistanceBest? = nil
    ) {
        self.best500m = best500m
        self.best1km = best1km
        self.best5km = best5km
    }

    /// The bests in `distances` order, with the distance each is for.
    public var all: [(distance: Double, best: PaddlingDistanceBest?)] {
        [(500, best500m), (1000, best1km), (5000, best5km)]
    }

    /// Whether every best is nil.
    public var isEmpty: Bool { best500m == nil && best1km == nil && best5km == nil }

    /// The bests over `intervals`, in time order (for tests and replay).
    static func compute(_ intervals: [SessionEngine.MovementInterval]) -> PaddlingDistanceBests {
        var tracker = PaddlingDistanceBestTracker()
        for interval in intervals { tracker.add(interval) }
        return tracker.bests
    }
}

/// Finds the distance bests over a stream of moving steps.
///
/// Within a step distance grows linearly with time, as the replay splits assume. A span
/// may start and end inside a step, so the time over a fixed distance D is piecewise
/// linear in where the span starts, and the shortest is at a span that starts or ends at a
/// step boundary: the tracker tries both, with two pointers per distance, so each step costs
/// O(1) amortized. A span never crosses a break: two steps that do not meet (a pause, an
/// auto-pause, a GPS gap or re-anchor, a vehicle leg or a trim cut leaves time out between
/// them), or a step longer than `maxStep` (left out, as the replay route leaves it out).
/// Exact ties keep the earlier span.
struct PaddlingDistanceBestTracker: Sendable {
    /// Steps longer than this are left out, as replay splits leave them out, s.
    static let maxStep = SessionReplayTimeline.maxRouteGap
    /// Boundary times this close are the same instant (they are copies of one value).
    static let contact = 1e-9

    /// Cumulative distance and time at each step boundary of the current run, from its start.
    private var distances: [Double] = []
    private var times: [Double] = []
    /// Index of `distances[0]` in the whole run, so trimmed points keep their pointers.
    private var base = 0
    private var searches: [Search]
    private(set) var bests = PaddlingDistanceBests()

    /// One target distance's pointers, as indexes into the whole run.
    private struct Search: Sendable {
        let distance: Double
        /// Next boundary to try as a span start.
        var nextStart = 0
        /// For the start pointer: the first boundary that may be the end.
        var endCursor = 0
        /// For boundaries tried as span ends: the last boundary that may be the start.
        var startCursor = 0
        /// Next boundary to try as a span end.
        var nextEnd = 0
        var best: PaddlingDistanceBest?
    }

    init(distances: [Double] = PaddlingDistanceBests.distances) {
        searches = distances.map { Search(distance: $0) }
    }

    mutating func add(_ interval: SessionEngine.MovementInterval) {
        let start = interval.elapsedRange.lowerBound
        let end = interval.elapsedRange.upperBound
        guard start.isFinite, end.isFinite, end > start, interval.distance.isFinite, interval.distance >= 0 else {
            breakRun()
            return
        }
        guard interval.sourceDuration <= Self.maxStep else {
            breakRun()
            return
        }
        if let last = times.last, abs(start - last) > Self.contact {
            breakRun()
        }
        if times.isEmpty {
            distances = [0]
            times = [start]
            base = 0
        }
        distances.append((distances.last ?? 0) + interval.distance)
        times.append(end)
        var updated = searches
        for index in updated.indices { advance(&updated[index]) }
        searches = updated
        bests = PaddlingDistanceBests(
            best500m: best(of: 500), best1km: best(of: 1000), best5km: best(of: 5000))
        trim()
    }

    /// Ends the current run: no span reaches across what comes next.
    mutating func breakRun() {
        distances.removeAll(keepingCapacity: true)
        times.removeAll(keepingCapacity: true)
        base = 0
        for index in searches.indices {
            searches[index] = Search(distance: searches[index].distance, best: searches[index].best)
        }
    }

    private func distance(_ index: Int) -> Double { distances[index - base] }
    private func time(_ index: Int) -> Double { times[index - base] }
    private var count: Int { base + distances.count }

    /// Time at cumulative distance `d`, between boundaries `i` and `i + 1` (d_i <= d <= d_i+1).
    private func interpolated(_ d: Double, from i: Int) -> Double {
        let (d0, d1) = (distance(i), distance(i + 1))
        guard d1 > d0 else { return time(i + 1) }
        return time(i) + (time(i + 1) - time(i)) * (d - d0) / (d1 - d0)
    }

    private func best(of distance: Double) -> PaddlingDistanceBest? {
        searches.first { $0.distance == distance }?.best
    }

    private func advance(_ search: inout Search) {
        let target = search.distance
        guard let total = distances.last else { return }
        // Spans ending at a boundary: start at the last boundary at or before end − D (the
        // latest time at that distance, so a standstill there is left out).
        while search.nextEnd < count {
            let end = search.nextEnd
            let from = distance(end) - target
            guard from >= 0 else {
                search.nextEnd += 1
                continue
            }
            while search.startCursor + 1 < count, distance(search.startCursor + 1) <= from {
                search.startCursor += 1
            }
            let i = search.startCursor
            let startTime = distance(i) == from || i + 1 >= count ? time(i) : interpolated(from, from: i)
            consider(&search, start: startTime, end: time(end))
            search.nextEnd += 1
        }
        // Spans starting at a boundary: end at the first boundary at or after start + D (the
        // earliest time at that distance), once the run has reached it.
        while search.nextStart < count {
            let start = search.nextStart
            let to = distance(start) + target
            guard to <= total else { break }
            search.endCursor = max(search.endCursor, start)
            while distance(search.endCursor) < to { search.endCursor += 1 }
            let j = search.endCursor
            let endTime = distance(j) == to || j == 0 ? time(j) : interpolated(to, from: j - 1)
            consider(&search, start: time(start), end: endTime)
            search.nextStart += 1
        }
    }

    private func consider(_ search: inout Search, start: Double, end: Double) {
        let elapsed = end - start
        guard elapsed > 0, elapsed.isFinite else { return }
        if let best = search.best {
            // Exact ties (within rounding) keep the earlier span.
            let tolerance = Self.contact * max(1, best.time)
            guard elapsed < best.time - tolerance || (abs(elapsed - best.time) <= tolerance && start < best.range.lowerBound)
            else { return }
        }
        search.best = PaddlingDistanceBest(distance: search.distance, time: elapsed, range: start...end)
    }

    /// Drops boundaries no pointer needs any more.
    private mutating func trim() {
        let needed = searches.map { min($0.startCursor, $0.nextStart, $0.endCursor) }.min() ?? count
        let drop = needed - base
        guard drop > 1_024, drop * 2 > distances.count else { return }
        distances.removeFirst(drop)
        times.removeFirst(drop)
        base = needed
    }
}
