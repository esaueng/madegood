import Foundation

// Windward mark, laylines and VMG to the mark (docs/metrics.md, "Windward mark and
// laylines"). Not for navigation: the GPS is on the wrist, the wind is estimated from the
// boat's own track, and nothing here knows the current, the leeway or the heading through
// the water.

/// A pinged windward mark: the averaged position and how good it was.
public struct WindwardMark: Sendable, Hashable, Codable {
    public var latitude: Double
    public var longitude: Double
    /// When the ping was pressed, on the clock of the fixes that made it (session s).
    public var time: Double
    /// Fixes averaged.
    public var fixes: Int
    /// Mean horizontal accuracy of those fixes, m, when they reported one.
    public var accuracy: Double?

    public init(latitude: Double, longitude: Double, time: Double, fixes: Int, accuracy: Double?) {
        self.latitude = latitude
        self.longitude = longitude
        self.time = time
        self.fixes = fixes
        self.accuracy = accuracy
    }
}

extension WindwardMark {
    /// The `markPing` event data for this mark (docs/formats.md), written at its ping.
    public var eventData: [String: JSONValue] {
        var data: [String: JSONValue] = [
            "lat": .number(latitude), "lon": .number(longitude), "fixes": .number(Double(fixes)),
        ]
        if let accuracy, accuracy.isFinite { data["hacc"] = .number((accuracy * 10).rounded() / 10) }
        return data
    }

    /// Reads a `markPing` event back. A `markPing` without a position (a cleared mark)
    /// gives nil.
    public init?(event: SessionEvent) {
        guard event.type == .markPing, let data = event.data,
            case .number(let latitude)? = data["lat"], case .number(let longitude)? = data["lon"],
            latitude.isFinite, longitude.isFinite, abs(latitude) <= 90
        else { return nil }
        var accuracy: Double?
        if case .number(let value)? = data["hacc"], value.isFinite, value >= 0 { accuracy = value }
        self.init(
            latitude: latitude, longitude: longitude, time: event.t,
            fixes: PositionPingAverager.fixCount(data["fixes"]), accuracy: accuracy)
    }

    /// The mark in force at the end of `events`: the last `markPing`, unless a later one
    /// without a position cleared it.
    public static func latest(in events: [SessionEvent]) -> WindwardMark? {
        guard let last = events.last(where: { $0.type == .markPing }) else { return nil }
        return WindwardMark(event: last)
    }
}

/// One of the two laylines to a windward mark, named by the tack that fetches the mark
/// along it: on the port layline a boat on port tack (wind over the port side) lays the
/// mark. Looking upwind at the mark, the port layline is on the left.
public enum LaylineSide: String, Sendable, Hashable, Codable, CaseIterable {
    case port
    case starboard
}

/// Why no layline is shown.
public enum LaylineGate: String, Sendable, Hashable, Codable, CaseIterable {
    /// The user has not said where the wind is from (`WindwardMarkTracker.setWind`).
    case windNotSet
    /// No wind estimate yet.
    case noWind
    /// The estimate comes from light-air courses, which no recording has checked yet.
    case lightAir
    /// The estimate's confidence is low or its legs scatter widely.
    case lowConfidence
    /// A tack, gybe or other turn measured the wind `windSettingTolerance` or more off the
    /// user's (see `WindwardMarkTracker`, **Holding the wind**). The wind may have gone
    /// anywhere, so this holds until the user sets the wind again.
    case windShifted
    /// `windHoldTime` has passed since the user set the wind, which is all it is ever held
    /// for; until the user sets it again.
    case windExpired
    /// The mark lies downwind of the boat: there is no beat to it.
    case markDownwind
    /// Within `WindwardMarkTracker.Config.atMarkRadius` of the mark, where the bearing is
    /// GPS noise.
    case atMark
}

/// Why the hold on the user's wind ended (`WindwardMarkTracker.holdEnded`).
public enum WindHoldEnd: String, Sendable, Hashable, CaseIterable {
    /// A turn measured the wind `windSettingTolerance` or more off the setting.
    case shifted
    /// `windHoldTime` passed since the setting.
    case expired
}

