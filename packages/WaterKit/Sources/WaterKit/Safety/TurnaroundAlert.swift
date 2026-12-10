import Foundation

/// The turnaround alert (docs/metrics.md "Turnaround alert"): "Turn back" when the time out
/// plus an estimated time home reaches a per-sport time budget. Not for navigation.
///
/// **It fails early, never late.** The time home is the straight-line distance to launch
/// over a return speed that is built so that every kind of doubt can only lower it:
///
/// `returnSpeed = factor × (Σ reading × credited time) / (time away from launch)`,
///
/// both sums over the trailing `window`. Each step between accepted fixes is read at the
/// lower of the trusted Doppler readings at its two ends, and that reading stands for at most
/// `maxStepCredit` seconds of the step, never for time the engine counted as paused. Every other second away from launch (rests, pauses, GPS gaps, slow fix
/// cadences, untrusted readings, and the time since the last fix) still counts in the
/// denominator, as stopped. There are no per-fix floors or thresholds, so the speed is a
/// plain weighted mean that rises only with a higher reading or more credited time: removing
/// or lowering any reading can only make the alert earlier.
///
/// Two places are left out of the mean, as neither is part of the outing's pace:
/// - time within `atLaunchRadius` of launch (rigging, launching, a break back at the beach);
/// - the session's first seconds before its first trusted reading, at most
///   `firstReadingWait` (a receiver whose Doppler is not usable yet, which would otherwise read
///   as a boat that has not moved and alert at once).
///
/// The alert repeats every `repeatInterval` while the margin stays at or below zero, unless
/// the boat has closed `homingProgress` on launch since the last alert (heading home) or the
/// user dismissed it. A dismissal holds until the margin recovers to `rearmMargin` or the
/// boat comes back to launch.
public struct TurnaroundAlert: Sendable {
    public struct Config: Sendable, Hashable {
        /// The trailing window the return speed averages over, s. Provisional (docs/metrics.md
        /// "Turnaround alert", calibration): long enough that short rests only dent it, short
        /// enough that a long rest or a slowdown shows within minutes.
        public var window = 600.0
        /// The share of that mean assumed for the way back. Provisional: below 1 so a steady
        /// out-and-back turns before halfway.
        public var factor = 0.8
        /// The most of a step one reading stands for, s (the engine's gap limit): the rest of
        /// a longer step counts as stopped.
        public var maxStepCredit = SessionEngine.maxObservedGap
        /// Away from launch at most this long after the first fix, with no trusted reading
        /// yet, the time is left out of the mean rather than counted as stopped, s.
        public var firstReadingWait = 60.0
        /// Within this of launch there is no alert and the time is not part of the mean, m.
        public var atLaunchRadius = ReturnToLaunch.Config().atLaunchRadius
        /// While over budget, the alert repeats this often, s.
        public var repeatInterval = 300.0
        /// A repeat is skipped when the boat is at least this much closer to launch than at
        /// the alert before it, m: clearly heading home.
        public var homingProgress = 50.0
        /// After a dismissal the alert stays quiet until the margin is back to at least this,
        /// s, or the boat is back at launch.
        public var rearmMargin = 300.0
        /// Decides which Doppler readings are trusted.
        public var gps = GPSFilter.Config()

        public init() {}
    }

    /// The estimate at one moment.
    public struct Status: Sendable, Hashable {
        /// Distance to launch, m, from the latest fix, carried forward at its reading for the
        /// time since; nil before the first fix.
        public var distance: Double?
        public var isAtLaunch: Bool
        /// The assumed return speed, m/s; nil while the mean has nothing to average (at launch,
        /// or before the first trusted reading).
        public var returnSpeed: Double?
        /// Estimated time home, s: infinite when the return speed is 0; nil when unknown.
        public var timeHome: Double?
        /// The budget less the elapsed time and the time home, s: minus infinity when the time
        /// home is infinite; nil at launch or when the time home is unknown (then the elapsed
        /// time alone is held against the budget for `isDue`).
        public var margin: Double?
        /// Time to turn back: away from launch and the margin is at or below 0, or without any
        /// fix, the budget is used up.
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
    /// The user dismissed the current alert (`dismiss()`).
    public private(set) var isDismissed = false

