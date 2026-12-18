import Foundation

/// One-tap and hourly automatic log entries (#122, docs/voyage-log.md, "One-tap and hourly
/// entries"). The app supplies the time, the recent fixes and the barometer; this decides
/// what the entry holds and when the hourly one is due.
public enum VoyageQuickLog {
    /// Fixes older than this before the entry don't count towards its course and speed, s.
    public static let motionWindow = 60.0
    /// Below this mean speed the course isn't given: a drifting or stopped boat's GPS
    /// course is noise, m/s.
    public static let courseMinimumSpeed = 0.5
    /// A barometer reading older than this isn't added to an entry, s.
    public static let barometerMaxAge = 600.0
    /// The automatic entry comes once each hour of local time, on the first fix after the
    /// hour.
    public static let hourlyInterval = 3600.0

    /// A barometer reading: pressure in pascals at `time`.
    public struct Barometer: Equatable, Sendable {
        public var pressure: Double
        public var time: TimeInterval

        public init(pressure: Double, time: TimeInterval) {
            self.pressure = pressure
            self.time = time
        }
    }

    /// The entry for `kind` at `time`.
    ///
    /// - `recent`: the leg's latest fixes, oldest first. The entry's position is the latest
    ///   usable one at or before `time`; its course and speed come from those in the
    ///   `motionWindow` before it (`courseAndSpeed`). Pass none without an active leg.
    /// - `log`: the voyage's entries, oldest first. A reef counts up from the last entry
    ///   that gave the reefs, a shaken-out reef down (never below a full main).
    /// - `barometer`: the latest reading, added if it is no older than `barometerMaxAge`.
    public static func entry(
        _ kind: VoyageLogKind, at time: TimeInterval, recent: [VoyagePosition], log: [VoyageLogEntry],
        barometer: Barometer?
    ) -> VoyageLogEntry {
        let fixes = recent.filter { $0.isUsable && $0.timestamp <= time }
        let latest = fixes.last
        var fields = VoyageLogFields()
        let motion = courseAndSpeed(fixes.filter { $0.timestamp >= time - motionWindow })
        fields.course = motion.course
        fields.speed = motion.speed
        if let barometer, time - barometer.time <= barometerMaxAge, barometer.time <= time + 1,
            barometer.pressure.isFinite, barometer.pressure > 0
        {
            fields.barometer = barometer.pressure
        }
        let reefs = log.last { $0.time <= time && $0.fields.reefs != nil }?.fields.reefs
        switch kind {
        case .engineOn: fields.engineOn = true
        case .engineOff: fields.engineOn = false
        case .reef: fields.reefs = (reefs ?? 0) + 1
        case .shakeOutReef: fields.reefs = max((reefs ?? 1) - 1, 0)
        case .sailChange, .waypointPassed, .watchChange, .hourly: break
        }
        return VoyageLogEntry(time: time, position: latest, fields: fields, kind: kind)
    }

    /// The mean Doppler speed of `fixes` (those that have one), and their mean course
    /// when that speed is at least `courseMinimumSpeed`: a circular mean of the courses of
    /// the fixes moving at least that fast. Never derived from positions.
    public static func courseAndSpeed(_ fixes: [VoyagePosition]) -> (course: Double?, speed: Double?) {
        let speeds = fixes.compactMap(\.speed)
        guard !speeds.isEmpty else { return (nil, nil) }
        let speed = speeds.reduce(0, +) / Double(speeds.count)
        guard speed >= courseMinimumSpeed else { return (nil, speed) }
        var x = 0.0
        var y = 0.0
        for fix in fixes {
            guard let course = fix.course, let fixSpeed = fix.speed, fixSpeed >= courseMinimumSpeed else { continue }
            let radians = course * .pi / 180
            x += cos(radians)
            y += sin(radians)
        }
        guard x != 0 || y != 0 else { return (nil, speed) }
        var course = atan2(y, x) * 180 / .pi
        if course < 0 { course += 360 }
        return (course >= 360 ? 0 : course, speed)
    }

    /// Whether a fix received at `receivedAt` during a leg that started at `legStartedAt`
    /// counts for log entries: usable, not before the leg, and not in the future (as
    /// `VoyageStore.record` rejects it). Only such a fix can make the hourly entry due.
    public static func counts(
        _ fix: VoyagePosition, receivedAt: TimeInterval, legStartedAt: TimeInterval
    ) -> Bool {
        fix.isUsable && fix.timestamp >= legStartedAt && fix.timestamp <= receivedAt + 1
    }

    /// Whether the engine runs, as the log last gave it: the latest entry at or before
    /// `time` with an engine state, or an Engine On or Off event. False when none did.
    public static func engineRunning(_ log: [VoyageLogEntry], at time: TimeInterval) -> Bool {
        for entry in log.reversed() where entry.time <= time {
            if let running = entry.fields.engineOn { return running }
            if entry.kind == .engineOn { return true }
            if entry.kind == .engineOff { return false }
        }
        return false
    }

    /// The event an edited entry keeps: an Engine On or Off entry follows the engine state
    /// it was given, so its title never contradicts it.
    public static func kind(_ kind: VoyageLogKind?, editedTo fields: VoyageLogFields) -> VoyageLogKind? {
        guard kind == .engineOn || kind == .engineOff, let running = fields.engineOn else { return kind }
        return running ? .engineOn : .engineOff
    }

    /// Whether the hourly entry is due at a fix at `time` during a leg that started at
    /// `legStartedAt`: an hour of local time (`utcOffset` seconds east of UTC) has begun
    /// since the later of the leg's start and the voyage's last hourly entry. Hours missed
    /// while nothing recorded aren't filled in.
    public static func hourlyDue(
        at time: TimeInterval, legStartedAt: TimeInterval, lastHourly: TimeInterval?, utcOffset: TimeInterval
    ) -> Bool {
        let since = max(legStartedAt, lastHourly ?? legStartedAt)
        guard time > since else { return false }
        return hour(time, utcOffset) > hour(since, utcOffset)
    }

    private static func hour(_ time: TimeInterval, _ utcOffset: TimeInterval) -> Double {
        ((time + utcOffset) / hourlyInterval).rounded(.down)
    }
}