/// Where the boat is relative to the laylines.
public enum LaylineStatus: Sendable, Hashable {
    case unavailable(LaylineGate)
    /// Between the laylines: the mark needs at least one more tack.
    case inside
    /// On or past the `side` layline: the mark can be fetched on that tack. `beyond` is how
    /// far past it the boat is, in degrees of bearing (0 on the layline; more is overstood).
    case reached(LaylineSide, beyond: Double)
}

extension LaylineStatus {
    /// Where a boat whose mark lies at `bearing` (degrees true) is relative to the laylines
    /// for a wind from `windFrom` (degrees true) and a tacking angle of `tackAngle` degrees.
    /// The laylines run downwind from the mark at half the tacking angle either side of the
    /// wind; a mark more than 90° off the wind is downwind (`.markDownwind`).
    public static func toward(bearing: Double, windFrom: Double, tackAngle: Double) -> LaylineStatus {
        let half = tackAngle / 2
        // The bearing to the mark relative to the wind: positive to the right of it.
        let offWind = GPSFilter.signedDifference(from: windFrom, to: bearing)
        if abs(offWind) > 90 { return .unavailable(.markDownwind) }
        if abs(offWind) >= half { return .reached(offWind > 0 ? .port : .starboard, beyond: abs(offWind) - half) }
        return .inside
    }
}

/// The readings toward the mark from one fix.
public struct WindwardMarkReading: Sendable, Hashable {
    /// The fix's time, session s.
    public var t: Double
    /// Great-circle distance to the mark, m.
    public var distance: Double
    /// Within `atMarkRadius`: no bearing, arrow or layline.
    public var isAtMark: Bool
    /// Initial great-circle bearing to the mark, degrees true; nil at the mark.
    public var bearing: Double?
    /// Arrow rotation: relative to the course while it is usable, else from true north.
    public var arrow: Double?
    public var isCourseRelative: Bool
    /// Velocity made good toward the mark: the time-weighted mean of Doppler speed ×
    /// cos(course − bearing) over `vmcWindow`, m/s (negative going away). Nil without enough
    /// usable fixes.
    public var vmc: Double?
    /// Distance ÷ `vmc`, s; nil when not closing at `minimumClosingSpeed` or more.
    public var timeToMark: Double?
    public var layline: LaylineStatus
    /// The wind the laylines use, degrees true: the user's; nil when no layline is shown.
    public var windFrom: Double?
    /// The tacking angle the laylines use, degrees, and whether it was measured from this
    /// session's own tacks (otherwise `Config.defaultTackAngle`).
    public var tackAngle: Double?
    public var tackAngleIsMeasured: Bool

    public init(
        t: Double, distance: Double, isAtMark: Bool, bearing: Double?, arrow: Double?, isCourseRelative: Bool,
        vmc: Double?, timeToMark: Double?, layline: LaylineStatus, windFrom: Double?, tackAngle: Double?,
        tackAngleIsMeasured: Bool
    ) {
        self.t = t
        self.distance = distance
        self.isAtMark = isAtMark
        self.bearing = bearing
        self.arrow = arrow
        self.isCourseRelative = isCourseRelative
        self.vmc = vmc
        self.timeToMark = timeToMark
        self.layline = layline
        self.windFrom = windFrom
        self.tackAngle = tackAngle
        self.tackAngleIsMeasured = tackAngleIsMeasured
    }
}

/// The boat reached a layline: a haptic and, with spoken cues on, a sentence.
public struct LaylineCue: Sendable, Hashable {
    public var side: LaylineSide
    /// Session time, s.
    public var t: Double
    /// Distance to the mark, m.
    public var distance: Double

    public init(side: LaylineSide, t: Double, distance: Double) {
        self.side = side
        self.t = t
        self.distance = distance
    }
}

