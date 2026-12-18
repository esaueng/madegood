import Foundation

/// A voyage's statistics (#122, docs/voyage-log.md, "Voyage stats"), from its legs' saved
/// tracks and its log. Every value is SI: m, s, m/s. Speeds are Doppler speeds from the
/// saved fixes, never derived from positions; distance is measured along the saved fixes.
public struct VoyageStats: Equatable, Sendable {
    /// Distance over ground along the legs' saved fixes, m. A stretch across a capture gap,
    /// or between two fixes both below `stoppedBelow`, adds nothing.
    public var distance = 0.0
    /// The legs' time, from start to end (an active leg's to `now`), s.
    public var timeUnderway = 0.0
    /// The part of `timeUnderway` with the engine on as the log gives it, s. The engine
    /// counts as off until an entry says it is on.
    public var timeUnderEngine = 0.0
    /// The rest of `timeUnderway`, s.
    public var timeUnderSail: Double { max(timeUnderway - timeUnderEngine, 0) }
    /// The time-weighted mean of the saved Doppler speeds, m/s, over intervals of at most
    /// `maxInterval` within a leg and not across a capture gap. Nil without two such fixes.
    public var averageSpeed: Double?
    /// The best mean Doppler speed over `maxSpeedWindow` within one leg, m/s: a windowed
    /// best, never one fix. Nil when no leg has such a window.
    public var maxSpeed: Double?
    /// Noon-to-noon distances in local time, oldest first: one for each day a leg was
    /// under way in.
    public var daysRuns: [DayRun] = []
    /// Local midnights passed during a leg.
    public var nightsAtSea = 0

    /// One noon-to-noon day.
    public struct DayRun: Equatable, Sendable {
        /// The noon that starts it, Unix seconds.
        public var start: TimeInterval
        /// Distance in it, m.
        public var distance: Double
    }

    /// One leg and its saved track, oldest point first.
    public struct Leg: Sendable {
        public var leg: VoyageLeg
        public var track: [VoyageTrackPoint]

        public init(leg: VoyageLeg, track: [VoyageTrackPoint]) {
            self.leg = leg
            self.track = track
        }
    }

    /// Fixes below this Doppler speed are stopped: a stretch between two of them is GPS
    /// jitter, not distance, m/s (`VoyageSamplingPolicy.stoppedBelow`).
    public static let stoppedBelow = VoyageSamplingPolicy.standard.stoppedBelow
    /// The longest interval between saved fixes that counts towards the average speed, s:
    /// a stopped leg saves one fix a minute.
    public static let maxInterval = 90.0
    /// The window of the max speed, s. Saved fixes are 5–8 s apart under way, so a shorter
    /// window would rest on one or two fixes.
    public static let maxSpeedWindow = 60.0

    public init() {}

    /// The stats of `legs`, with the engine state from `log` (oldest first). `now` ends an
    /// active leg; `utcOffset` gives local time's offset east of UTC, s, at a Unix time.
    public init(
        legs: [Leg], log: [VoyageLogEntry], now: TimeInterval, utcOffset: (TimeInterval) -> TimeInterval
    ) {
        var speedArea = 0.0
        var speedTime = 0.0
        var days: [Int: Double] = [:]
        var nights = Set<Int>()
        let engine = Self.engineIntervals(log)
        for item in legs {
            let start = item.leg.startedAt
            let end = max(item.leg.endedAt ?? now, start)
            timeUnderway += end - start
            for (on, off) in engine {
                timeUnderEngine += max(0, min(off, end) - max(on, start))
            }
            for day in Self.day(start, utcOffset)...Self.day(end, utcOffset) { days[day, default: 0] += 0 }
            var midnight = Self.nextMidnight(after: start, utcOffset)
            while midnight < end {
                nights.insert(Self.day(midnight, utcOffset, at: 0))
                midnight = Self.nextMidnight(after: midnight, utcOffset)
            }

            // The max speed, in runs of fixes between capture gaps.
            var times: [Double] = []
            var speeds: [Double] = []
            func closeRun() {
                if let best = SpeedProfile(t: times, v: speeds).bestMean(window: Self.maxSpeedWindow) {
                    maxSpeed = max(maxSpeed ?? best, best)
                }
                times = []
                speeds = []
            }
            for point in item.track {
                let time = point.position.timestamp
                guard time >= start, time <= end, times.last.map({ time > $0 }) ?? true else { continue }
                if point.gapBefore != nil { closeRun() }
                if let speed = point.position.speed, speed.isFinite, speed >= 0 {
                    times.append(time)
                    speeds.append(speed)
                }
            }
            closeRun()

            for (a, b) in zip(item.track, item.track.dropFirst()) {
                let p = a.position
                let q = b.position
                guard p.timestamp >= start, q.timestamp <= end, q.timestamp > p.timestamp, b.gapBefore == nil
                else { continue }
                let dt = q.timestamp - p.timestamp
                if let v1 = p.speed, let v2 = q.speed, dt <= Self.maxInterval {
                    speedArea += (v1 + v2) / 2 * dt
                    speedTime += dt
                }
                let stopped = (p.speed ?? .infinity) < Self.stoppedBelow && (q.speed ?? .infinity) < Self.stoppedBelow
                guard !stopped else { continue }
                let d = Geo.distance(lat1: p.latitude, lon1: p.longitude, lat2: q.latitude, lon2: q.longitude)
                distance += d
                Self.spread(d, from: p.timestamp, to: q.timestamp, utcOffset, into: &days)
            }
        }
        averageSpeed = speedTime > 0 ? speedArea / speedTime : nil
        daysRuns = days.keys.sorted().map { DayRun(start: Self.noon(of: $0, utcOffset), distance: days[$0] ?? 0) }
        nightsAtSea = nights.count
    }

