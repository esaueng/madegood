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
/// lower of the trusted Doppler readings at its two ends, and that reading stands for the
/// step only when the step is no longer than `maxCreditedStep` (about one fix interval at
/// 1 Hz), never for time the engine counted as paused: across a longer step the boat may have
/// stopped unseen. Every other second away from launch (rests, pauses, GPS gaps, slow fix
/// cadences, untrusted readings, and the time since the last fix) still counts in the
/// denominator, as stopped. There are no per-fix floors or thresholds, so the speed is a
/// plain weighted mean that rises only with a higher reading or more credited time: removing
/// or lowering any reading can only make the alert earlier.
///
/// That mean is capped by what the fixes' positions support: `factor` × the path over the
/// same away time, measured between fixes at least `pathChunk` apart (a chord never longer
/// than the path). Doppler stays the speed; positions only lower it, so a receiver reading a
/// steady bias while the boat sits still cannot hold the alert off.
///
/// Time with no fix is doubt too: more than `maxObservedGap` after the last fix, the time
/// home is at least that time ÷ `factor` (the boat may have paddled away all along), even
/// when the last fix was at launch.
///
/// Two places are left out of the mean, as neither is part of the outing's pace:
/// - time within `atLaunchRadius` of launch (rigging, launching, a break back at the beach);
/// - the session's first seconds before its first trusted reading, at most
///   `firstReadingWait` of session time from the first fix (a receiver whose Doppler is not
///   usable yet, which would otherwise read as a boat that has not moved and alert at once).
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
        /// A step longer than this is credited nothing, s: its time counts as stopped. A
        /// Doppler reading is one moment; across a longer step the boat may have stopped in
        /// between unseen. A little over the 1 Hz fix interval.
        public var maxCreditedStep = 1.5
        /// The return speed is at most `factor` × the path between fixes at least this far
        /// apart, s, over the away time: long enough that position noise at rest adds little,
        /// short enough that turns cut little off the path. Provisional.
        public var pathChunk = 30.0
        /// More than this after the last fix, s, the time since may all have been spent
        /// paddling away: the time home is at least that time ÷ `factor`, and a last fix at
        /// launch no longer counts as at launch.
        public var maxObservedGap = SessionEngine.maxObservedGap
        /// The first this many seconds of the session from its first fix, s, before the first
        /// trusted reading, are left out of the mean rather than counted as stopped. Session
        /// time, so a missing reading can only shorten it.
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
        /// Where it started (the fix before) and ended.
        var from: (latitude: Double, longitude: Double)
        var to: (latitude: Double, longitude: Double)
        /// The fix before was away from launch too: it continues the step before it.
        var joined: Bool
    }

    private var launch: (latitude: Double, longitude: Double)?
    private var firstFixTime: Double?
    private var lastFix: (t: Double, distance: Double, speed: Double)?
    private var lastPosition: (latitude: Double, longitude: Double)?
    private var lastWasAway = false
    private var lastMovingTime: Double?
    /// The latest fix's trusted Doppler reading, m/s; nil when it had none.
    private var lastReading: Double?
    /// Away time counts from here: the first trusted reading, or `firstReadingWait` after the
    /// first fix, whichever is sooner.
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
            lastPosition = (fix.latitude, fix.longitude)
            lastReading = reading
            if reading != nil { origin = fix.t }
            return
        }
        let distance = Geo.distance(
            lat1: fix.latitude, lon1: fix.longitude, lat2: launch.latitude, lon2: launch.longitude)
        let isAtLaunch = !(distance > config.atLaunchRadius)
        let dt = fix.t - previous.t
        if origin == nil {
            // Session time from the first fix: a reading missing at launch never moves it
            // later.
            if reading != nil {
                origin = min(fix.t, first + config.firstReadingWait)
            } else if fix.t >= first + config.firstReadingWait {
                origin = first + config.firstReadingWait
            }
        }
        if !isAtLaunch {
            // The reading stands for the step when it is short, never for paused
            // time. Within the gap limit the engine's moving time says how much of the step was
            // not paused (a pause and resume inside it, an auto-pause). Beyond it the engine adds
            // moving time only for a gap it bridges, so its moving time says nothing about a
            // pause there; the pause state after the step does.
            // The step's speed is the lower of the readings at its two ends: a speed that rose
            // during the step counts at the old one, one that fell at the new one.
            // A step longer than `maxCreditedStep` is credited nothing.
            var credited = 0.0
            let speed = min(reading ?? 0, lastReading ?? 0)
            if speed > 0, pauseState == .moving, dt <= config.maxCreditedStep {
                let unpaused = dt <= SessionEngine.maxObservedGap ? (moved ?? 0) : dt
                credited = max(0, min(dt, unpaused))
            }
            steps.append(
                Step(
                    end: fix.t, duration: dt, credited: credited, speed: speed, from: lastPosition ?? launch,
                    to: (fix.latitude, fix.longitude), joined: lastWasAway))
        }
        lastFix = (fix.t, distance, reading ?? 0)
        lastPosition = (fix.latitude, fix.longitude)
        lastWasAway = !isAtLaunch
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
        // The time home of the time since the last fix, once it is longer than a gap: the
        // boat may have paddled away all along, at the pace it would come back at ÷ `factor`.
        let unseen = unobservedTimeHome(at: t)
        if !(distance > config.atLaunchRadius), unseen == nil {
            return Status(
                distance: distance, isAtLaunch: true, returnSpeed: nil, timeHome: 0, margin: nil, isDue: false)
        }
        let speed = returnSpeed(at: t)
        let atLaunch = !(distance > config.atLaunchRadius)
        let fromDistance: Double? = atLaunch ? 0 : speed.map { $0 > 0 ? distance / $0 : .infinity }
        guard let timeHome = [fromDistance, unseen].compactMap({ $0 }).max() else {
            return Status(
                distance: distance, isAtLaunch: false, returnSpeed: nil, timeHome: nil, margin: nil,
                isDue: t >= budget)
        }
        let margin = budget - t - timeHome
        return Status(
            distance: distance, isAtLaunch: false, returnSpeed: speed, timeHome: timeHome, margin: margin,
            isDue: margin <= 0)
    }

    /// More than `maxObservedGap` after the last fix, that time ÷ `factor`, s; nil before.
    private func unobservedTimeHome(at t: Double) -> Double? {
        guard let lastFix else { return nil }
        let unseen = t - lastFix.t
        return unseen > config.maxObservedGap ? unseen / config.factor : nil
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
    /// counting uncredited time and the time since the last fix as stopped, and at most
    /// `factor` × the path the fixes support over that time; nil with no away time in it yet.
    func returnSpeed(at t: Double) -> Double? {
        guard let lastFix, let first = firstFixTime else { return nil }
        // Without a trusted reading yet, away time counts once `firstReadingWait` is over.
        let waited = first + config.firstReadingWait
        guard let origin = origin.map({ min($0, waited) }) ?? (t >= waited ? waited : nil) else { return nil }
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
        return config.factor * min(distance, path(from: start, to: t)) / time
    }

    /// The path the fixes away from launch support between `start` and `t`, m: the straight
    /// lines between fixes at least `pathChunk` apart, and to the last one in each stretch
    /// away, never across a visit to launch. A chord is never longer than the path it cuts,
    /// and a step that began before `start` adds nothing.
    private func path(from start: Double, to t: Double) -> Double {
        var total = 0.0
        var anchor: (t: Double, point: (latitude: Double, longitude: Double))?
        var last: (latitude: Double, longitude: Double)?
        func close() {
            if let anchor, let last { total += Self.distance(anchor.point, last) }
            anchor = nil
            last = nil
        }
        for step in steps where step.end > start && step.end <= t {
            if anchor == nil || !step.joined {
                close()
                let begin = step.end - step.duration
                if begin >= start {
                    anchor = (begin, step.from)
                } else {
                    anchor = (step.end, step.to)
                    last = step.to
                    continue
                }
            }
            last = step.to
            if let current = anchor, step.end - current.t >= config.pathChunk {
                total += Self.distance(current.point, step.to)
                anchor = (step.end, step.to)
            }
        }
        close()
        return total
    }

    private static func distance(
        _ a: (latitude: Double, longitude: Double), _ b: (latitude: Double, longitude: Double)
    ) -> Double {
        Geo.distance(lat1: a.latitude, lon1: a.longitude, lat2: b.latitude, lon2: b.longitude)
    }

    private static func overlap(_ a: Double, _ b: Double, from start: Double, to end: Double) -> Double {
        max(0, min(b, end) - max(a, start))
    }

    private mutating func prune(before start: Double) {
        let stale = steps.prefix { $0.end <= start }.count
        if stale > 0 { steps.removeFirst(stale) }
    }
}