/// The windward mark over a session: the ping, and from each accepted fix the distance,
/// bearing, VMG and time to the mark, the laylines and the layline cue. Feed it every fix the
/// `SessionEngine` accepts, in time order (session s), with the engine's live sailing state
/// after that fix. Speeds are Doppler readings only, never derived from positions.
///
/// **Laylines.** They use the user's wind (`setWind`) and nothing else for their geometry:
/// GPS courses cannot tell a beat from a run, so the estimate's axis could be either end, and
/// an estimate that has not caught up with a shift would put the laylines in the old wind.
/// The laylines run downwind from the mark at half the tacking angle either side of the
/// user's wind; the boat is on one when the bearing to the mark is half the tacking angle off
/// it. The tacking angle is the wind estimate's leg angle once this session has
/// `minimumTacksForOwnAngle` tacks or gybes and those legs are the beat's, else
/// `defaultTackAngle`, a conservative (wide) guess: too wide overstands, too narrow would
/// fall short of the mark.
///
/// No layline is shown, rather than a confident-looking wrong one, without the user's wind,
/// without a wind estimate, with a light-air one, with one below `minimumConfidence` or
/// above `maximumAxisUncertainty`, with the mark downwind, or at the mark; nor once the
/// hold on the user's wind has ended (`holdEnded`).
///
/// **Holding the wind.** A setting holds for `windHoldTime` from the tap, on a clock that
/// keeps counting while the device sleeps (`continuous`: session time stops then), and is
/// never extended: nothing the session measures can make the laylines last longer. The
/// estimate can only end the hold early. Only tacks and gybes measure the wind
/// (`LiveSailing.windMeasurements`, every one found in the last `measurementHorizon`): a
/// steady leg fits any wind. Any measurement `windSettingTolerance` or more off the setting
/// ends the hold at once (`.shifted`), a mark rounding included, whatever else the same scan
/// or a later one finds; agreeing ones change nothing. Each scan's measurements are judged
/// afresh, by status: a disagreeing one ends the hold unless it is the same turn
/// (`WindMeasurement.isSameTurn`) as one already in the sailing state at the tap that
/// disagreed then too (a rounding just before the tap, found again). A turn that agreed at
/// the tap and is revised past the tolerance ends it, and anything found later counts
/// however it is dated, so no clock can date a turn out of it. Once the continuous clock
/// reaches `holdUntil` (checked live in `reading(at:continuous:)`, and latched by `advance`
/// and `ingest`), the hold has ended too (`.expired`). Either way the laylines stay hidden
/// until the user sets the wind again; nothing processed later lifts it. Between turns
/// nothing is measured, and a tack in a reversed wind agrees with the axis, so within
/// `windHoldTime` the laylines assume the wind has not moved far unseen: that is what bounds
/// the hold.
///
/// **Cue.** Reaching a layline from inside cues once. That layline is re-armed only once
/// the boat is back inside it by `rearmDegrees` and `rearmDistance` (whichever is the wider
/// angle at that range), and no cue follows another within `minimumCueInterval`. A crossing
/// made by the wind estimate moving more than `maximumWindStepForCue` in one fix (a new axis
/// or a confirmed shift) rebases silently, and so does a layline first seen from outside
/// (a new mark, the wind first estimated, a gate lifted).
public struct WindwardMarkTracker: Sendable {
    public struct Config: Sendable, Hashable {
        /// Within this of the mark the boat is at it: no bearing, arrow or layline, m.
        public var atMarkRadius = 30.0
        /// A course is used only at or above this Doppler speed, m/s, and only with a
        /// reported accuracy this good or better (or none reported), degrees: as back to launch.
        public var minSpeedForCourse = 0.5
        public var maxCourseAccuracy = 30.0
        /// VMG to the mark averages this much trailing time, s.
        public var vmcWindow = 10.0
        /// Fixes further apart than this break the VMG average, s (the engine's limit).
        public var maxObservedGap = SessionEngine.maxObservedGap
        /// Time to the mark needs at least this VMG toward it, m/s.
        public var minimumClosingSpeed = 0.3
        /// Longer times to the mark are not shown, s.
        public var maximumTimeToMark = 4 * 3600.0
        /// A reading is shown for this long after its fix, s.
        public var freshFor = 10.0
        /// The wind estimate gates, below which no layline is shown.
        public var minimumConfidence = 0.6
        public var maximumAxisUncertainty = 15.0
        /// A tack or gybe agrees with the user's wind when its axis is less than this from
        /// it, degrees. It bounds how far the laylines' wind can be from the last measured
        /// one: the measurement's own error comes on top.
        public var windSettingTolerance = 30.0
        /// The user's wind holds this long after the tap that set it, and never longer, s
        /// (see the type's **Holding the wind**).
        public var windHoldTime = 300.0
        /// The tacking angle used before the session's own is known, degrees.
        public var defaultTackAngle = 100.0
        /// Tacks and gybes needed before the session's own leg angle is used.
        public var minimumTacksForOwnAngle = 2
        /// The estimate's legs are the beat's when their bisector is this close to the wind, degrees.
        public var beatLegCone = 45.0
        /// The cue's re-arm margin inside a layline: this many degrees, or this many meters
        /// across at the current range, whichever is the wider angle.
        public var rearmDegrees = 5.0
        public var rearmDistance = 15.0
        /// No layline cue within this of the last one, s.
        public var minimumCueInterval = 30.0
        /// A wind step larger than this in one fix crosses no layline audibly, degrees.
        public var maximumWindStepForCue = 10.0
        /// Decides which Doppler readings are trusted.
        public var gps = GPSFilter.Config()

