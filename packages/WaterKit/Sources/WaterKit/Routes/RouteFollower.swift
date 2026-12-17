import Foundation

/// Which way to steer to get back onto the leg.
public enum SteerSide: String, Sendable, Hashable, Codable, CaseIterable {
    case port
    case starboard
}

/// The wind the laylines to the active waypoint use, chosen by the caller (the user's wind,
/// held as the windward mark holds it; instrument wind in Phase 6).
public struct RouteWind: Sendable, Hashable {
    /// Where the wind is from, degrees true.
    public var from: Double
    /// The tacking angle, degrees, more than 0 and less than 180.
    public var tackAngle: Double

    public init(from: Double, tackAngle: Double) {
        self.from = from
        self.tackAngle = tackAngle
    }

    var isValid: Bool { from.isFinite && tackAngle.isFinite && tackAngle > 0 && tackAngle < 180 }
}

/// What following the route shows after one fix.
public struct RouteReading: Sendable, Hashable {
    /// The fix's time, session s.
    public var t: Double
    /// How long before the time asked for the fix was taken, s (`RouteFollower.reading(at:)`).
    public var positionAge: Double
    /// No fix for longer than `staleAfter`: show the reading as old.
    public var isStale: Bool
    /// The active waypoint and its position in the route.
    public var waypointIndex: Int
    public var waypoint: Waypoint
    /// Great-circle distance to the active waypoint, m.
    public var distance: Double
    /// Initial great-circle bearing to the active waypoint, degrees true; nil on top of it.
    public var bearing: Double?
    /// Distance off the leg, m: positive to the right of it (steer port), negative to the
    /// left (steer starboard). Nil for a leg of zero length.
    public var crossTrack: Double?
    /// Which way to steer back onto the leg; nil within `onLegWithin` of it or without a leg.
    public var steer: SteerSide?
    /// Velocity made good on course to the active waypoint: the time-weighted mean of Doppler
    /// speed × cos(course − bearing) over `vmcWindow`, m/s, negative going away. Nil without
    /// enough usable fixes.
    public var vmc: Double?
    /// Distance ÷ `vmc`, s; nil while `vmc` is under `minimumClosingSpeed`.
    public var timeToWaypoint: Double?
    /// Distance along the route to its end: to the active waypoint, then along the legs
    /// after it, m.
    public var distanceToEnd: Double
    /// `timeToWaypoint`, plus the legs after the active waypoint at the mean Doppler speed
    /// over the same window, s; nil when either is unknown.
    public var timeToEnd: Double?
    /// The laylines to the active waypoint for the caller's wind; nil without one, inside
    /// the arrival radius, or on top of the waypoint.
    public var layline: LaylineStatus?

    /// Session time the active waypoint is reached at this VMC, s.
    public var waypointArrivalTime: Double? { timeToWaypoint.map { t + $0 } }
    /// Session time the route's end is reached, s.
    public var endArrivalTime: Double? { timeToEnd.map { t + $0 } }
}

/// A waypoint reached.
public struct RouteArrival: Sendable, Hashable {
    public enum Kind: String, Sendable, Hashable, Codable {
        /// Inside the waypoint's arrival radius.
        case radius
        /// Past the line through the waypoint at right angles to the leg, having been
        /// before it on this leg.
        case passedAbeam
    }

    public var waypointIndex: Int
    public var waypoint: Waypoint
    /// The fix's time, session s.
    public var t: Double
    public var kind: Kind
    /// The route's last waypoint: following has finished.
    public var isRouteEnd: Bool
}