    private struct Step {
        /// The step's end (its fix's time), s.
        var end: Double
        /// Its length, s.
        var duration: Double
        /// The part the reading stands for, at its end, s.
        var credited: Double
        /// The lower of the trusted Doppler readings at its two ends, m/s (0 when either has
        /// none).
        var speed: Double
    }

    private var launch: (latitude: Double, longitude: Double)?
    private var firstFixTime: Double?
    private var lastFix: (t: Double, distance: Double, speed: Double)?
    private var lastMovingTime: Double?
    /// The latest fix's trusted Doppler reading, m/s; nil when it had none.
    private var lastReading: Double?
    /// Away time counts from here: the first trusted reading, or `firstReadingWait` after the
    /// first fix.
    private var origin: Double?
    /// Steps away from launch, oldest first, pruned to the window.
    private var steps: [Step] = []
    private var lastAlertTime: Double?
    private var lastAlertDistance: Double?

    /// Nil when the alert is off: no budget, or one that is not a positive finite time.
    public init?(budget: Double?, config: Config = Config()) {
        guard let budget, budget.isFinite, budget > 0 else { return nil }
        self.budget = budget
        self.config = config
    }

    /// Feeds one fix the engine accepted, with the engine's pause state and moving time
    /// (`LiveMetrics.movingTime`, s) after it. Out-of-order and invalid fixes are ignored.
    public mutating func ingest(_ fix: GPSFix, pauseState: LiveMetrics.PauseState, movingTime: Double) {
        guard fix.t.isFinite, fix.latitude.isFinite, fix.longitude.isFinite, abs(fix.latitude) <= 90,
            abs(fix.longitude) <= 180
        else { return }
        if let lastFix, fix.t <= lastFix.t { return }
        let moved: Double? =
            if movingTime.isFinite { lastMovingTime.map { max(0, movingTime - $0) } } else { nil }
        if movingTime.isFinite { lastMovingTime = movingTime }
        let reading = config.gps.trustedSpeed(of: fix)

        guard let launch, let previous = lastFix, let first = firstFixTime else {
            launch = (fix.latitude, fix.longitude)
            firstFixTime = fix.t
            lastFix = (fix.t, 0, reading ?? 0)
            lastReading = reading
            if reading != nil { origin = fix.t }
            return
        }
        let distance = Geo.distance(
            lat1: fix.latitude, lon1: fix.longitude, lat2: launch.latitude, lon2: launch.longitude)
        let isAtLaunch = !(distance > config.atLaunchRadius)
        let dt = fix.t - previous.t
        if origin == nil {
            if reading != nil {
                origin = fix.t
            } else if fix.t >= first + config.firstReadingWait {
                origin = first + config.firstReadingWait
            }
        }
        if !isAtLaunch {
            // The reading stands for the end of the step: at most `maxStepCredit`, never paused
            // time. Within the gap limit the engine's moving time says how much of the step was
            // not paused (a pause and resume inside it, an auto-pause). Beyond it the engine adds
            // moving time only for a gap it bridges, so its moving time says nothing about a
            // pause there; the pause state after the step does.
            // The step's speed is the lower of the readings at its two ends: a speed that rose
            // during the step counts at the old one, one that fell at the new one.
            var credited = 0.0
            let speed = min(reading ?? 0, lastReading ?? 0)
            if speed > 0, pauseState == .moving {
                let unpaused = dt <= SessionEngine.maxObservedGap ? (moved ?? 0) : dt
                credited = max(0, min(dt, config.maxStepCredit, unpaused))
            }
            steps.append(Step(end: fix.t, duration: dt, credited: credited, speed: speed))
        }
        lastFix = (fix.t, distance, reading ?? 0)
        lastReading = reading
        if isAtLaunch {
            // Back at launch: a new outing, so a dismissal ends and the next alert is a first.
            isDismissed = false
            lastAlertDistance = nil
        }
        prune(before: fix.t - config.window)
    }