        public init() {}
    }

    /// What finishing a ping did.
    public enum PingOutcome: Sendable, Hashable {
        case marked(WindwardMark)
        /// Too few usable fixes: the earlier mark, if any, stays.
        case failed
    }

    /// What one fix changed.
    public struct Update: Sendable, Hashable {
        public var cue: LaylineCue?
        public var ping: PingOutcome?
    }

    public let config: Config
    public private(set) var mark: WindwardMark?
    /// The ping being averaged.
    public private(set) var pending: PositionPingAverager?
    /// The reading from the latest fix, whatever its age (see `reading(at:)`).
    public private(set) var latest: WindwardMarkReading?
    /// Where the user says the wind is from, degrees true; nil until set. Live session state
    /// only: it is not recorded. It does not depend on the mark, so a new ping keeps it.
    public private(set) var windSetting: Double?
    /// Why the hold on `windSetting` ended (see **Holding the wind**); nil while it holds or
    /// without a setting.
    public private(set) var holdEnded: WindHoldEnd?
    /// Until when the user's wind holds, on the continuous clock, s; nil without a held wind
    /// (and, after a setting made before any clock reading, until the next fix starts it).
    public private(set) var holdUntil: Double?

    /// Recent accepted fixes, for a ping's look-back.
    private var recentFixes: [GPSFix] = []
    private var lastFixTime: Double?
    /// VMG toward the mark in the trailing window: (fix time, step s, m/s).
    private var vmcSamples: [(t: Double, duration: Double, vmc: Double)] = []
    /// The wind the last reading's layline used, for the cue's step check.
    private var lastWind: Double?
    private var armed: Set<LaylineSide> = []
    private var lastCueAt: Double?
    /// The wind measurements already in the sailing state when the user set the wind, and
    /// whether each disagreed with the setting then (see `watchForShift`).
    private var measuredBeforeSetting: [(measurement: WindMeasurement, disagreed: Bool)] = []
    /// The sailing state of the latest fix, so a new setting can redo its layline at once.
    private var lastSailing: LiveSailing?
    /// The latest continuous clock time seen (`advance`, `ingest`'s `now`, a setting), s.
    private var continuousNow: Double?

    public init(config: Config = Config(), mark: WindwardMark? = nil) {
        self.config = config
        self.mark = mark
    }

