import Foundation

/// A windowed best speed and the time span it covers, in seconds since session start.
public struct SpeedBest: Sendable, Hashable {
    /// Mean Doppler speed over the span, m/s.
    public var speed: Double
    /// The span's bounds. Either may fall between fixes.
    public var range: ClosedRange<Double>

    public init(speed: Double, range: ClosedRange<Double>) {
        self.speed = speed
        self.range = range
    }
}

/// A finished windsurfing run (docs/metrics.md "Runs") with a 2 s window inside it.
public struct SpeedRun: Sendable, Hashable {
    /// Where the run began: the end of the run before it, or the first fix, s since session start.
    public var start: Double
    /// Where it ended: the fix of the turn or the stop, s since session start.
    public var end: Double
    /// The run's top speed: its best 2 s mean, with the session max speed's rules, wholly inside it.
    public var top: SpeedBest
    /// Its best 10 s, wholly inside it; nil when it has no 10 s window.
    public var best10s: SpeedBest?

    public init(start: Double, end: Double, top: SpeedBest, best10s: SpeedBest? = nil) {
        self.start = start
        self.end = end
        self.top = top
        self.best10s = best10s
    }
}

/// Speedsurfing categories (docs/PLAN.md §5, "Windsurfing / wing"; docs/metrics.md
/// "Windsurf speed categories"). Every value comes from Doppler speed, m/s. A category
/// is nil until the session has a span that qualifies. These are personal bests, not
/// certified records.
public struct SpeedCategories: Sendable, Hashable {
    /// Best 2 s mean; the same value as `LiveMetrics.maxSpeed2s`.
    public var peak2s: SpeedBest?
    /// Best 10 s mean; the same value as `LiveMetrics.maxSpeed10s`.
    public var best10s: SpeedBest?
    /// Mean of the best 10 s of each of the five fastest runs (docs/metrics.md "Runs").
    public var best5x10s: Double?
    /// The five windows behind `best5x10s`, one per run, in time order; empty until there are five.
    public var best5x10sRanges: [ClosedRange<Double>]
    /// Fastest 100 m, 500 m and nautical mile (1852 m) of Doppler distance.
    public var best100m: SpeedBest?
    public var best500m: SpeedBest?
    public var nauticalMile: SpeedBest?
    /// Best 1 hour mean.
    public var hour: SpeedBest?
    /// Fastest 250–500 m out and back through one turn, ending within 50 m of its start.
    public var alpha500: SpeedBest?
    /// Finished runs with a 2 s window, in time order; the run going on is not among them.
    /// Live, a run appears when its end is known: at a stop, or when the next reliable
    /// course confirms a turn. Run callouts (docs/metrics.md) read them.
    public var runs: [SpeedRun]

    public init(
        peak2s: SpeedBest? = nil, best10s: SpeedBest? = nil, best5x10s: Double? = nil,
        best5x10sRanges: [ClosedRange<Double>] = [], best100m: SpeedBest? = nil, best500m: SpeedBest? = nil,
        nauticalMile: SpeedBest? = nil, hour: SpeedBest? = nil, alpha500: SpeedBest? = nil, runs: [SpeedRun] = []
    ) {
        self.peak2s = peak2s
        self.best10s = best10s
        self.best5x10s = best5x10s
        self.best5x10sRanges = best5x10sRanges
        self.best100m = best100m
        self.best500m = best500m
        self.nauticalMile = nauticalMile
        self.hour = hour
        self.alpha500 = alpha500
        self.runs = runs
    }

    /// The categories stored in the track summary, keyed as in docs/metrics.md, m/s.
    /// The 2 s and 10 s categories are the summary's `maxSpeed2s` and `maxSpeed10s`.
    public var summaryFields: [String: Double] {
        let fields: [(String, Double?)] = [
            ("best5x10s", best5x10s), ("best100m", best100m?.speed), ("best500m", best500m?.speed),
            ("bestNauticalMile", nauticalMile?.speed), ("best1h", hour?.speed), ("alpha500", alpha500?.speed),
        ]
        return fields.reduce(into: [:]) { result, field in
            if let value = field.1, value.isFinite { result[field.0] = value }
        }
    }

