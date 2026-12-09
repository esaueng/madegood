import Foundation

/// Back to launch (docs/metrics.md "Back to launch and turnaround"): the session's launch
/// point, and the distance, bearing and estimated time back to it from each accepted fix.
/// Not for navigation: the distance is a straight line, which can cross land.
///
/// Feed it every fix the `SessionEngine` accepts, in time order, with the engine's pause
/// state and moving time after that fix. Speeds are Doppler readings only
/// (`GPSFilter.Config.trustedSpeed`), never derived from positions.
///
/// A step between fixes counts as travel only when it is no GPS gap, the engine is moving
/// after it, its own Doppler speed is at least `minTravelSpeed`, and the time-weighted mean
/// Doppler speed over the trailing `travelWindow` (this step included) is at least
/// `minTravelMeanSpeed`; and then only for as much of it as the engine added to moving time
/// (none across a pause or resume). Sitting still adds nothing, even when single readings
/// at rest jitter above the floor, so a stopped boat keeps the time home from its earlier
/// travel.
///
/// The time home is the distance to launch over a return speed. The turnaround alert must
/// fail early, never late: any doubt about the speed makes the time home longer, never
/// shorter and never missing.
/// 1. **Return travel.** The speed made good toward launch, `speed × cos(course − bearing to
///    launch)`, averaged (time-weighted) over the most recent `returnWindow` of return-direction
///    travel: travel steps whose course is within `returnCone` of the bearing to launch. A
///    headwind or a foul current on the way back shows up here. Used once there is at least
///    `minReturnTravel` of it.
/// 2. **Outbound.** Before that, `outboundFactor` × the time-weighted mean Doppler speed over
///    all travel so far.
/// 3. **Conservative.** With no travel counted, `conservativeSpeed` (a slow paddle), so a
///    boat away from launch always has a time home.
///
/// A measured speed slower than `conservativeSpeed` is kept as it is: raising it would make
/// the alert later.
public struct ReturnToLaunch: Sendable {
    public struct Config: Sendable, Hashable {
        /// Fixes further apart than this are a GPS gap: the step across it counts toward no
        /// window, and the fix after it cannot raise the alert, s (the engine's limit).
        public var maxObservedGap = SessionEngine.maxObservedGap
        /// A course is used only at or above this Doppler speed, m/s, and only with a reported
        /// accuracy this good or better (or none reported), degrees.
        public var minSpeedForCourse = 0.5
        public var maxCourseAccuracy = 30.0
        /// A fix is return-direction travel when its course is within this of the bearing to
        /// launch, degrees.
        public var returnCone = 45.0
        /// How much of the latest return-direction travel the return speed averages, s.
        public var returnWindow = 600.0
        /// Return-direction travel needed before the return speed replaces the outbound one, s.
        public var minReturnTravel = 60.0
        /// A step counts as travel only when its own Doppler reading is at least this, m/s: a
        /// reading at rest never counts as zero-speed travel.
        public var minTravelSpeed = 0.2
        /// ... and only when the time-weighted mean of the Doppler readings over the trailing
        /// `travelWindow` is at least `minTravelMeanSpeed`, m/s. One reading cannot tell a
        /// slow paddler (0.3–0.4 m/s) from the jitter of a boat at rest (0.1–0.3 m/s); twenty
        /// seconds of them can: the jitter averages to about 0.15 m/s, slow paddling stays at
        /// its speed. 20 s also bounds what the end of a stop can still credit.
        public var travelWindow = 20.0
        public var minTravelMeanSpeed = 0.25
        /// The share of the mean travel speed assumed for the way back before any return
        /// travel: a conservative guess, as the way back may be into the wind or current.
        public var outboundFactor = 0.8
        /// The return speed assumed away from launch before any travel is counted, m/s: a slow
        /// paddle, so the time home is long and the alert early. Stop-and-go paddling that no
        /// travel test can tell from a boat at rest still gets a time home.
        public var conservativeSpeed = 0.2
        /// Within this of launch the boat is at launch: no bearing (it would be noise), no time
        /// home, no return-direction travel and no alert, m.
        public var atLaunchRadius = 50.0
        /// An estimate is shown for this long after its fix, s.
        public var freshFor = 10.0
        /// Decides which Doppler readings are trusted.
        public var gps = GPSFilter.Config()

        public init() {}
    }