    /// The latest reading while fresh (its fix at most `freshFor` before session time `t`),
    /// else nil. Its laylines are hidden once the continuous clock (`continuous`, or `t` if
    /// nil) reaches `holdUntil`, checked here and now, not cached: before the next tick or fix
    /// too.
    public func reading(at t: Double, continuous: Double? = nil) -> WindwardMarkReading? {
        guard let latest, t - latest.t <= config.freshFor else { return nil }
        // Without a setting, at the mark, or while held, the latest reading stands; once the
        // hold has ended its reason replaces any other gate (as in `laylines`).
        guard windSetting != nil, latest.layline != .unavailable(.atMark), !isHeld(at: continuous ?? t)
        else { return latest }
        var reading = latest
        reading.layline = .unavailable(Self.gate(holdEnded ?? .expired))
        (reading.windFrom, reading.tackAngle, reading.tackAngleIsMeasured) = (nil, nil, false)
        return reading
    }

    /// The gate shown once the hold has ended for `reason`.
    static func gate(_ reason: WindHoldEnd) -> LaylineGate {
        reason == .shifted ? .windShifted : .windExpired
    }

    /// Whether the user's wind still holds at `continuous` on the continuous clock.
    public func isHeld(at continuous: Double) -> Bool {
        guard windSetting != nil, holdEnded == nil, let holdUntil else { return false }
        return continuous < holdUntil
    }

    // MARK: Pings

    /// Starts averaging a ping pressed at session time `t`, with the recent fixes. Ignored
    /// while one is pending.
    public mutating func startPing(at t: Double) {
        guard pending == nil, t.isFinite else { return }
        var averager = PositionPingAverager(pressedAt: t)
        for fix in recentFixes { averager.add(fix) }
        pending = averager
    }

    /// Finishes the pending ping with the fixes it has. A good one replaces the mark;
    /// nil when nothing was pending.
    @discardableResult
    public mutating func finishPing() -> PingOutcome? {
        guard let averager = pending else { return nil }
        pending = nil
        guard let position = averager.position else { return .failed }
        let mark = WindwardMark(
            latitude: position.latitude, longitude: position.longitude, time: averager.pressedAt,
            fixes: averager.fixes, accuracy: position.accuracy)
        set(mark)
        return .marked(mark)
    }

    /// Uses `mark` from now on (nil clears it), forgetting the readings and cue for the old
    /// one. The user's wind is kept: it does not depend on the mark.
    public mutating func set(_ mark: WindwardMark?) {
        self.mark = mark
        latest = nil
        vmcSamples = []
        lastWind = nil
        armed = []
        lastCueAt = nil
    }

    /// Clears the mark and any ping in progress. The user's wind stays.
    public mutating func clear() {
        pending = nil
        set(nil)
    }

    // MARK: The wind

    /// Sets where the wind is from, degrees true (nil forgets it), ending any earlier hold, at
    /// `continuous`: the continuous clock read first thing at the tap (the latest seen if nil,
    /// else the next fix's). The wind holds for `windHoldTime` from then and no longer. The
    /// layline cue rebases silently: a new setting is no crossing.
    public mutating func setWind(_ direction: Double?, at continuous: Double? = nil) {
        if let continuous { advance(to: continuous) }
        windSetting = direction.flatMap { $0.isFinite ? GPSFilter.normalize($0) : nil }
        holdEnded = nil
        // The user has just looked: a turn that already disagreed says nothing about it.
        measuredBeforeSetting = (lastSailing?.windMeasurements ?? []).map { ($0, disagrees($0)) }
        let from = continuous.flatMap { $0.isFinite ? $0 : nil } ?? continuousNow
        holdUntil = windSetting == nil ? nil : from.map { $0 + config.windHoldTime }
        lastWind = nil
        armed = []
        // The latest reading shows the new setting (or none) at once, not a layline from the
        // old one until the next fix.
        redoLaylines()
        latchIfExpired()
    }

    /// Moves the continuous clock to `continuous`, s: once it reaches `holdUntil` the hold
    /// ends (and the latest reading shows it) at once, not at the next fix. Called every
    /// second. Earlier times change nothing.
    public mutating func advance(to continuous: Double) {
        guard continuous.isFinite else { return }
        continuousNow = max(continuousNow ?? continuous, continuous)
        latchIfExpired()
    }