/// Follows a route from GPS fixes: the active waypoint, bearing and distance to it, the
/// cross-track error, VMC and time to go, and arrivals (docs/metrics.md, "Following a
/// route"). Causal, like the live analyzers: feed it accepted fixes in time order (session
/// s). Speeds are Doppler readings only, never derived from positions. Not for navigation.
///
/// **Legs.** The first leg runs from where the boat was at the first fix to the first
/// waypoint; each later leg from the waypoint before. `restartLeg()` starts the active leg
/// from the next fix instead, and `select(_:)` makes another waypoint active.
///
/// **Arrival.** A waypoint is reached inside its arrival radius, or on passing the line
/// through it at right angles to the leg having been before that line on this leg (a boat
/// that misses the circle still moves on). Then the next waypoint becomes active, and the
/// same fix is checked against it. After the last waypoint following has finished.
public struct RouteFollower: Sendable {
    public struct Config: Sendable, Hashable {
        /// A course is used only at or above this Doppler speed, m/s, and only with a
        /// reported accuracy this good or better (or none reported), degrees.
        public var minSpeedForCourse = 0.5
        public var maxCourseAccuracy = 30.0
        /// VMC and the mean speed average this much trailing time, s.
        public var vmcWindow = 30.0
        /// Fixes further apart than this break the averages, s (the engine's limit).
        public var maxObservedGap = SessionEngine.maxObservedGap
        /// Times to go need at least this VMC toward the waypoint, m/s.
        public var minimumClosingSpeed = 0.3
        /// Longer times to go are not shown, s.
        public var maximumTimeToGo = 7 * 24 * 3600.0
        /// A reading is stale this long after its fix, s.
        public var staleAfter = 5.0
        /// Closer to the leg than this, m, there is no side to steer to.
        public var onLegWithin = 1.0
        /// Decides which Doppler readings are trusted.
        public var gps = GPSFilter.Config()

        public init() {}
    }

    public let config: Config
    /// The route's waypoints in order.
    public let waypoints: [Waypoint]
    /// The active waypoint's index; `waypoints.count` once finished.
    public private(set) var activeIndex: Int
    /// When the last waypoint was reached, session s; nil while following.
    public private(set) var finishedAt: Double?
    /// The reading from the latest fix, whatever its age (see `reading(at:)`).
    public private(set) var latest: RouteReading?

    /// Where the active leg starts; nil until the next fix sets it.
    private var legStart: (latitude: Double, longitude: Double)?
    /// The boat has been before the line abeam the active waypoint on this leg.
    private var beenBeforeAbeam = false
    private var lastFixTime: Double?
    /// (fix time, step s, value) over the trailing window.
    private var vmcSamples: [(t: Double, duration: Double, value: Double)] = []
    private var speedSamples: [(t: Double, duration: Double, value: Double)] = []
    /// Length of the legs after each waypoint to the route's end, m.
    private let remainingAfter: [Double]

    /// Follows `waypoints` (at least one, each valid) from `startIndex`; nil otherwise.
    public init?(waypoints: [Waypoint], startingAt startIndex: Int = 0, config: Config = Config()) {
        guard !waypoints.isEmpty, waypoints.allSatisfy(\.isValid), waypoints.indices.contains(startIndex)
        else { return nil }
        self.config = config
        self.waypoints = waypoints
        activeIndex = startIndex
        var remaining = [Double](repeating: 0, count: waypoints.count)
        for index in waypoints.indices.dropLast().reversed() {
            remaining[index] = remaining[index + 1] + RouteLeg(from: waypoints[index], to: waypoints[index + 1]).distance
        }
        remainingAfter = remaining
        legStart = startIndex > 0 ? Self.position(of: waypoints[startIndex - 1]) : nil
    }

    /// Follows `route` with its waypoints from `waypoints`.
    public init(route: Route, waypoints: [Waypoint], config: Config = Config()) throws(Route.Problem) {
        let resolved = try route.resolved(in: waypoints)
        // `resolved` is not empty and every waypoint in it is valid.
        self.init(waypoints: resolved, config: config)!
    }

    public var isFinished: Bool { finishedAt != nil }

    /// The latest reading, with its age at session time `t`; nil before the first fix and
    /// once finished.
    public func reading(at t: Double) -> RouteReading? {
        guard var reading = latest else { return nil }
        reading.positionAge = t.isFinite ? max(0, t - reading.t) : 0
        reading.isStale = reading.positionAge > config.staleAfter
        return reading
    }