    /// Run fixes through the tracker without the live engine's GPS cleaning, for tests.
    /// Sessions use `SessionReplay`, whose engine filters fixes first. Fixes are used in
    /// time order; ones without a usable speed are skipped. `peak2s` and `best10s` use the
    /// same definitions as the session's max speeds.
    static func analyze(_ fixes: [GPSFix]) -> SpeedCategories {
        let usable = fixes.filter { fix in fix.speed.map { $0.isFinite && $0 >= 0 } ?? false }
            .sorted { $0.t < $1.t }
        var tracker = SpeedCategoryTracker()
        for fix in usable {
            tracker.ingest(
                t: fix.t, speed: fix.speed ?? 0, latitude: fix.latitude, longitude: fix.longitude,
                course: fix.course, courseAccuracy: fix.courseAccuracy)
        }
        var categories = tracker.categories
        // The same arithmetic as the engine's max speeds, so the values match exactly.
        let profile = SpeedProfile(usable)
        categories.peak2s = profile.bestWindow(2)
        categories.best10s = profile.bestWindow(SpeedCategoryTracker.tenSecondWindow)
        return categories
    }
}

/// Exact window searches over Doppler speed that is linear between fixes.
///
/// A best window may start and end anywhere, not only at fixes. Between breakpoints
/// (where neither edge crosses a fix) the mean over a fixed time is quadratic in the end
/// time, and the time over a fixed distance is smooth with one turning point, so the best
/// is at a breakpoint or where the speeds at the two edges are equal.
enum LinearSpeed {
    /// Speed at `time` within segment i, [t[i], t[i+1]].
    static func value(_ t: [Double], _ v: [Double], segment i: Int, at time: Double) -> Double {
        let h = t[i + 1] - t[i]
        guard h > 0 else { return v[i + 1] }
        return v[i] + (v[i + 1] - v[i]) * (time - t[i]) / h
    }

    /// Index i of the segment [t[i], t[i+1]] holding `x` (clamped to the first and last segment).
    static func segment(_ values: [Double], containing x: Double) -> Int {
        var low = 0
        var high = values.count - 2
        while low < high {
            let mid = (low + high + 1) / 2
            if values[mid] <= x { low = mid } else { high = mid - 1 }
        }
        return max(0, low)
    }

    /// Every window of `window` seconds ending in segment k, (t[k], t[k+1]], and starting at
    /// or after `earliest` (itself at or after t[0]), that could have the highest mean:
    /// windows with an edge on a fix, the earliest window, and turning points between.
    static func timeWindowCandidates(
        t: [Double], v: [Double], endSegment k: Int, window w: Double, earliest: Double
    ) -> [(start: Double, end: Double)] {
        let hi = t[k + 1]
        let lo = max(t[k], earliest + w)
        guard hi >= lo else { return [] }
        var candidates = [(start: max(earliest, hi - w), end: hi)]
        if lo > t[k] { candidates.append((earliest, lo)) }
        var j = segment(t, containing: lo - w)
        var a = lo
        while a < hi {
            // The start stays in segment j while the end runs from a to b.
            let b = min(hi, t[j + 1] + w)
            // d(mean)/d(end) ∝ v(end) − v(start), linear here; a maximum where it falls through 0.
            let fa = value(t, v, segment: k, at: a) - value(t, v, segment: j, at: a - w)
            let fb = value(t, v, segment: k, at: b) - value(t, v, segment: j, at: b - w)
            if fa > 0, fb < 0 {
                let end = a + (b - a) * fa / (fa - fb)
                candidates.append((max(earliest, end - w), end))
            }
            guard b < hi else { break }
            candidates.append((t[j + 1], b))
            j += 1
            a = b
        }
        return candidates
    }

    /// The root of `f` in [a, b], where f(a) and f(b) have opposite signs, by bisection.
    static func root(_ a: Double, _ b: Double, _ f: (Double) -> Double) -> Double {
        var low = a
        var high = b
        let lowNegative = f(a) < 0
        for _ in 0..<200 {
            let mid = (low + high) / 2
            guard mid > low, mid < high else { break }
            if (f(mid) < 0) == lowNegative { low = mid } else { high = mid }
        }
        return (low + high) / 2
    }
}