    /// What to offer when asking for the wind: the end of the current estimate's axis nearer
    /// the user's last setting (so a small shift since is already in), or the setting itself
    /// without an estimate. Nil without a setting, and nil once the hold has ended (the wind
    /// may have gone anywhere since, and either end could be it), so the user picks with
    /// nothing preselected.
    public func suggestedWind(sailing: LiveSailing?) -> Double? {
        guard let windSetting, holdEnded == nil else { return nil }
        guard let axis = sailing?.wind?.fromDegrees, axis.isFinite else { return windSetting }
        return Self.nearestEnd(of: axis, to: windSetting)
    }

    // MARK: Fixes

    /// Feeds one fix the engine accepted, with the engine's live sailing state after it.
    /// `isAnchor`: the engine accepted it as a new GPS anchor (after a long gap, or
    /// recovering from rejected fixes). `now`: the continuous clock when it is processed (the
    /// fix's own time if nil, for replays and tests, which never sleep). Fixes out of time
    /// order or with invalid values are ignored.
    @discardableResult
    public mutating func ingest(
        _ fix: GPSFix, sailing: LiveSailing?, isAnchor: Bool = false, now: Double? = nil
    ) -> Update {
        var update = Update()
        guard fix.t.isFinite, fix.latitude.isFinite, fix.longitude.isFinite, abs(fix.latitude) <= 90,
            abs(fix.longitude) <= 180
        else { return update }
        if let lastFixTime, fix.t <= lastFixTime { return update }
        advance(to: now ?? fix.t)
        // A discontinuity (a new anchor, or a gap longer than the engine observes) breaks
        // the VMG average and rebases the cue: where the boat was before it says nothing
        // about a crossing, so a layline seen first after it never cues.
        let step = isAnchor ? nil : lastFixTime.map { fix.t - $0 }
        if step.map({ $0 > config.maxObservedGap }) ?? true {
            armed = []
            lastWind = nil
        }
        lastFixTime = fix.t
        recentFixes.append(fix)
        recentFixes.removeAll { fix.t - $0.t > PositionPingAverager.lookBack + PositionPingAverager.lookAhead + 1 }
        if pending != nil {
            pending?.add(fix)
            if pending?.isComplete(at: fix.t) == true { update.ping = finishPing() }
        }
        // Before any gate, and without a mark too: a shift at the mark still counts.
        lastSailing = sailing
        watchForShift(sailing: sailing)
        guard let mark else { return update }

        let distance = Geo.distance(lat1: fix.latitude, lon1: fix.longitude, lat2: mark.latitude, lon2: mark.longitude)
        let isAtMark = !(distance > config.atMarkRadius)
        let bearing =
            isAtMark
            ? nil : Geo.bearing(lat1: fix.latitude, lon1: fix.longitude, lat2: mark.latitude, lon2: mark.longitude)
        let speed = config.gps.trustedSpeed(of: fix)
        let course = usableCourse(fix, speed: speed)
        let vmc = observeVMC(
            t: fix.t, step: step, speed: speed, course: course, bearing: bearing)
        let timeToMark: Double? =
            if !isAtMark, let vmc, vmc >= config.minimumClosingSpeed, distance / vmc <= config.maximumTimeToMark {
                distance / vmc
            } else { nil }
        let arrow = bearing.map { bearing in course.map { GPSFilter.normalize(bearing - $0) } ?? bearing }
        let (layline, wind, tackAngle, measured) = laylines(bearing: bearing, isAtMark: isAtMark, sailing: sailing)
        update.cue = cue(for: layline, wind: wind, tackAngle: tackAngle, bearing: bearing, distance: distance, t: fix.t)
        latest = WindwardMarkReading(
            t: fix.t, distance: distance, isAtMark: isAtMark, bearing: bearing, arrow: arrow,
            isCourseRelative: bearing != nil && course != nil, vmc: vmc, timeToMark: timeToMark, layline: layline,
            windFrom: wind, tackAngle: tackAngle, tackAngleIsMeasured: measured)
        return update
    }