    /// The first fix the engine accepted in the session (its GPS cleaning sets the accuracy
    /// rules).
    public struct LaunchPoint: Sendable, Hashable, Codable {
        public var latitude: Double
        public var longitude: Double
        /// Seconds since the session start.
        public var t: Double
        /// Horizontal accuracy radius, m.
        public var horizontalAccuracy: Double?

        public init(latitude: Double, longitude: Double, t: Double, horizontalAccuracy: Double? = nil) {
            self.latitude = latitude
            self.longitude = longitude
            self.t = t
            self.horizontalAccuracy = horizontalAccuracy
        }
    }

    /// Where the return speed came from.
    public enum Basis: String, Sendable, Hashable, Codable {
        /// Speed made good toward launch on recent return-direction travel.
        case returnTravel
        /// `outboundFactor` × the mean travel speed.
        case outbound
        /// No travel counted yet: `conservativeSpeed`. A rough, long estimate.
        case conservative
    }

    /// The way back from one fix.
    public struct Estimate: Sendable, Hashable {
        /// The fix's time, seconds since the session start.
        public var t: Double
        /// Great-circle distance to launch, m.
        public var distance: Double
        /// Within `atLaunchRadius` of launch.
        public var isAtLaunch: Bool
        /// Initial great-circle bearing to launch, degrees true; nil at launch.
        public var bearing: Double?
        /// Arrow rotation, degrees: relative to the course while it is usable, else from true
        /// north (the bearing). Nil at launch.
        public var arrow: Double?
        public var isCourseRelative: Bool
        /// This fix's speed made good toward launch, m/s (negative going away); nil without a
        /// usable course or away from launch.
        public var speedTowardLaunch: Double?
        /// The speed the time home assumes, m/s.
        public var returnSpeed: Double?
        public var basis: Basis?
        /// Estimated time back to launch, s: 0 at launch. Away from launch there is always one
        /// (see `Basis.conservative`); nil only from an older reader.
        public var timeHome: Double?
        /// The fix came within `maxObservedGap` of the one before it: not the first fix after
        /// a GPS gap (or of the session).
        public var isObserved: Bool

        public init(
            t: Double, distance: Double, isAtLaunch: Bool, bearing: Double?, arrow: Double?, isCourseRelative: Bool,
            speedTowardLaunch: Double?, returnSpeed: Double?, basis: Basis?, timeHome: Double?, isObserved: Bool
        ) {
            self.t = t
            self.distance = distance
            self.isAtLaunch = isAtLaunch
            self.bearing = bearing
            self.arrow = arrow
            self.isCourseRelative = isCourseRelative
            self.speedTowardLaunch = speedTowardLaunch
            self.returnSpeed = returnSpeed
            self.basis = basis
            self.timeHome = timeHome
            self.isObserved = isObserved
        }
    }

    public let config: Config
    public private(set) var launch: LaunchPoint?
    /// The estimate from the latest fix, whatever its age (see `estimate(at:)`).
    public private(set) var latest: Estimate?

    private var lastFixTime: Double?
    /// The engine's moving time at the last fix, s.
    private var lastMovingTime: Double?
    /// Return-direction travel, oldest first: (duration s, speed made good × duration m).
    private var returnSamples: [(duration: Double, made: Double)] = []
    private var returnStart = 0
    private var returnTime = 0.0
    private var returnMade = 0.0
    /// Trusted Doppler readings of the steps in the trailing `travelWindow`, oldest first:
    /// (fix time s, step duration s, speed m/s). Cleared at a GPS gap.
    private var recent: [(t: Double, duration: Double, speed: Double)] = []
    /// The time-weighted mean of `recent` over the window at the latest fix, m/s.
    private(set) var trailingSpeed: Double?
    /// All travel steps: time, s, and Doppler speed × time, m.
    private var travelTime = 0.0
    private var travelDistance = 0.0

    public init(config: Config = Config()) {
        self.config = config
    }

    /// Return-direction travel counted so far, up to `returnWindow`, s.
    public var returnTravelTime: Double { returnTime }
    /// Travel counted so far, s.
    public var outboundTravelTime: Double { travelTime }

    /// The latest estimate while it is fresh (its fix at most `freshFor` before `t`), else nil.
    public func estimate(at t: Double) -> Estimate? {
        guard let latest, t - latest.t <= config.freshFor else { return nil }
        return latest
    }

