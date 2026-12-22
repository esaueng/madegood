import Foundation

/// The turnaround alert (docs/metrics.md "Turnaround alert"): "Turn back" toward launch on a
/// per-sport time budget. Not for navigation.
///
/// **The guarantee: it fires by half the budget.** From `backstop` (half the budget) on, it
/// is due, as a pure function of session time: no position, accuracy, Doppler reading or
/// estimate can hold it back (the rule of halves). Only a man-overboard mark holds it, and
/// it fires at the first check after.
///
/// **The estimate can only bring it forward:** due earlier when the time out plus an
/// estimated time home reaches the budget. It is meant to fail early: fewer fixes, noisier
/// positions (within their reported accuracy), Doppler readings lowered or untrusted, or
/// high by up to what `factor` allows should only make it earlier. That is best effort,
/// tested on random outings but not guaranteed (a receiver may report an accuracy that is
/// too optimistic, or a cadence the crediting rule misreads); the backstop is the
/// guarantee. The time home is an upper bound on the distance to launch over a return speed
/// that is a lower bound on what the record supports, assuming the boat never goes faster
/// than the top speed (`maxUnseenSpeed`, raised to `speedHeadroom` × the fastest trusted
/// reading of the session):
///
/// - **Distance:** at each fix, its distance from the first fix plus both accuracy radii,
///   but no more than the bound at the fix before plus the time between at the top speed,
///   and never less than the fix's own distance; since the latest fix, plus the time since
///   at the top speed.
/// - **Return speed:** `factor` × the lower of two paces over the trailing `window` (from
///   the session's first fix while it is shorter):
///   - the **Doppler pace**: Σ reading × credited time ÷ the window's wall-clock time, rests
///     and time at launch included. Each step between fixes is read at the lower of the
///     trusted readings at its two ends and credited only when it is not paused and no
///     longer than `maxCreditedStep` or `creditedStepRatio` × the shortest step of the
///     session (steps under `fastestCadence` aside): across a longer step the boat may have
///     stopped unseen, and two steps joined by a lost fix are always longer than that. Every
///     other second counts as stopped. No position enters it.
///   - the **displacement pace**: how far the boat now surely is from the farthest point it
///     occupied in the window ÷ the same wall-clock time. For each pair of fixes in the
///     window, the later one's distance from the earlier, less both accuracy radii and the
///     time since the later one × `maxUnseenSpeed`, bounds it from below. A straight line is
///     never longer than the path, and a still receiver's Doppler cannot lift it. It applies
///     once `minAwayTime` has passed since the boat was last at launch (or the window
///     began). Speed is never taken from positions.
///
/// The estimate does not fire in the first `firstReadingWait` after the first fix (a
/// receiver's Doppler may not be usable yet), nor within `atLaunchRadius` of launch.
///
/// **Once it has fired it stays due:** it repeats every `repeatInterval` whatever the
/// estimate or the GPS does afterward. Only a dismissal (a snooze of `snooze`) and "Heading
/// back" (`headBack(at:)`, the end of it for the rest of the session) stop a repeat; a
/// man-overboard mark delays one.
public struct TurnaroundAlert: Sendable {
    public struct Config: Sendable, Hashable {
        /// The trailing window both paces average over, s. Provisional (docs/metrics.md
        /// "Turnaround alert", calibration): long enough that short rests only dent it, short
        /// enough that a long rest or a slowdown shows within minutes.
        public var window = 600.0
        /// The share of the pace assumed for the way back. Provisional: below 1 so a steady
        /// out-and-back turns before halfway, and a Doppler reading up to 1 ÷ factor high is
        /// covered.
        public var factor = 0.8
        /// A step longer than this is credited nothing, s: its time counts as stopped. A
        /// Doppler reading is one moment; across a longer step the boat may have stopped in
        /// between unseen. A little over the 1 Hz fix interval.
        public var maxCreditedStep = 1.5
        /// …nor one longer than this × the session's shortest step (at least
        /// `fastestCadence`), so that two steps joined by a lost fix are never credited.
        public var creditedStepRatio = 1.5
        /// Steps shorter than this, s, do not set the session's shortest step (timing jitter):
        /// the guarantee about lost fixes covers receivers up to this fast.
        public var fastestCadence = 0.5
        /// The top speed assumed while no fix shows the boat, m/s: the distance grows at this
        /// since the last fix and before the first. Provisional, by sport (`standard(for:)`).
        public var maxUnseenSpeed = 5.0
        /// The top speed is at least this × the fastest trusted reading of the session (a
        /// boat towed or under power faster than its sport's top speed).
        public var speedHeadroom = 1.5
        /// More than this after the last fix, s, the time home is also at least that time ÷
        /// `factor`.
        public var maxObservedGap = SessionEngine.maxObservedGap
        /// No alert fires this soon after the session's first fix, s, while the receiver's
        /// Doppler may not be usable yet (the budget itself still holds).
        public var firstReadingWait = 60.0
        /// The displacement pace applies once this long has passed since the boat was last at
        /// launch, s: over a shorter time the accuracy radii swamp the distance. Provisional.
        public var minAwayTime = 120.0
        /// Within this of launch (the distance's upper bound) there is no alert, m.
        public var atLaunchRadius = ReturnToLaunch.Config().atLaunchRadius
        /// While due, the alert repeats this often, s.
        public var repeatInterval = 120.0
        /// A dismissal holds the alert back this long, s.
        public var snooze = 120.0
        /// Decides which Doppler readings are trusted.
        public var gps = GPSFilter.Config()