    /// The tacking angle for a wind from `wind`: the estimate's leg angle once this session
    /// has enough tacks and those legs straddle `wind` (not the run's), else the default.
    public func tackAngle(for wind: Double, sailing: LiveSailing?) -> (angle: Double, measured: Bool) {
        guard let sailing, let estimate = sailing.wind, sailing.maneuverCount >= config.minimumTacksForOwnAngle,
            estimate.legCourses.count == 2, estimate.legAngle.isFinite, estimate.legAngle > 0,
            estimate.legAngle < 180
        else { return (config.defaultTackAngle, false) }
        let (a, b) = (estimate.legCourses[0], estimate.legCourses[1])
        let bisector = GPSFilter.normalize(a + GPSFilter.signedDifference(from: a, to: b) / 2)
        guard abs(GPSFilter.signedDifference(from: bisector, to: wind)) <= config.beatLegCone else {
            return (config.defaultTackAngle, false)
        }
        return (estimate.legAngle, true)
    }

    // MARK: Private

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

    /// Adds this step's VMG toward the mark and returns the trailing window's time-weighted
    /// mean. A trusted speed too slow for a course counts as not closing (0); a fix with no
    /// trusted speed adds nothing. A GPS gap clears the window.
    private mutating func observeVMC(
        t: Double, step: Double?, speed: Double?, course: Double?, bearing: Double?
    ) -> Double? {
        guard let step, step <= config.maxObservedGap else {
            vmcSamples.removeAll()
            return nil
        }
        // At the mark there is no bearing to make good toward.
        if let speed, bearing != nil {
            if speed < config.minSpeedForCourse {
                vmcSamples.append((t, step, 0))
            } else if let course, let bearing {
                vmcSamples.append(
                    (t, step, speed * cos(GPSFilter.signedDifference(from: course, to: bearing) * .pi / 180)))
            }
        }
        let windowStart = t - config.vmcWindow
        vmcSamples.removeAll { $0.t <= windowStart }
        var time = 0.0
        var made = 0.0
        for sample in vmcSamples {
            let inside = min(sample.duration, sample.t - windowStart)
            time += inside
            made += sample.vmc * inside
        }
        return time > 0 ? made / time : nil
    }

    /// Ends the hold once any measurement the session found since the setting disagrees with
    /// it, whatever else the scan found (see the type's **Holding the wind**), or once the
    /// continuous clock reaches `holdUntil`.
    private mutating func watchForShift(sailing: LiveSailing?) {
        guard let windSetting, holdEnded == nil else { return }
        // A setting made before any clock reading holds from the first fix.
        if holdUntil == nil, let continuousNow { holdUntil = continuousNow + config.windHoldTime }
        latchIfExpired()
        guard holdEnded == nil else { return }
        // Every measurement of every scan, judged by its status (Sol re-check of #306,
        // 9d9bfd5): one that disagrees ends the hold, unless it is a turn the user had already
        // seen disagree when setting the wind (a rounding just before the tap, found again).
        // A turn known then as agreeing that now disagrees (revised by later fixes) ends it,
        // and so does anything new. A turn matches one known at the tap only by
        // `WindMeasurement.isSameTurn`, and only if it matches exactly one: a mistaken
        // identity can only hide the laylines, never keep them.
        for measurement in sailing?.windMeasurements ?? [] where disagrees(measurement) {
            let known = measuredBeforeSetting.filter { $0.measurement.isSameTurn(as: measurement) }
            if known.count == 1, known[0].disagreed { continue }
            end(.shifted)
            return
        }
    }

    /// Whether `measurement` is `windSettingTolerance` or more off the setting (a shift, or a
    /// rounding: either way the setting is in doubt). An unreadable axis measures nothing.
    private func disagrees(_ measurement: WindMeasurement) -> Bool {
        guard let windSetting else { return false }
        guard measurement.axis.isFinite else { return false }
        // The axis folded into (−90, 90] about the setting: a gybe measures the downwind end.
        var offset = GPSFilter.signedDifference(from: windSetting, to: measurement.axis)
        if offset > 90 { offset -= 180 } else if offset <= -90 { offset += 180 }
        return abs(offset) >= config.windSettingTolerance
    }