    /// The estimate at session time `t`, s (at or after the latest fix).
    public func status(at t: Double) -> Status {
        guard lastFix != nil else {
            return Status(
                distance: nil, isAtLaunch: false, returnSpeed: nil, timeHome: nil, margin: nil,
                isDue: t >= budget)
        }
        let distance = carriedDistance(at: t)
        if !(distance > config.atLaunchRadius) {
            return Status(
                distance: distance, isAtLaunch: true, returnSpeed: nil, timeHome: 0, margin: nil, isDue: false)
        }
        guard let speed = returnSpeed(at: t) else {
            return Status(
                distance: distance, isAtLaunch: false, returnSpeed: nil, timeHome: nil, margin: nil,
                isDue: t >= budget)
        }
        let timeHome = speed > 0 ? distance / speed : .infinity
        let margin = budget - t - timeHome
        return Status(
            distance: distance, isAtLaunch: false, returnSpeed: speed, timeHome: timeHome, margin: margin,
            isDue: margin <= 0)
    }

    /// The latest fix's distance, carried on at its reading for the time since, so a late or
    /// missing fix cannot shorten the way home, m; 0 before the first fix.
    private func carriedDistance(at t: Double) -> Double {
        guard let lastFix else { return 0 }
        return lastFix.distance + max(0, t - lastFix.t) * lastFix.speed
    }

    /// Checks the alert at session time `t`, s, after each fix and once a second. Returns
    /// true when it fires (the first time, or a repeat). `suppressed` holds it back without
    /// using up a repeat, while something more urgent owns the alerts (a man-overboard
    /// mark): the next check after that fires if it is still due.
    public mutating func check(at t: Double, suppressed: Bool = false) -> Bool {
        guard t.isFinite else { return false }
        let status = status(at: t)
        if status.isAtLaunch { return false }
        if let margin = status.margin, margin >= config.rearmMargin { isDismissed = false }
        guard status.isDue, !isDismissed, !suppressed else { return false }
        if let lastAlertTime {
            guard t - lastAlertTime >= config.repeatInterval else { return false }
            if let lastAlertDistance, let distance = status.distance,
                distance <= lastAlertDistance - config.homingProgress
            {
                // Heading home: no repeat, and the next one needs as much progress again.
                self.lastAlertTime = t
                self.lastAlertDistance = distance
                return false
            }
        }
        lastAlertTime = t
        lastAlertDistance = status.distance
        alerts += 1
        return true
    }

    /// The user dismissed the alert: no repeats until the margin recovers to `rearmMargin`
    /// or the boat is back at launch.
    public mutating func dismiss() {
        guard alerts > 0 else { return }
        isDismissed = true
    }

    /// `factor` × the time-weighted mean reading over the away time in the trailing window,
    /// counting uncredited time and the time since the last fix as stopped; nil with no away
    /// time in it yet.
    func returnSpeed(at t: Double) -> Double? {
        guard let lastFix, let first = firstFixTime else { return nil }
        // Without a trusted reading yet, away time counts once `firstReadingWait` is over.
        let waited = first + config.firstReadingWait
        guard let origin = origin ?? (t >= waited ? waited : nil) else { return nil }
        let start = max(t - config.window, origin)
        var time = 0.0
        var distance = 0.0
        for step in steps {
            time += Self.overlap(step.end - step.duration, step.end, from: start, to: t)
            distance += step.speed * Self.overlap(step.end - step.credited, step.end, from: start, to: t)
        }
        // The time since the last fix counts as stopped, unless the boat is still at launch.
        if carriedDistance(at: t) > config.atLaunchRadius { time += Self.overlap(lastFix.t, t, from: start, to: t) }
        guard time > 0 else { return nil }
        return config.factor * distance / time
    }

    private static func overlap(_ a: Double, _ b: Double, from start: Double, to end: Double) -> Double {
        max(0, min(b, end) - max(a, start))
    }

    private mutating func prune(before start: Double) {
        let stale = steps.prefix { $0.end <= start }.count
        if stale > 0 { steps.removeFirst(stale) }
    }
}