        public init() {}

        /// The defaults with `maxUnseenSpeed` for `sport`: a sprint for a paddler, planing
        /// for the rest.
        public static func standard(for sport: Sport) -> Config {
            var config = Config()
            config.maxUnseenSpeed =
                switch sport {
                case .kayak, .canoe, .sup: 5
                case .sailing: 10
                case .windsurfing: 20
                case .motorboating: 30
                }
            return config
        }
    }

    /// The estimate at one moment.
    public struct Status: Sendable, Hashable {
        /// Upper bound on the distance to launch, m: the bound at the latest fix (see the
        /// type) plus the time since at the top speed; nil before the first fix.
        public var distance: Double?
        public var isAtLaunch: Bool
        /// The assumed return speed, m/s; nil before there is any time to average.
        public var returnSpeed: Double?
        /// Estimated time home, s: infinite when the return speed is 0; nil when unknown.
        public var timeHome: Double?
        /// The budget less the elapsed time and the time home, s: minus infinity when the time
        /// home is infinite; nil at launch or when the time home is unknown (then the elapsed
        /// time alone is held against the budget for `isDue`).
        public var margin: Double?
        /// Time to turn back: half the budget has passed (the backstop), the alert has fired
        /// (it stays due), or the estimate says so (away from launch and the margin at or
        /// below 0).
        public var isDue: Bool

        public init(
            distance: Double?, isAtLaunch: Bool, returnSpeed: Double?, timeHome: Double?, margin: Double?,
            isDue: Bool
        ) {
            self.distance = distance
            self.isAtLaunch = isAtLaunch
            self.returnSpeed = returnSpeed
            self.timeHome = timeHome
            self.margin = margin
            self.isDue = isDue
        }
    }

    public let budget: Double
    public let config: Config
    /// Alerts fired so far this session.
    public private(set) var alerts = 0
    /// Until when a dismissal holds the alert back, s (`dismiss(at:)`).
    public private(set) var snoozedUntil: Double?
    /// When the user said they are heading back, s (`headBack(at:)`): no alert after it.
    public private(set) var headedBackAt: Double?

    /// Session time from which the alert is always due, s: half the budget.
    public var backstop: Double { budget / 2 }

    private typealias Point = (latitude: Double, longitude: Double)

    private struct Fix {
        var t: Double
        var point: Point
        /// Its horizontal accuracy radius, m (0 when not reported).
        var accuracy: Double
        /// The largest over it and every later fix of (the later one's distance from it less
        /// both accuracy radii + the later one's time × `maxUnseenSpeed`), m: less the time
        /// now × `maxUnseenSpeed`, how far the boat now surely is from where this fix was.
        var reach: Double
    }

    /// A credited step: its reading stands for (end − credited, end].
    private struct Step {
        var end: Double
        var credited: Double
        /// The lower of the trusted readings at its two ends, m/s.
        var speed: Double
    }

    private var launch: Fix?
    private var origin: Double?
    /// Fixes in the window, oldest first; the last is the latest fix.
    private var fixes: [Fix] = []
    /// The upper bound on the distance to launch at the latest fix, m.
    private var lastDistance = 0.0
    /// The latest fix at which the bound was within `atLaunchRadius`, s.
    private var lastAtLaunch: Double?
    private var lastMovingTime: Double?
    /// The latest fix's trusted Doppler reading, m/s; nil when it had none.
    private var lastReading: Double?
    /// The fastest trusted reading of the session, m/s.
    private var fastestReading = 0.0
    /// The session's shortest step of at least `fastestCadence`, s.
    private var shortestStep: Double?
    /// Credited steps in the window, oldest first.
    private var steps: [Step] = []
    private var lastAlertTime: Double?

    /// Nil when the alert is off: no budget, or one that is not a positive finite time.
    public init?(budget: Double?, config: Config = Config()) {
        guard let budget, budget.isFinite, budget > 0 else { return nil }
        self.budget = budget
        self.config = config
    }

