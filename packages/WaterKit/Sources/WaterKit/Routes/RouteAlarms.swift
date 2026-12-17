/// The alarms while following a route (docs/metrics.md, "Route alarms"): off course, arrival
/// at a waypoint and at the route's end, and lost GPS. Causal like `RouteFollower`: feed it
/// every reading and arrival from the follower, and call it about once a second between
/// fixes, so lost GPS is noticed without one. Times are on the follower's clock, s. It only
/// decides; the app plays the alarms through the haptic gate and spoken cues, below man
/// overboard and the anchor alarm. Not for navigation.
public struct RouteAlarms: Sendable {
    public struct Config: Sendable, Hashable, Codable {
        /// Cross-track error beyond this is off course, m.
        public var offCourseLimit = 100.0
        /// Back on course once the cross-track error is under this fraction of the limit, so
        /// a boat sailing along the limit does not alarm on every fix.
        public var backOnCourseFraction = 0.8
        /// Off course only after this long beyond the limit, s: one noisy fix never alarms.
        public var offCourseAfter = 5.0
        /// Fixes further apart than this, s, start that wait again: two fixes either side of
        /// a gap (the readings stale between them) are not 5 s off course. As
        /// `RouteFollower.Config.staleAfter`.
        public var maxFixGap = 5.0
        /// No fix for this long is lost GPS, s: longer than `RouteFollower`'s stale time, so
        /// the readings show as old before the alarm.
        public var gpsLostAfter = 10.0
        /// Off course and lost GPS alarm again this often while they last, s.
        public var repeatEvery = 60.0
        public var offCourse = true
        public var arrival = true
        public var gpsLost = true

        /// The limits the setting offers, m.
        public static let offCourseLimitRange = 10.0...5_000.0

        public init() {}
    }

    /// One alarm. Several from one update come most urgent first (`rank`).
    public enum Alarm: Sendable, Hashable {
        /// No fix for `gpsLostAfter`; again every `repeatEvery` while it lasts.
        case gpsLost
        /// Beyond the limit for `offCourseAfter`; again every `repeatEvery` while it lasts.
        /// `crossTrack` is signed as `RouteReading.crossTrack` (positive right of the leg).
        case offCourse(crossTrack: Double, steer: SteerSide?)
        /// The route's last waypoint reached: following has finished.
        case routeEnd(Waypoint)
        /// A waypoint reached; `next` is now active.
        case arrival(Waypoint, next: Waypoint?)
        /// A fix after lost GPS.
        case gpsRestored
        /// Back under the off-course limit's hysteresis.
        case backOnCourse

        /// Lower is more urgent: lost GPS first (every other value depends on a fix), then
        /// off course, the route's end, a waypoint, and the all-clears.
        public var rank: Int {
            switch self {
            case .gpsLost: 0
            case .offCourse: 1
            case .routeEnd: 2
            case .arrival: 3
            case .gpsRestored: 4
            case .backOnCourse: 5
            }
        }

        /// The alarm in words, for the banner and spoken cues: "Off course, 150 meters right
        /// of the leg. Steer port." Distances in `unit`, as `SpokenCue` says them.
        public func sentence(unit: DistanceUnit) -> String {
            switch self {
            case .gpsLost:
                return "GPS lost. Route readings are not current."
            case .offCourse(let crossTrack, let steer):
                let side = crossTrack > 0 ? "right" : "left"
                let off = "Off course, \(SpokenCue.distance(abs(crossTrack), unit: unit)) \(side) of the leg."
                guard let steer else { return off }
                return "\(off) Steer \(steer == .port ? "port" : "starboard")."
            case .routeEnd(let waypoint):
                return "Arrived at \(Self.name(waypoint)). End of route."
            case .arrival(let waypoint, let next):
                let arrived = "Arrived at \(Self.name(waypoint))."
                return next.map { "\(arrived) Next, \(Self.name($0))." } ?? arrived
            case .gpsRestored:
                return "GPS back."
            case .backOnCourse:
                return "Back on course."
            }
        }

        private static func name(_ waypoint: Waypoint) -> String {
            waypoint.name.isEmpty ? "the waypoint" : waypoint.name
        }

        /// Lost GPS and off course are warnings; the rest are news.
        public var isWarning: Bool {
            switch self {
            case .gpsLost, .offCourse: true
            case .routeEnd, .arrival, .gpsRestored, .backOnCourse: false
            }
        }
    }

    public var config: Config
    /// No fix for `gpsLostAfter` (whether or not that alarm is on).
    public private(set) var isGPSLost = false
    /// Beyond the off-course limit for `offCourseAfter`, until back under its hysteresis.
    public private(set) var isOffCourse = false
    /// When following started, for lost GPS before the first fix.
    private let startedAt: Double
    private var lastFixAt: Double?
    /// When the cross-track error first went beyond the limit, while not yet off course.
    private var beyondSince: Double?
    private var lastOffCourseAlarm: Double?
    private var lastGPSAlarm: Double?