    // MARK: Controls

    /// Makes the waypoint at `index` active, on the leg from the waypoint before it (from the
    /// next fix for the first waypoint). Following resumes if it had finished.
    public mutating func select(_ index: Int) {
        guard waypoints.indices.contains(index) else { return }
        activeIndex = index
        finishedAt = nil
        startLeg(from: index > 0 ? Self.position(of: waypoints[index - 1]) : nil)
    }

    /// Starts the active leg from the next fix: the cross-track error is measured from there.
    public mutating func restartLeg() {
        guard !isFinished else { return }
        startLeg(from: nil)
    }

    // MARK: Fixes

    /// Feeds one accepted fix, with the wind for the laylines if any. `isAnchor`: the engine
    /// accepted it as a new GPS anchor (after a long gap, or recovering from rejected fixes).
    /// Returns the waypoints it reached, in order. Fixes out of time order or with invalid
    /// values change nothing.
    @discardableResult
    public mutating func ingest(_ fix: GPSFix, wind: RouteWind? = nil, isAnchor: Bool = false) -> [RouteArrival] {
        guard fix.t.isFinite, fix.latitude.isFinite, fix.longitude.isFinite, abs(fix.latitude) <= 90,
            abs(fix.longitude) <= 180
        else { return [] }
        if let lastFixTime, fix.t <= lastFixTime { return [] }
        let step = isAnchor ? nil : lastFixTime.map { fix.t - $0 }
        lastFixTime = fix.t
        guard !isFinished else { return [] }
        if legStart == nil { legStart = (fix.latitude, fix.longitude) }

        var arrivals: [RouteArrival] = []
        while let kind = arrival(at: fix) {
            let waypoint = waypoints[activeIndex]
            let isEnd = activeIndex == waypoints.count - 1
            arrivals.append(
                RouteArrival(waypointIndex: activeIndex, waypoint: waypoint, t: fix.t, kind: kind, isRouteEnd: isEnd))
            if isEnd {
                activeIndex = waypoints.count
                finishedAt = fix.t
                latest = nil
                return arrivals
            }
            activeIndex += 1
            startLeg(from: Self.position(of: waypoint))
        }

        let waypoint = waypoints[activeIndex]
        let distance = Geo.distance(
            lat1: fix.latitude, lon1: fix.longitude, lat2: waypoint.latitude, lon2: waypoint.longitude)
        let bearing =
            distance >= RouteGeometry.zeroLength
            ? Geo.bearing(lat1: fix.latitude, lon1: fix.longitude, lat2: waypoint.latitude, lon2: waypoint.longitude)
            : nil
        let crossTrack = legPosition(of: fix)?.crossTrack
        let steer: SteerSide? = crossTrack.flatMap {
            abs($0) < config.onLegWithin ? nil : $0 > 0 ? .port : .starboard
        }

        let speed = config.gps.trustedSpeed(of: fix)
        let course = usableCourse(fix, speed: speed)
        observe(t: fix.t, step: step, speed: speed, course: course, bearing: bearing)
        let vmc = Self.mean(of: vmcSamples, at: fix.t, window: config.vmcWindow)
        let meanSpeed = Self.mean(of: speedSamples, at: fix.t, window: config.vmcWindow)
        let timeToWaypoint: Double? =
            if let vmc, vmc >= config.minimumClosingSpeed, distance / vmc <= config.maximumTimeToGo {
                distance / vmc
            } else { nil }
        let after = remainingAfter[activeIndex]
        let timeToEnd: Double? =
            if let timeToWaypoint {
                if after == 0 {
                    timeToWaypoint
                } else if let meanSpeed, meanSpeed >= config.minimumClosingSpeed,
                    timeToWaypoint + after / meanSpeed <= config.maximumTimeToGo
                {
                    timeToWaypoint + after / meanSpeed
                } else { nil }
            } else { nil }
        let layline: LaylineStatus? =
            if let wind, wind.isValid, let bearing, distance > waypoint.arrivalRadius {
                LaylineStatus.toward(bearing: bearing, windFrom: GPSFilter.normalize(wind.from), tackAngle: wind.tackAngle)
            } else { nil }

        latest = RouteReading(
            t: fix.t, positionAge: 0, isStale: false, waypointIndex: activeIndex, waypoint: waypoint,
            distance: distance, bearing: bearing, crossTrack: crossTrack, steer: steer, vmc: vmc,
            timeToWaypoint: timeToWaypoint, distanceToEnd: distance + after, timeToEnd: timeToEnd, layline: layline)
        return arrivals
    }