/// Streaming speedsurfing categories over accepted fixes, cheap enough to run live on the
/// watch: each fix costs a few windows plus, after a turn, the alpha starts within 500 m.
///
/// Speed is linear between fixes (the trapezoid rule), so Doppler distance is exact for
/// that model, and every best is exact for it too: a span may start and end between fixes
/// (alpha ends at a fix; see `updateAlpha`). A span never crosses an interval longer than
/// `maxGap` between fixes, nor a `breakRun()`.
///
/// Runs (docs/metrics.md "Runs") are directional stretches separated by turns and stops;
/// 5 × 10 s takes one window per run and alpha spans exactly one turn.
public struct SpeedCategoryTracker: Sendable {
    /// Longest interval between fixes a span may cross, s (`SessionStats.maxSpeedGap`).
    public static let maxGap = 10.0
    public static let fiveByTenCount = 5
    public static let tenSecondWindow = 10.0
    public static let hourWindow = 3600.0
    /// Category distances, m.
    public static let distances = (short: 100.0, medium: 500.0, nauticalMile: 1852.0)
    /// Alpha: the run ends within this radius of its start, m.
    public static let alphaRadius = 50.0
    /// Alpha: Doppler distance from start to end, m. 250 m is the minimum GPSResults and GP3S use.
    public static let alphaDistance = 250.0...500.0
    /// Alpha: the run after the turn holds a heading at least this far from the run before, degrees.
    public static let alphaReversal = 120.0
    /// A fix slower than this is a stop, which ends a run, m/s.
    public static let stopSpeed = 1.0
    /// A course further than this from the run's heading is a turn, degrees. The gybe
    /// detector also needs more than 60° between its approach and departure legs.
    public static let turnAngle = 60.0
    /// A steady stretch is at most this long, s (as the gybe detector's stable legs).
    static let steadyMaximumSpan = 5.0
    /// Times closer than this are the same instant: rounding in the 50 m check, s (1 µs).
    static let timeRounding = 1e-6
    /// A run's top speed is its best window of this length, s, crossing no longer interval
    /// between fixes than the session's max 2 s may.
    static let topWindow = SessionEngine.maxSpeedWindows.short
    static let topMaxGap = min(topWindow, SessionEngine.maxObservedGap)

    /// A fix the GPS filter accepted after a position jump. Alpha starts may not precede
    /// it; a start between it and the next fix is interpolated from its position.
    private struct Anchor: Sendable {
        let t: Double
        let latitude: Double
        let longitude: Double
    }

    /// A run that ended in a turn, as the run after it needs it for alpha.
    private struct Turn: Sendable {
        /// Heading of the run before the turn, degrees true.
        let heading: Double
        /// Start of that run's steady stretch: the earliest alpha start.
        let steadyStart: Double
        /// When that run ended: the latest alpha start.
        let end: Double
    }

    private struct Run: Sendable {
        var start: Double
        /// Mean course over the first steady stretch, and that stretch's start; nil until
        /// the course has settled (in or after a turn, or while getting going).
        var heading: Double?
        var steadyStart: Double?
        /// Best 10 s inside this run.
        var best: SpeedBest?
        /// Best 2 s inside this run: its top speed.
        var top: SpeedBest?
        /// Set when this run began with a turn from a run with a heading.
        var turn: Turn?
    }

    // The current stretch of continuous evidence, oldest first. `d` is cumulative Doppler
    // distance from its start.
    private var t: [Double] = []
    private var v: [Double] = []
    private var d: [Double] = []
    private var lat: [Double] = []
    private var lon: [Double] = []
    private var anchor: Anchor?
    /// An anchor without a Doppler speed, until the next fix places it in the run.
    private var pendingAnchor: Anchor?

    private var run = Run(start: -.infinity)
    /// Reliable courses since the run started, newest last, at most `steadyMaximumSpan` old.
    private var courses: [(t: Double, course: Double)] = []
    /// A fix whose course left the run's heading, waiting for the next reliable course to
    /// confirm it. Until then the run is scored both ways: carrying on, and as a new run
    /// from that fix, so the turn lands at that fix whenever it is confirmed.
    private struct PendingTurn: Sendable {
        let t: Double
        /// The run's best 10 s up to the turn.
        let bestBefore: SpeedBest?
        /// The best 10 s of the run that would start at the turn.
        var bestAfter: SpeedBest?
        /// The run's top 2 s up to the turn, and that of the run that would start at it.
        let topBefore: SpeedBest?
        var topAfter: SpeedBest?
    }