    public init(config: Config = Config(), startedAt: Double) {
        self.config = config
        self.startedAt = startedAt
    }

    /// One fix's reading and the arrivals it made (`RouteFollower.ingest`). Returns the
    /// alarms due, most urgent first.
    public mutating func fix(_ reading: RouteReading?, arrivals: [RouteArrival], at t: Double) -> [Alarm] {
        var alarms: [Alarm] = []
        if isGPSLost {
            isGPSLost = false
            lastGPSAlarm = nil
            if config.gpsLost { alarms.append(.gpsRestored) }
        }
        if let previous = lastFixAt, t - previous > config.maxFixGap { beyondSince = nil }
        lastFixAt = max(lastFixAt ?? t, t)
        if !arrivals.isEmpty {
            // A new leg: its cross-track error starts again.
            isOffCourse = false
            beyondSince = nil
            lastOffCourseAlarm = nil
        }
        if config.arrival {
            for arrival in arrivals {
                if arrival.isRouteEnd {
                    alarms.append(.routeEnd(arrival.waypoint))
                } else {
                    let next = reading.map(\.waypoint)
                    alarms.append(.arrival(arrival.waypoint, next: next))
                }
            }
        }
        if let reading, !reading.isStale, let crossTrack = reading.crossTrack {
            alarms += judgeCourse(crossTrack: crossTrack, steer: reading.steer, at: t)
        }
        return Self.ordered(alarms)
    }

    /// Between fixes (about once a second): lost GPS, and the repeats of lasting alarms.
    public mutating func tick(at t: Double) -> [Alarm] {
        // A clock that went back restarts the repeat's wait from now, whether or not GPS is
        // still lost by the new clock.
        if let last = lastGPSAlarm, t < last { lastGPSAlarm = t }
        let since = t - (lastFixAt ?? startedAt)
        guard since >= config.gpsLostAfter else { return [] }
        isGPSLost = true
        // Off course can't be judged without a fix; it is judged again from the next one.
        isOffCourse = false
        beyondSince = nil
        lastOffCourseAlarm = nil
        guard config.gpsLost else { return [] }
        if let last = lastGPSAlarm, !Self.isDue(since: last, at: t, every: config.repeatEvery, reset: &lastGPSAlarm) {
            return []
        }
        lastGPSAlarm = t
        return [.gpsLost]
    }

    /// Follows a different leg (a waypoint chosen, the leg restarted, following resumed):
    /// the cross-track error starts again.
    public mutating func restartLeg() {
        isOffCourse = false
        beyondSince = nil
        lastOffCourseAlarm = nil
    }

    private mutating func judgeCourse(crossTrack: Double, steer: SteerSide?, at t: Double) -> [Alarm] {
        guard config.offCourse else {
            isOffCourse = false
            beyondSince = nil
            return []
        }
        let off = abs(crossTrack)
        let limit = min(
            max(config.offCourseLimit, Config.offCourseLimitRange.lowerBound),
            Config.offCourseLimitRange.upperBound)
        if isOffCourse {
            if off < limit * config.backOnCourseFraction {
                isOffCourse = false
                beyondSince = nil
                lastOffCourseAlarm = nil
                return [.backOnCourse]
            }
            if let last = lastOffCourseAlarm,
                !Self.isDue(since: last, at: t, every: config.repeatEvery, reset: &lastOffCourseAlarm)
            {
                return []
            }
            lastOffCourseAlarm = t
            return [.offCourse(crossTrack: crossTrack, steer: steer)]
        }
        guard off > limit else {
            beyondSince = nil
            return []
        }
        let since = beyondSince ?? t
        beyondSince = since
        guard t - since >= config.offCourseAfter else { return [] }
        isOffCourse = true
        lastOffCourseAlarm = t
        return [.offCourse(crossTrack: crossTrack, steer: steer)]
    }

    /// Whether a lasting alarm last given at `last` is due again at `t`. A clock that went back
    /// restarts the wait from `t` (through `reset`) rather than alarming at once.
    private static func isDue(since last: Double, at t: Double, every interval: Double, reset: inout Double?) -> Bool {
        if t < last {
            reset = t
            return false
        }
        return t - last >= interval
    }

    /// Most urgent first; the order of equal ranks (several arrivals) is kept.
    static func ordered(_ alarms: [Alarm]) -> [Alarm] {
        alarms.enumerated().sorted { ($0.element.rank, $0.offset) < ($1.element.rank, $1.offset) }.map(\.element)
    }
}