    /// What the alert has done and what the user answered: the part of it no recording can
    /// give back. Kept so a session recovered after a crash goes on where it was; the
    /// estimate comes back by feeding the recorded fixes again (`ingest`).
    public struct Progress: Sendable, Hashable, Codable {
        public var alerts = 0
        public var lastAlertTime: Double?
        public var snoozedUntil: Double?
        public var headedBackAt: Double?

        public init() {}
    }

    /// Setting it restores an alert that had fired: it stays due and repeats from its last
    /// time, unless it is snoozed or the user is heading back.
    public var progress: Progress {
        get {
            var progress = Progress()
            progress.alerts = alerts
            progress.lastAlertTime = lastAlertTime
            progress.snoozedUntil = snoozedUntil
            progress.headedBackAt = headedBackAt
            return progress
        }
        set {
            alerts = max(0, newValue.alerts)
            lastAlertTime = newValue.lastAlertTime
            snoozedUntil = newValue.snoozedUntil
            headedBackAt = newValue.headedBackAt
        }
    }

    /// The top speed now, m/s: `maxUnseenSpeed`, or `speedHeadroom` × the fastest trusted
    /// reading when that is faster.
    var topSpeed: Double { max(config.maxUnseenSpeed, config.speedHeadroom * fastestReading) }

    /// Feeds one fix the engine accepted, with the engine's pause state and moving time
    /// (`LiveMetrics.movingTime`, s) after it, at session time (the session starts at 0).
    /// Out-of-order and invalid fixes are ignored.
    public mutating func ingest(_ fix: GPSFix, pauseState: LiveMetrics.PauseState, movingTime: Double) {
        guard fix.t.isFinite, fix.latitude.isFinite, fix.longitude.isFinite, abs(fix.latitude) <= 90,
            abs(fix.longitude) <= 180
        else { return }
        if let last = fixes.last, fix.t <= last.t { return }
        let moved: Double? =
            if movingTime.isFinite { lastMovingTime.map { max(0, movingTime - $0) } } else { nil }
        if movingTime.isFinite { lastMovingTime = movingTime }
        let reading = config.gps.trustedSpeed(of: fix)
        if let reading { fastestReading = max(fastestReading, reading) }
        let accuracy = fix.horizontalAccuracy.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 0
        let point = (latitude: fix.latitude, longitude: fix.longitude)
        let vmax = config.maxUnseenSpeed

        guard let launch, let previous = fixes.last else {
            // Launch is taken as the first fix. When that comes late, the backstop still holds.
            let first = Fix(t: fix.t, point: point, accuracy: accuracy, reach: fix.t * vmax - 2 * accuracy)
            launch = first
            origin = fix.t
            fixes = [first]
            lastDistance = 2 * accuracy
            lastAtLaunch = lastDistance <= config.atLaunchRadius ? fix.t : nil
            lastReading = reading
            return
        }
        let fromLaunch = Self.distance(point, launch.point)
        // The step's reading is the lower of its two ends, and it is credited only for a short
        // step, never for paused time: within the gap limit the engine's moving time says how
        // much of the step was not paused. A step no shorter than the fastest cadence sets the
        // session's shortest step, so a step that a lost fix joined from two is never short.
        let dt = fix.t - previous.t
        if dt >= config.fastestCadence { shortestStep = min(shortestStep ?? dt, dt) }
        let longestCredited = min(config.maxCreditedStep, config.creditedStepRatio * (shortestStep ?? dt))
        let speed = min(reading ?? 0, lastReading ?? 0)
        if speed > 0, pauseState == .moving, dt <= longestCredited {
            let unpaused = dt <= SessionEngine.maxObservedGap ? (moved ?? 0) : dt
            let credited = max(0, min(dt, unpaused))
            if credited > 0 { steps.append(Step(end: fix.t, credited: credited, speed: speed)) }
        }
        // The bound: within both accuracy radii of the fix, and no farther than the boat can
        // have gone since the bound before; never below the fix's own distance, so a boat
        // faster than the top speed costs at most the radii.
        let reachable = lastDistance + dt * topSpeed
        let upper = fromLaunch + accuracy + launch.accuracy
        lastDistance = max(fromLaunch, min(upper, reachable))
        for index in fixes.indices {
            let span = Self.distance(fixes[index].point, point) - fixes[index].accuracy - accuracy
            fixes[index].reach = max(fixes[index].reach, span + fix.t * vmax)
        }
        fixes.append(Fix(t: fix.t, point: point, accuracy: accuracy, reach: fix.t * vmax - 2 * accuracy))
        lastReading = reading
        if !(lastDistance > config.atLaunchRadius) { lastAtLaunch = fix.t }
        prune(before: fix.t - config.window)
    }