    private var pendingTurn: PendingTurn?
    /// Best 10 s of the fastest finished runs, at most `fiveByTenCount`.
    private var runBests: [SpeedBest] = []
    /// Finished runs with a top speed, in time order.
    private var finishedRuns: [SpeedRun] = []
    /// The first fix, where the first run began.
    private var firstTime: Double?

    private var best100m: SpeedBest?
    private var best500m: SpeedBest?
    private var nauticalMile: SpeedBest?
    private var hour: SpeedBest?
    private var alpha500: SpeedBest?

    public init() {}

    /// End the current stretch of evidence: no span may cross this point (a removed
    /// interval or a GPS gap). The directional run carries on if the course does, so a
    /// gap never makes one run count twice.
    public mutating func breakRun() {
        t.removeAll(keepingCapacity: true)
        v.removeAll(keepingCapacity: true)
        d.removeAll(keepingCapacity: true)
        lat.removeAll(keepingCapacity: true)
        lon.removeAll(keepingCapacity: true)
        anchor = nil
        pendingAnchor = nil
    }

    /// Mark an accepted anchor fix that has no Doppler speed. Alpha may start at it, but
    /// not before it.
    public mutating func noteAnchor(t time: Double, latitude: Double, longitude: Double) {
        guard time.isFinite, latitude.isFinite, longitude.isFinite else { return }
        pendingAnchor = Anchor(t: time, latitude: latitude, longitude: longitude)
    }

    /// Add an accepted fix with a Doppler speed. `isAnchor` marks a fix the GPS filter
    /// accepted after a position jump: alpha's start-to-end check may not span it.
    /// `course` is the receiver's course over ground, degrees true, which finds runs.
    public mutating func ingest(
        t time: Double, speed: Double, latitude: Double, longitude: Double, isAnchor: Bool = false,
        course: Double? = nil, courseAccuracy: Double? = nil
    ) {
        guard time.isFinite, speed.isFinite, speed >= 0, latitude.isFinite, longitude.isFinite else { return }
        if let last = t.last {
            guard time > last else { return }
            if time - last > Self.maxGap { breakRun() }
        }
        if firstTime == nil { firstTime = time }
        if let last = t.indices.last {
            d.append(d[last] + (v[last] + speed) / 2 * (time - t[last]))
        } else {
            d.append(0)
        }
        t.append(time)
        v.append(speed)
        lat.append(latitude)
        lon.append(longitude)
        let n = t.count - 1
        if isAnchor {
            anchor = Anchor(t: time, latitude: latitude, longitude: longitude)
        } else if let pending = pendingAnchor, n > 0, pending.t > t[n - 1], pending.t < time {
            // Speed is still interpolated across it; only its position starts afresh.
            anchor = pending
        } else if pendingAnchor != nil {
            // The anchor began this run (a gap broke it), so the run is already clean.
            anchor = nil
        }
        pendingAnchor = nil

        let usableCourse: Double? =
            if let course, course.isFinite, (0...360).contains(course),
                SailingManeuverDetector.reliableCourseAccuracy(courseAccuracy),
                speed >= SailingEvidenceBuilder.minimumCourseSpeed
            {
                course
            } else {
                nil
            }
        let stopped = speed < Self.stopSpeed
        // A course off the heading is a turn once the next reliable course is off it too;
        // if that one is back on the heading, it was a one-fix spike. A stop confirms it.
        // Fixes without a reliable course in between neither confirm nor cancel it.
        if let pending = pendingTurn {
            if stopped || usableCourse.map({ deviation($0) > Self.turnAngle }) == true {
                run.best = pending.bestBefore
                run.top = pending.topBefore
                endRun(at: pending.t, turned: true)
                run.best = pending.bestAfter
                run.top = pending.topAfter
            } else if usableCourse != nil {
                pendingTurn = nil
            }
        }
        if n > 0 {
            let k = n - 1
            best100m = bestDistance(Self.distances.short, endSegment: k, current: best100m)
            best500m = bestDistance(Self.distances.medium, endSegment: k, current: best500m)
            nauticalMile = bestDistance(Self.distances.nauticalMile, endSegment: k, current: nauticalMile)
            hour = bestTime(Self.hourWindow, endSegment: k, earliest: t[0], current: hour)
            run.best = bestTime(
                Self.tenSecondWindow, endSegment: k, earliest: max(run.start, t[0]), current: run.best)
            run.top = bestTop(endSegment: k, earliest: run.start, current: run.top)
            if var pending = pendingTurn {
                pending.bestAfter = bestTime(
                    Self.tenSecondWindow, endSegment: k, earliest: max(pending.t, t[0]), current: pending.bestAfter)
                pending.topAfter = bestTop(endSegment: k, earliest: pending.t, current: pending.topAfter)
                pendingTurn = pending
            }
        }
        if !stopped, let course = usableCourse { follow(course, at: time) }
        updateAlpha()
        if stopped { endRun(at: time, turned: false) }
        compact()
    }