    // MARK: Private

    private static func position(of waypoint: Waypoint) -> (latitude: Double, longitude: Double) {
        (waypoint.latitude, waypoint.longitude)
    }

    private mutating func startLeg(from start: (latitude: Double, longitude: Double)?) {
        legStart = start
        beenBeforeAbeam = false
        // VMC was toward the old waypoint; the mean speed still holds.
        vmcSamples = []
        latest = nil
    }

    private func legPosition(of fix: GPSFix) -> RouteGeometry.LegPosition? {
        guard let legStart else { return nil }
        let waypoint = waypoints[activeIndex]
        return RouteGeometry.position(
            latitude: fix.latitude, longitude: fix.longitude, from: legStart,
            to: (waypoint.latitude, waypoint.longitude))
    }

    /// How `fix` reaches the active waypoint, if it does; notes a fix before the line abeam.
    private mutating func arrival(at fix: GPSFix) -> RouteArrival.Kind? {
        let waypoint = waypoints[activeIndex]
        let distance = Geo.distance(
            lat1: fix.latitude, lon1: fix.longitude, lat2: waypoint.latitude, lon2: waypoint.longitude)
        if distance <= waypoint.arrivalRadius { return .radius }
        guard let position = legPosition(of: fix) else { return nil }
        if !position.isPastEnd {
            beenBeforeAbeam = true
            return nil
        }
        return beenBeforeAbeam ? .passedAbeam : nil
    }

    private func usableCourse(_ fix: GPSFix, speed: Double?) -> Double? {
        guard let speed, speed >= config.minSpeedForCourse, let course = fix.course, course.isFinite, course >= 0
        else { return nil }
        if let accuracy = fix.courseAccuracy,
            !(accuracy.isFinite && accuracy >= 0 && accuracy <= config.maxCourseAccuracy)
        {
            return nil
        }
        return GPSFilter.normalize(course)
    }

    /// Adds this step to the VMC and speed windows. A trusted speed too slow for a course
    /// makes no VMC (0); a fix with no trusted speed adds nothing. A GPS gap or a new anchor
    /// clears both windows.
    private mutating func observe(t: Double, step: Double?, speed: Double?, course: Double?, bearing: Double?) {
        guard let step, step <= config.maxObservedGap else {
            vmcSamples.removeAll()
            speedSamples.removeAll()
            return
        }
        if let speed {
            speedSamples.append((t, step, speed))
            if bearing != nil {
                if speed < config.minSpeedForCourse {
                    vmcSamples.append((t, step, 0))
                } else if let course, let bearing {
                    let off = GPSFilter.signedDifference(from: course, to: bearing) * .pi / 180
                    vmcSamples.append((t, step, speed * cos(off)))
                }
            }
        }
        let windowStart = t - config.vmcWindow
        vmcSamples.removeAll { $0.t <= windowStart }
        speedSamples.removeAll { $0.t <= windowStart }
    }

    /// The time-weighted mean of `samples` over the trailing `window` ending at `t`.
    private static func mean(of samples: [(t: Double, duration: Double, value: Double)], at t: Double, window: Double)
        -> Double?
    {
        let windowStart = t - window
        var time = 0.0
        var total = 0.0
        for sample in samples {
            let inside = min(sample.duration, sample.t - windowStart)
            time += inside
            total += sample.value * inside
        }
        return time > 0 ? total / time : nil
    }
}