    /// The estimate at session time `t`, s (at or after the latest fix).
    public func status(at t: Double) -> Status {
        // The backstop, and once the alert has fired the latch: nothing below can hold
        // either back.
        let backstopped = t >= self.backstop || alerts > 0
        guard let last = fixes.last else {
            return Status(
                distance: nil, isAtLaunch: false, returnSpeed: nil, timeHome: nil, margin: nil, isDue: backstopped)
        }
        let unseen = max(0, t - last.t)
        let distance = lastDistance + unseen * topSpeed
        if !(distance > config.atLaunchRadius) {
            return Status(
                distance: distance, isAtLaunch: true, returnSpeed: nil, timeHome: 0, margin: nil, isDue: backstopped)
        }
        let speed = returnSpeed(at: t)
        let fromDistance: Double? = speed.map { $0 > 0 ? distance / $0 : .infinity }
        // A long time with no fix: the boat may have paddled away all along.
        let fromGap: Double? = unseen > config.maxObservedGap ? unseen / config.factor : nil
        guard let timeHome = [fromDistance, fromGap].compactMap({ $0 }).max() else {
            return Status(
                distance: distance, isAtLaunch: false, returnSpeed: nil, timeHome: nil, margin: nil,
                isDue: backstopped)
        }
        let margin = budget - t - timeHome
        let settled = origin.map { t >= $0 + config.firstReadingWait } ?? true
        return Status(
            distance: distance, isAtLaunch: false, returnSpeed: speed, timeHome: timeHome, margin: margin,
            isDue: (margin <= 0 && settled) || backstopped)
    }

    /// Checks the alert at session time `t`, s, after each fix and once a second. Returns
    /// true when it fires (the first time, or a repeat every `repeatInterval` while due).
    /// `suppressed` holds it back without using up a repeat, while something more urgent
    /// owns the alerts (a man-overboard mark): the next check after that fires if it is
    /// still due. Nothing fires during a snooze or after "Heading back".
    public mutating func check(at t: Double, suppressed: Bool = false) -> Bool {
        guard t.isFinite, headedBackAt == nil, !suppressed, status(at: t).isDue else { return false }
        if let snoozedUntil, t < snoozedUntil { return false }
        if let lastAlertTime, t - lastAlertTime < config.repeatInterval { return false }
        lastAlertTime = t
        alerts += 1
        return true
    }

    /// The user dismissed the alert at session time `t`, s: it is snoozed for `snooze`, then
    /// repeats while due.
    public mutating func dismiss(at t: Double) {
        guard alerts > 0, t.isFinite else { return }
        snoozedUntil = max(snoozedUntil ?? -.infinity, t + config.snooze)
    }

    /// The user tapped "Heading back" on an alert at session time `t`, s: no alert for the
    /// rest of the session. Before any alert it does nothing.
    public mutating func headBack(at t: Double) {
        guard alerts > 0, t.isFinite, headedBackAt == nil else { return }
        headedBackAt = t
    }

    /// `factor` × the lower of the Doppler pace and the displacement pace over the window
    /// (see the type); nil before the window has any time in it.
    func returnSpeed(at t: Double) -> Double? {
        guard let paces = paces(at: t) else { return nil }
        return config.factor * min(paces.doppler, paces.displacement ?? .infinity)
    }

    /// The two paces over the window, m/s (see the type): the displacement pace nil while it
    /// does not apply yet. Nil before the window has any time in it.
    private func paces(at t: Double) -> (doppler: Double, displacement: Double?)? {
        guard let origin else { return nil }
        let start = max(t - config.window, origin)
        let time = t - start
        guard time > 0 else { return nil }
        var travelled = 0.0
        for step in steps {
            travelled += step.speed * Self.overlap(step.end - step.credited, step.end, from: start, to: t)
        }
        let doppler = travelled / time
        guard t - max(start, lastAtLaunch ?? start) >= config.minAwayTime else { return (doppler, nil) }
        var reach = 0.0
        for fix in fixes where fix.t >= start { reach = max(reach, fix.reach) }
        let displacement = max(0, reach - t * config.maxUnseenSpeed)
        return (doppler, displacement / time)
    }

    private static func overlap(_ a: Double, _ b: Double, from start: Double, to end: Double) -> Double {
        max(0, min(b, end) - max(a, start))
    }

    private static func distance(_ a: Point, _ b: Point) -> Double {
        Geo.distance(lat1: a.latitude, lon1: a.longitude, lat2: b.latitude, lon2: b.longitude)
    }

    /// Drops what the window no longer needs, keeping the latest fix.
    private mutating func prune(before start: Double) {
        let staleSteps = steps.prefix { $0.end <= start }.count
        if staleSteps > 0 { steps.removeFirst(staleSteps) }
        let staleFixes = min(fixes.count - 1, fixes.prefix { $0.t < start }.count)
        if staleFixes > 0 { fixes.removeFirst(staleFixes) }
    }
}