    /// Ends the hold once the continuous clock reaches `holdUntil`.
    private mutating func latchIfExpired() {
        guard windSetting != nil, holdEnded == nil, let holdUntil, let continuousNow, continuousNow >= holdUntil
        else { return }
        end(.expired)
    }

    private mutating func end(_ reason: WindHoldEnd) {
        holdEnded = reason
        holdUntil = nil
        redoLaylines()
    }

    /// Redoes the latest reading's laylines for the current setting and hold.
    private mutating func redoLaylines() {
        guard var reading = latest else { return }
        (reading.layline, reading.windFrom, reading.tackAngle, reading.tackAngleIsMeasured) = laylines(
            bearing: reading.bearing, isAtMark: reading.isAtMark, sailing: lastSailing)
        latest = reading
    }

    /// The layline status, the wind and the tacking angle used.
    private func laylines(
        bearing: Double?, isAtMark: Bool, sailing: LiveSailing?
    ) -> (LaylineStatus, Double?, Double?, Bool) {
        guard let bearing, !isAtMark else { return (.unavailable(.atMark), nil, nil, false) }
        guard let windSetting else { return (.unavailable(.windNotSet), nil, nil, false) }
        // Before the estimate's gates: once the hold has ended the user must set the wind again
        // whatever the estimate does, so that is the reason shown (Sol re-check of #306,
        // ccdc976, 4).
        if let holdEnded { return (.unavailable(Self.gate(holdEnded)), nil, nil, false) }
        guard let estimate = sailing?.wind, estimate.fromDegrees.isFinite else {
            return (.unavailable(.noWind), nil, nil, false)
        }
        if estimate.lightAir { return (.unavailable(.lightAir), nil, nil, false) }
        guard estimate.axisConfidence >= config.minimumConfidence,
            estimate.axisUncertainty <= config.maximumAxisUncertainty
        else { return (.unavailable(.lowConfidence), nil, nil, false) }
        // The user's wind: the estimate only decides whether it still holds.
        let wind = windSetting

        let (tackAngle, measured) = tackAngle(for: wind, sailing: sailing)
        return (LaylineStatus.toward(bearing: bearing, windFrom: wind, tackAngle: tackAngle), wind, tackAngle, measured)
    }

    /// The end of the axis through `axis` nearest `direction`.
    private static func nearestEnd(of axis: Double, to direction: Double) -> Double {
        let end = GPSFilter.normalize(axis)
        return abs(GPSFilter.signedDifference(from: direction, to: end)) <= 90 ? end : GPSFilter.normalize(axis + 180)
    }

    private mutating func cue(
        for status: LaylineStatus, wind: Double?, tackAngle: Double?, bearing: Double?, distance: Double, t: Double
    ) -> LaylineCue? {
        let step = wind.flatMap { wind in lastWind.map { abs(GPSFilter.signedDifference(from: $0, to: wind)) } }
        lastWind = wind
        switch status {
        case .unavailable:
            // Seen again only from inside: no cue for a layline crossed while hidden.
            armed = []
            return nil
        case .inside:
            guard let wind, let bearing, let tackAngle else { return nil }
            let offWind = GPSFilter.signedDifference(from: wind, to: bearing)
            let margin = max(config.rearmDegrees, atan2(config.rearmDistance, max(distance, 1)) * 180 / .pi)
            if tackAngle / 2 - offWind >= margin { armed.insert(.port) }
            if tackAngle / 2 + offWind >= margin { armed.insert(.starboard) }
            return nil
        case .reached(let side, _):
            guard armed.contains(side) else { return nil }
            armed.remove(side)
            guard let step, step <= config.maximumWindStepForCue else { return nil }
            if let lastCueAt, t - lastCueAt < config.minimumCueInterval { return nil }
            lastCueAt = t
            return LaylineCue(side: side, t: t, distance: distance)
        }
    }
}