    public var categories: SpeedCategories {
        let five = Self.fastest(runBests + (run.best.map { [$0] } ?? []))
        let complete = five.count == Self.fiveByTenCount
        return SpeedCategories(
            best5x10s: complete ? five.reduce(0) { $0 + $1.speed } / Double(Self.fiveByTenCount) : nil,
            best5x10sRanges: complete ? five.map(\.range).sorted { $0.lowerBound < $1.lowerBound } : [],
            best100m: best100m, best500m: best500m, nauticalMile: nauticalMile, hour: hour, alpha500: alpha500,
            runs: finishedRuns)
    }

    // MARK: - Runs

    /// The fastest `fiveByTenCount` bests; ties keep the earlier run.
    private static func fastest(_ bests: [SpeedBest]) -> [SpeedBest] {
        Array(
            bests.sorted {
                $0.speed != $1.speed ? $0.speed > $1.speed : $0.range.lowerBound < $1.range.lowerBound
            }
            .prefix(fiveByTenCount))
    }

    private func deviation(_ course: Double) -> Double {
        guard let heading = run.heading else { return 0 }
        return abs(GPSFilter.signedDifference(from: heading, to: course))
    }

    private mutating func endRun(at time: Double, turned: Bool) {
        if let best = run.best { runBests = Self.fastest(runBests + [best]) }
        if let top = run.top {
            let start = run.start.isFinite ? run.start : firstTime ?? top.range.lowerBound
            finishedRuns.append(SpeedRun(start: start, end: time, top: top, best10s: run.best))
        }
        var next = Run(start: time)
        if turned, let heading = run.heading, let steadyStart = run.steadyStart {
            next.turn = Turn(heading: heading, steadyStart: steadyStart, end: time)
        }
        run = next
        pendingTurn = nil
        courses.removeAll { $0.t < time }
    }

    /// Track a reliable course: settle the run's heading, or watch for a turn away from it.
    private mutating func follow(_ course: Double, at time: Double) {
        courses.append((time, course))
        courses.removeAll { time - $0.t > Self.steadyMaximumSpan }
        if run.heading != nil {
            if deviation(course) > Self.turnAngle {
                pendingTurn = PendingTurn(
                    t: time, bestBefore: run.best, bestAfter: nil, topBefore: run.top, topAfter: nil)
            }
            return
        }
        // The gybe detector's stable leg: at least three fixes over 3 s or more, at most
        // 5 s, within a 12° band.
        var low = 0.0
        var high = 0.0
        var sum = 0.0
        for (count, entry) in courses.reversed().enumerated() {
            let offset = GPSFilter.signedDifference(from: course, to: entry.course)
            low = min(low, offset)
            high = max(high, offset)
            guard high - low <= SailingManeuverDetector.maximumLegSpread else { return }
            sum += offset
            if count + 1 >= 3, time - entry.t >= SailingManeuverDetector.stableLegDuration {
                run.heading = GPSFilter.normalize(course + sum / Double(count + 1))
                run.steadyStart = entry.t
                return
            }
        }
    }