    /// Feeds one fix the engine accepted, with the engine's pause state and moving time
    /// (`LiveMetrics.movingTime`, s) after it. Fixes out of time order or with invalid values
    /// are ignored. Returns the new estimate.
    @discardableResult
    public mutating func ingest(_ fix: GPSFix, pauseState: LiveMetrics.PauseState, movingTime: Double) -> Estimate? {
        guard fix.t.isFinite, fix.latitude.isFinite, fix.longitude.isFinite, abs(fix.latitude) <= 90,
            abs(fix.longitude) <= 180
        else { return nil }
        if let lastFixTime, fix.t <= lastFixTime { return nil }
        let dt = lastFixTime.map { fix.t - $0 }
        lastFixTime = fix.t
        let observed = dt.map { $0 <= config.maxObservedGap } ?? false
        // Moving time the engine credited since the last fix: none across a manual pause and
        // resume, or while auto-paused. It can fall when an auto-pause is dated back.
        let moved = movingTime.isFinite ? lastMovingTime.map { max(0, movingTime - $0) } : nil
        if movingTime.isFinite { lastMovingTime = movingTime }

        guard let launch else {
            launch = LaunchPoint(
                latitude: fix.latitude, longitude: fix.longitude, t: fix.t, horizontalAccuracy: fix.horizontalAccuracy)
            latest = Estimate(
                t: fix.t, distance: 0, isAtLaunch: true, bearing: nil, arrow: nil, isCourseRelative: false,
                speedTowardLaunch: nil, returnSpeed: nil, basis: nil, timeHome: 0, isObserved: false)
            return latest
        }

        let distance = Geo.distance(
            lat1: fix.latitude, lon1: fix.longitude, lat2: launch.latitude, lon2: launch.longitude)
        let isAtLaunch = !(distance > config.atLaunchRadius)
        let bearing =
            isAtLaunch
            ? nil : Geo.bearing(lat1: fix.latitude, lon1: fix.longitude, lat2: launch.latitude, lon2: launch.longitude)
        let speed = config.gps.trustedSpeed(of: fix)
        let recentSpeed = observeRecent(t: fix.t, step: observed ? dt : nil, speed: speed)
        let course = usableCourse(fix, speed: speed)
        let offCourse = bearing.flatMap { bearing in course.map { Self.angle(between: $0, and: bearing) } }
        let madeGood = speed.flatMap { speed in offCourse.map { speed * cos($0 * .pi / 180) } }

        // Each fix stands for the step to it from the fix before, when nothing broke it, for
        // the part of it the engine counted as moving.
        if let dt, let moved, observed, pauseState == .moving, let speed, speed >= config.minTravelSpeed,
            let recentSpeed, recentSpeed >= config.minTravelMeanSpeed
        {
            let credited = min(dt, moved)
            if credited > 0 {
                travelTime += credited
                travelDistance += speed * credited
                if let offCourse, let madeGood, offCourse <= config.returnCone {
                    addReturn(duration: credited, made: madeGood * credited)
                }
            }
        }

        let (returnSpeed, basis) = isAtLaunch ? currentReturnSpeed() : currentReturnSpeedAway()
        let timeHome: Double? =
            if isAtLaunch { 0 } else if let returnSpeed, returnSpeed > 0 { distance / returnSpeed } else { nil }
        let arrow = bearing.map { bearing in course.map { Self.normalize(bearing - $0) } ?? bearing }
        latest = Estimate(
            t: fix.t, distance: distance, isAtLaunch: isAtLaunch, bearing: bearing, arrow: arrow,
            isCourseRelative: bearing != nil && course != nil, speedTowardLaunch: madeGood, returnSpeed: returnSpeed,
            basis: basis, timeHome: timeHome, isObserved: observed)
        return latest
    }

    /// Adds this step's trusted Doppler reading to the trailing window and returns the window's
    /// time-weighted mean speed, m/s; nil when it is empty. Each step stands for the time
    /// since the fix before it, and only the part of it inside the window counts: a long
    /// step that began before the window weighs only for its part inside. A GPS gap (`step`
    /// nil) clears it.
    private mutating func observeRecent(t: Double, step: Double?, speed: Double?) -> Double? {
        guard let step else {
            recent.removeAll()
            trailingSpeed = nil
            return nil
        }
        if let speed { recent.append((t, step, speed)) }
        let windowStart = t - config.travelWindow
        recent.removeAll { $0.t <= windowStart }
        var time = 0.0
        var distance = 0.0
        for sample in recent {
            let inside = min(sample.duration, sample.t - windowStart)
            time += inside
            distance += sample.speed * inside
        }
        trailingSpeed = time > 0 ? distance / time : nil
        return trailingSpeed
    }