    /// When the engine ran: from each entry that says it is on to the next that says it
    /// is off (or never).
    static func engineIntervals(_ log: [VoyageLogEntry]) -> [(on: Double, off: Double)] {
        var intervals: [(on: Double, off: Double)] = []
        var since: Double?
        for entry in log.sorted(by: { $0.time < $1.time }) {
            guard let running = entry.engineState else { continue }
            if running, since == nil {
                since = entry.time
            } else if !running, let on = since {
                intervals.append((on, entry.time))
                since = nil
            }
        }
        if let on = since { intervals.append((on, .infinity)) }
        return intervals
    }

    private static let day = 86_400.0
    private static let noonOffset = 43_200.0

    /// The noon-to-noon day a time falls in (counted from the epoch's local noon), or with
    /// `at: 0`, the midnight-to-midnight day.
    private static func day(
        _ time: TimeInterval, _ utcOffset: (TimeInterval) -> TimeInterval, at start: Double = noonOffset
    ) -> Int {
        Int(((time + utcOffset(time) - start) / day).rounded(.down))
    }

    /// The Unix time of the noon that starts noon-to-noon day `index`.
    private static func noon(of index: Int, _ utcOffset: (TimeInterval) -> TimeInterval) -> TimeInterval {
        let local = Double(index) * day + noonOffset
        return local - utcOffset(local - utcOffset(local))
    }

    /// The first local midnight after `time`.
    private static func nextMidnight(after time: TimeInterval, _ utcOffset: (TimeInterval) -> TimeInterval)
        -> TimeInterval
    {
        let local = (((time + utcOffset(time)) / day).rounded(.down) + 1) * day
        var midnight = local - utcOffset(time)
        // Across a change of offset, use the offset in force at that midnight.
        midnight = local - utcOffset(midnight)
        return midnight > time ? midnight : midnight + day
    }

    /// Adds distance `d`, run from `a` to `b`, to the noon-to-noon days it spans, in
    /// proportion to the time in each.
    private static func spread(
        _ d: Double, from a: Double, to b: Double, _ utcOffset: (TimeInterval) -> TimeInterval,
        into days: inout [Int: Double]
    ) {
        let first = day(a, utcOffset)
        let last = day(b, utcOffset)
        guard first != last else {
            days[first, default: 0] += d
            return
        }
        var from = a
        for index in first...last {
            let to = index == last ? b : min(b, noon(of: index + 1, utcOffset))
            if to > from { days[index, default: 0] += d * (to - from) / (b - a) }
            from = max(from, to)
        }
    }
}

extension VoyageLogEntry {
    /// The engine state the entry gives: its engine field, or its Engine On or Off event.
    public var engineState: Bool? {
        if let running = fields.engineOn { return running }
        switch kind {
        case .engineOn?: return true
        case .engineOff?: return false
        default: return nil
        }
    }
}