    // MARK: - Spans

    /// Ties keep the earlier span. Spans of equal speed can differ in the last bits from
    /// the root solve, so a later one must be faster by more than rounding.
    private static func improves(_ speed: Double, on best: SpeedBest?) -> Bool {
        guard let best else { return true }
        return speed > best.speed * (1 + 1e-12)
    }

    /// Doppler distance from fix i to `time` within segment i (t[i] <= time <= t[i+1]).
    private func distance(from i: Int, to time: Double) -> Double {
        let x = min(time, t[i + 1]) - t[i]
        guard x > 0 else { return 0 }
        let h = t[i + 1] - t[i]
        return v[i] * x + (v[i + 1] - v[i]) / (2 * h) * x * x
    }

    /// Cumulative Doppler distance at `time` (t[0] <= time <= t.last).
    private func cumulative(at time: Double) -> Double {
        let i = LinearSpeed.segment(t, containing: time)
        return d[i] + distance(from: i, to: time)
    }

    /// The time in segment i at which cumulative distance reaches `target`
    /// (d[i] <= target <= d[i+1]).
    private func time(in i: Int, reaching target: Double) -> Double {
        let h = t[i + 1] - t[i]
        let need = target - d[i]
        guard need > 0 else { return t[i] }
        // need = v0 x + a x² with a = (v1 - v0) / 2h. The stable root avoids cancellation.
        let a = (v[i + 1] - v[i]) / (2 * h)
        let b = v[i]
        let root = max(0, b * b + 4 * a * need).squareRoot()
        let x = b + root > 0 ? 2 * need / (b + root) : h
        return t[i] + min(h, max(0, x))
    }

    /// The time at which cumulative distance reaches `target` (d[0] <= target <= d.last).
    private func time(reaching target: Double) -> Double {
        time(in: LinearSpeed.segment(d, containing: target), reaching: target)
    }

    private func speed(at time: Double, segment i: Int) -> Double {
        LinearSpeed.value(t, v, segment: i, at: time)
    }

    /// The best of `current` and every span ending in segment k with the highest mean over
    /// `window` seconds and a start at or after `earliest`.
    private func bestTime(_ window: Double, endSegment k: Int, earliest: Double, current: SpeedBest?) -> SpeedBest? {
        var best = current
        let candidates = LinearSpeed.timeWindowCandidates(
            t: t, v: v, endSegment: k, window: window, earliest: earliest)
        for (start, end) in candidates.sorted(by: { ($0.end, $0.start) < ($1.end, $1.start) }) {
            let mean = (d[k] + distance(from: k, to: end) - cumulative(at: start)) / window
            if Self.improves(mean, on: best) { best = SpeedBest(speed: mean, range: start...end) }
        }
        return best
    }

    /// The best of `current` and the best 2 s window ending in segment k that starts at or
    /// after `earliest`, by the session max speed's rules and arithmetic (`SessionEngine`), so
    /// a run holding the session's best 2 s has exactly that top. Ties keep the earlier.
    private func bestTop(endSegment k: Int, earliest: Double, current: SpeedBest?) -> SpeedBest? {
        guard
            let candidate = SpeedProfile(t: t, v: v).bestWindow(
                Self.topWindow, endingInSegment: k, maxGap: Self.topMaxGap, earliest: earliest)
        else { return current }
        if let current, !(current.speed < candidate.speed) { return current }
        return candidate
    }