    private func usableCourse(_ fix: GPSFix, speed: Double?) -> Double? {
        guard let speed, speed >= config.minSpeedForCourse, let course = fix.course, course.isFinite, course >= 0
        else { return nil }
        if let accuracy = fix.courseAccuracy,
            !(accuracy.isFinite && accuracy >= 0 && accuracy <= config.maxCourseAccuracy)
        {
            return nil
        }
        return Self.normalize(course)
    }

    private mutating func addReturn(duration: Double, made: Double) {
        returnSamples.append((duration, made))
        returnTime += duration
        returnMade += made
        // Keep the latest `returnWindow` of it, dropping whole steps from the front.
        while returnStart < returnSamples.count - 1,
            returnTime - returnSamples[returnStart].duration >= config.returnWindow
        {
            returnTime -= returnSamples[returnStart].duration
            returnMade -= returnSamples[returnStart].made
            returnStart += 1
        }
        if returnStart > 1_024, returnStart * 2 > returnSamples.count {
            returnSamples.removeFirst(returnStart)
            returnStart = 0
        }
    }

    /// The measured return speed: return travel, else outbound; nil before any travel.
    private func currentReturnSpeed() -> (Double?, Basis?) {
        if returnTime >= config.minReturnTravel, returnTime > 0, returnMade > 0 {
            return (returnMade / returnTime, .returnTravel)
        }
        if travelTime > 0, travelDistance > 0 {
            return (config.outboundFactor * travelDistance / travelTime, .outbound)
        }
        return (nil, nil)
    }

    /// Away from launch there is always a return speed: the measured one, or before any
    /// travel `conservativeSpeed`.
    private func currentReturnSpeedAway() -> (Double, Basis) {
        let (measured, basis) = currentReturnSpeed()
        if let measured, let basis { return (measured, basis) }
        return (config.conservativeSpeed, .conservative)
    }

    /// The unsigned angle between two directions, degrees in [0, 180].
    static func angle(between a: Double, and b: Double) -> Double {
        abs(GPSFilter.signedDifference(from: a, to: b))
    }

    static func normalize(_ degrees: Double) -> Double { GPSFilter.normalize(degrees) }
}

/// The turnaround alert (per sport: off or a time budget). It fires once, when the elapsed
/// time plus the estimated time home reaches the budget: time to turn back. See
/// docs/metrics.md "Back to launch and turnaround".
public struct TurnaroundAlert: Sendable, Hashable {
    /// The time budget, s since the session start.
    public let budget: Double
    public private(set) var hasFired = false

    public init?(budget: Double?) {
        guard let budget, budget > 0, budget.isFinite else { return nil }
        self.budget = budget
    }

    /// Time left before turning back, s (negative once past it): the budget less the elapsed
    /// time and the time home. Without a time home, the elapsed time alone counts.
    public func margin(elapsed: Double, estimate: ReturnToLaunch.Estimate?) -> Double {
        budget - elapsed - (estimate?.timeHome ?? 0)
    }

    /// Checks after an accepted fix: `estimate` is the tracker's estimate from that fix, and
    /// `elapsed` the session's elapsed time. Returns true the one time the alert fires.
    ///
    /// Never while paused (by hand, auto-pause or a vehicle leg), at launch, without an
    /// estimate, or on the first fix after a GPS gap. Without a time home (no travel speed
    /// yet, or one too slow to give one) the elapsed time alone is held against the budget.
    public mutating func update(
        elapsed: Double, estimate: ReturnToLaunch.Estimate?, pauseState: LiveMetrics.PauseState
    ) -> Bool {
        guard !hasFired, elapsed.isFinite, pauseState == .moving, let estimate, estimate.isObserved,
            !estimate.isAtLaunch
        else { return false }
        guard margin(elapsed: elapsed, estimate: estimate) <= 0 else { return false }
        hasFired = true
        return true
    }
}