    /// The best of `current` and the fastest `length` meters ending in segment k.
    private func bestDistance(_ length: Double, endSegment k: Int, current: SpeedBest?) -> SpeedBest? {
        guard d[k + 1] - length >= d[0] else { return current }
        // As the end runs through segment k, the start runs through segments j...; the time
        // taken has a minimum where the speeds at the two ends are equal (rising at the end).
        func end(at target: Double) -> Double { time(in: k, reaching: target) }
        var candidates: [(start: Double, end: Double)] = [(time(reaching: d[k + 1] - length), t[k + 1])]
        var a = t[k]
        if d[k] - length < d[0] {
            a = end(at: d[0] + length)
            candidates.append((t[0], a))
        }
        var j = LinearSpeed.segment(d, containing: max(d[0], d[k] - length))
        while true {
            let reachesNext = j + 1 <= k && d[j + 1] + length < d[k + 1]
            let b = reachesNext ? end(at: d[j + 1] + length) : t[k + 1]
            let segment = j
            func start(_ e: Double) -> Double {
                time(in: segment, reaching: d[k] + distance(from: k, to: e) - length)
            }
            func g(_ e: Double) -> Double { speed(at: start(e), segment: segment) - speed(at: e, segment: k) }
            if b > a, g(a) < 0, g(b) > 0 {
                let e = LinearSpeed.root(a, b, g)
                candidates.append((start(e), e))
            }
            guard reachesNext else { break }
            // While stopped, distance stands still: only the last fix of the stop can start
            // the fastest span, so skip the rest in one step.
            let next = min(k, max(j + 1, LinearSpeed.segment(d, containing: d[j + 1])))
            candidates.append((t[next], b))
            j = next
            a = max(a, b)
        }
        var best = current
        for (start, end) in candidates.sorted(by: { ($0.end, $0.start) < ($1.end, $1.start) }) where end > start {
            let speed = length / (end - start)
            if Self.improves(speed, on: best) { best = SpeedBest(speed: speed, range: start...end) }
        }
        return best
    }

    // MARK: - Alpha

    /// Alpha ending at the newest fix, which must be on the run after a turn, once that run
    /// has settled on a heading reversed from the one before, within the gybe detector's
    /// 20 s. The start lies on the steady part of the run before, 250–500 m of Doppler
    /// distance back, within 50 m of the end fix. The end stays at a fix, so the 50 m check
    /// is against a recorded position.
    private mutating func updateAlpha() {
        // The end must still be on the run's heading, not already turning away again.
        guard pendingTurn == nil, let turn = run.turn, let heading = run.heading, let steadyStart = run.steadyStart,
            steadyStart - turn.end <= SailingManeuverDetector.maximumTurnDuration,
            abs(GPSFilter.signedDifference(from: turn.heading, to: heading)) >= Self.alphaReversal
        else { return }
        let n = t.count - 1
        let e = t[n]
        let total = d[n]
        let span = Self.alphaDistance
        guard total - span.lowerBound >= d[0] else { return }
        var low = max(turn.steadyStart, t[0], anchor?.t ?? -.infinity)
        if total - span.upperBound > d[0] { low = max(low, time(reaching: total - span.upperBound)) }
        let high = min(turn.end, time(reaching: total - span.lowerBound))
        // The start lies on the run before the turn, up to the turn itself (the limit of
        // starts just before it that also qualify). After a GPS gap or re-anchor at the
        // turn, nothing of that run is left to start from, and there is no alpha.
        guard low <= high, low < turn.end else { return }

        // Positions on a local flat projection around the end fix: within millimeters of
        // great-circle distance at 50 m, and the short way round across the antimeridian.
        let metresPerDegree = Geo.earthRadius * .pi / 180
        let scale = cos(lat[n] * .pi / 180)
        func local(_ latitude: Double, _ longitude: Double) -> (x: Double, y: Double) {
            var dLon = (longitude - lon[n]).truncatingRemainder(dividingBy: 360)
            if dLon > 180 { dLon -= 360 } else if dLon < -180 { dLon += 360 }
            return (dLon * scale * metresPerDegree, (latitude - lat[n]) * metresPerDegree)
        }
        func average(_ s: Double) -> Double { (total - cumulative(at: s)) / (e - s) }

        var candidates: [Double] = []
        var j = LinearSpeed.segment(t, containing: low)
        while j < n, t[j] <= high {
            defer { j += 1 }
            var from = (t: t[j], position: local(lat[j], lon[j]))
            if let anchor, anchor.t > t[j], anchor.t < t[j + 1] {
                from = (anchor.t, local(anchor.latitude, anchor.longitude))
            }
            let p0 = max(low, from.t)
            let p1 = min(high, t[j + 1])
            guard p0 <= p1 else { continue }
            // Position is linear in time along the segment, so the part within 50 m of the
            // end is one interval: |A + Δu|² <= r² for u in [0, 1].
            let to = local(lat[j + 1], lon[j + 1])
            let h = t[j + 1] - from.t
            let (ax, ay) = from.position
            let (dx, dy) = (to.x - ax, to.y - ay)
            let qa = dx * dx + dy * dy
            let qb = ax * dx + ay * dy
            let qc = ax * ax + ay * ay - Self.alphaRadius * Self.alphaRadius
            var near = p0...p1
            if qa > 0, h > 0 {
                let disc = qb * qb - qa * qc
                guard disc >= 0 else { continue }
                let root = disc.squareRoot()
                let u0 = (-qb - root) / qa
                let u1 = (-qb + root) / qa
                let s0 = max(p0, from.t + u0 * h)
                let s1 = min(p1, from.t + u1 * h)
                guard s0 <= s1 else { continue }
                near = s0...s1
            } else if qc > 0 {
                continue
            }
            // A start at the turn counts only as the limit of starts just before it, so some
            // of them must be within 50 m too, by more than rounding.
            guard near.lowerBound < turn.end - Self.timeRounding else { continue }
            candidates += [near.lowerBound, near.upperBound]
            // The average rises while the speed at the start is below it; with speed rising
            // along the segment it peaks where they are equal.
            let segment = j
            func g(_ s: Double) -> Double { average(s) - speed(at: s, segment: segment) }
            if near.upperBound > near.lowerBound, g(near.lowerBound) > 0, g(near.upperBound) < 0 {
                candidates.append(LinearSpeed.root(near.lowerBound, near.upperBound, g))
            }
        }
        for s in candidates.sorted() where s < e {
            let speed = average(s)
            if Self.improves(speed, on: alpha500) { alpha500 = SpeedBest(speed: speed, range: s...e) }
        }
    }

    // MARK: - Memory

    /// Drop fixes no future span can start from, in batches.
    private mutating func compact() {
        guard let last = t.indices.last, last > 2048 else { return }
        let keep = min(
            LinearSpeed.segment(t, containing: t[last] - Self.hourWindow),
            LinearSpeed.segment(d, containing: d[last] - Self.distances.nauticalMile))
        guard keep > 2048 else { return }
        t.removeFirst(keep)
        v.removeFirst(keep)
        d.removeFirst(keep)
        lat.removeFirst(keep)
        lon.removeFirst(keep)
    }
}

extension SpeedProfile {
    /// The best mean over `window` seconds and its range. The window may start and end
    /// between fixes but not cross an interval longer than `maxGap` (default: the window).
    func bestWindow(_ window: Double, maxGap: Double? = nil) -> SpeedBest? {
        guard t.count >= 2, window > 0 else { return nil }
        var best: SpeedBest?
        for k in 0..<(t.count - 1) {
            guard let candidate = bestWindow(window, endingInSegment: k, maxGap: maxGap ?? window),
                !(best.map { $0.speed >= candidate.speed } ?? false)
            else { continue }
            best = candidate
        }
        return best
    }

    /// The best mean over `window` seconds among windows ending in segment k,
    /// (t[k], t[k+1]], that cross no interval longer than `maxGap` and start at or after
    /// `earliest`. Ties keep the earliest.
    func bestWindow(
        _ window: Double, endingInSegment k: Int, maxGap: Double, earliest: Double = -.infinity
    ) -> SpeedBest? {
        guard window > 0, k >= 0, k + 1 < t.count, t[k + 1] - t[k] <= maxGap else { return nil }
        // The earliest start: the first fix after the last long interval within reach.
        var first = k
        while first > 0, t[first] > t[k] - window, t[first] - t[first - 1] <= maxGap { first -= 1 }
        let candidates = LinearSpeed.timeWindowCandidates(
            t: t, v: v, endSegment: k, window: window, earliest: max(t[first], earliest))
        var best: SpeedBest?
        for (start, end) in candidates.sorted(by: { ($0.end, $0.start) < ($1.end, $1.start) }) {
            guard let area = integral(from: start, to: end, maxGap: maxGap) else { continue }
            let mean = area / window
            if !(best.map { $0.speed >= mean } ?? false) { best = SpeedBest(speed: mean, range: start...end) }
        }
        return best
    }
}
