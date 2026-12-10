import Foundation


/// Post-session paddling stroke analysis (docs/metrics.md "Strokes"): the stroke list,
/// stroke rate over time, average rate, distance per stroke and side switches.
///
/// It runs `StrokeDetector` over the recording's motion stream; tracks do not keep motion,
/// so this needs the raw recording. Detection runs on one monotonic clock (the motion
/// sensor's monotonic time when the recording has it), so a wall-clock correction cannot reorder a
/// pause and the strokes around it. Results are then put on the session clock.
public struct StrokeAnalysis: Sendable, Hashable {
    public struct Stroke: Sendable, Hashable {
        /// s, on the caller's clock (the replay clock for a selection).
        public var t: Double
        /// 0 or 1 for canoe and SUP; nil for kayak.
        public var side: Int?
    }

    public struct RateHalves: Sendable, Hashable {
        /// Strokes per minute.
        public var first: Double
        public var second: Double
    }

    /// Strokes per minute for `strokes` over `micros` microseconds. Every stroke rate in
    /// this analysis (the session's and each half's) goes through here with whole
    /// microseconds, so a steady cadence gives bit-identical rates: with exact strokes and
    /// times, n strokes in t and kn strokes in kt are the same quotient, and one correctly
    /// rounded division gives the same Double for both.
    static func rate(strokes: Double, micros: Double) -> Double { 60_000_000 * strokes / micros }

    /// See `rateHalves`: strokes over time in each half of `micros` (cycle periods in whole
    /// microseconds) laid end to end. Each half's rate is its own strokes over its own summed
    /// time, the same way as `averageStrokeRate`, so a steady cadence gives the same rate in
    /// each half and in the whole session (67.5 and 67.49999999999999 spm read as 68 then 67).
    static func rateHalves(micros: [Double], strokesPerCycle: Int) -> RateHalves? {
        let total = micros.reduce(0, +)
        guard total > 0 else { return nil }
        let half = total / 2
        let strokes = Double(strokesPerCycle)
        var first = (strokes: 0.0, time: 0.0)
        var second = (strokes: 0.0, time: 0.0)
        var start = 0.0
        for period in micros {
            let end = start + period
            if end <= half {
                first.strokes += strokes
                first.time += period
            } else if start >= half {
                second.strokes += strokes
                second.time += period
            } else {
                // Exact for a steady cadence: the split is half a period, a share of 0.5.
                let share = (half - start) / period
                first.strokes += strokes * share
                first.time += half - start
                second.strokes += strokes * (1 - share)
                second.time += end - half
            }
            start = end
        }
        guard first.time > 0, second.time > 0 else { return nil }
        return RateHalves(
            first: rate(strokes: first.strokes, micros: first.time),
            second: rate(strokes: second.strokes, micros: second.time))
    }

    public struct RatePoint: Sendable, Hashable {
        public var t: Double
        /// Strokes per minute over this cycle and up to three before it (see
        /// `StrokeDetector`'s rate).
        public var strokeRate: Double
    }

    public let sport: Sport
    public let strokes: [Stroke]
    /// Strokes over the time spent in counted cycles, per minute; nil with fewer than two
    /// cycles in a row.
    public let averageStrokeRate: Double?
    public let rateSeries: [RatePoint]
    /// The stroke rate in the first and second half of the counted paddling time: the
    /// counted cycles' periods laid end to end, so a trim, a pause or a sensor gap never moves
    /// the halfway point. Each half's rate is its strokes over its time, like
    /// `averageStrokeRate`, never an average of rolling rates (which bleed across the split).
    /// A cycle that straddles the halfway point is split by time: its strokes go to each half
    /// in proportion to the part of its period in that half. So the two rates average to
    /// `averageStrokeRate`. Nil when `averageStrokeRate` is.
    public let rateHalves: RateHalves?
    /// Distance over stroke count, m; nil without strokes or distance.
    public let distancePerStroke: Double?
    /// Changes of paddling side between consecutive strokes (canoe, SUP).
    public let sideSwitches: Int
    /// Share of strokes on side 0 (canoe, SUP), 0–1; nil for kayak or without strokes.
    public let sideBalance: Double?
    /// Fixed-count intervals on the replay clock, available when analyzing a selection.
    public private(set) var strokeIntervals: [PaddlingStrokeInterval] = []

    public var strokeCount: Int { strokes.count }

    /// Strokes found in a recording, on the session clock: detect once and keep this (not
    /// the motion stream) to re-analyze after a trim.
    public struct Detection: Sendable, Hashable {
        /// Every counted wrist cycle: those `StrokeGate` let through.
        public var cycles: [StrokeDetector.Cycle]
        /// Every counted stroke: two per kayak cycle, none inside a manual pause.
        public var strokes: [Stroke]
        /// The evidence for moving time (`SessionEngine`), on the session clock.
        public var activity: PaddlingActivity

        public init(
            cycles: [StrokeDetector.Cycle], strokes: [Stroke], activity: PaddlingActivity = PaddlingActivity()
        ) {
            self.cycles = cycles
            self.strokes = strokes
            self.activity = activity
        }
    }

    /// Detects strokes in `motion`. `events` carry the user's pause and resume (auto-pause
    /// events are ignored) on the same clock as the motion. `toSessionTime` maps that clock
    /// to session time.
    public static func detect(
        motion: [MotionSample], sport: Sport, events: [SessionEvent] = [],
        config: StrokeDetector.Config = StrokeDetector.Config(),
        toSessionTime: (Double) -> Double = { $0 }
    ) -> Detection {
        detect(sport: sport, events: events, config: config, toSessionTime: toSessionTime) { consume in
            for sample in motion { consume(sample) }
        }.detection
    }

    private static func detect(
        sport: Sport, events: [SessionEvent], config: StrokeDetector.Config,
        toSessionTime: (Double) -> Double, read: ((MotionSample) -> Void) throws -> Void
    ) rethrows -> (detection: Detection, hasMotion: Bool) {
        var builder = PaddlingActivity.Builder(sport: sport, config: config)
        let pauses = events.filter { $0.type == .pause || $0.type == .resume }
        var next = pauses.startIndex
        var last: MotionSample?
        try read { sample in
            while next < pauses.endIndex, pauses[next].t <= sample.t {
                builder.ingest(pauses[next])
                next += 1
            }
            builder.ingest(sample)
            last = sample
        }
        // Close the last bin, so a cycle that ended in it is not lost, and settle an axis
        // still waiting for a full window.
        if let last { builder.finish(after: last) }
        for event in pauses[next...] { builder.ingest(event) }
        let detector = builder.detector
        let cycles = builder.cyclesWithSides
        let strokes = expand(cycles, strokesPerCycle: detector.strokesPerCycle) { detector.isPaused(at: $0) }
        let detection = Detection(
            cycles: cycles.map { cycle in
                var cycle = cycle
                cycle.t = toSessionTime(cycle.t)
                return cycle
            },
            strokes: strokes.map { Stroke(t: toSessionTime($0.t), side: $0.side) },
            activity: builder.activity.mapTimes { (toSessionTime($0), toSessionTime($1)) })
        return (detection, last != nil)
    }

    /// Streams recorded motion from disk, keeping a single detector across chunks.
    /// Pass the same recording read with `includeMotion: false`.
    public static func detect(
        folder: URL, session: RawSession, config: StrokeDetector.Config = StrokeDetector.Config()
    ) throws -> Detection? {
        let origin = session.monotonicStart
        let clock = SessionClock(startedAt: session.meta.startedAt, anchors: session.clockAnchors)
        let result = try detect(
            sport: session.meta.sport, events: session.pauseEventsOnMonotonicClock ?? session.events,
            config: config, toSessionTime: { session.meta.version >= 4 ? $0 : clock.fromMono($0 + origin) }
        ) { consume in
            _ = try RawSessionReader.forEachMotion(in: folder) { sample in
                var sample = sample
                sample.t -= origin
                consume(sample)
            }
        }
        return result.hasMotion ? result.detection : nil
    }

    /// Detects strokes in a recording. Motion read from files carries its monotonic time,
    /// and the session's pause events are kept on that clock, so detection runs on the
    /// monotonic clock and is then converted to session time with the clock anchors.
    public static func detect(session: RawSession, config: StrokeDetector.Config = StrokeDetector.Config()) -> Detection {
        let sport = session.meta.sport
        guard let pauseEvents = session.pauseEventsOnMonotonicClock, !session.motion.isEmpty,
            session.motion.allSatisfy({ $0.monotonic != nil })
        else {
            return detect(motion: session.motion, sport: sport, events: session.events, config: config)
        }
        let origin = session.monotonicStart
        // Monotonic order is recording order, whatever the wall clock did.
        let motion = session.motion.map { sample in
            var sample = sample
            sample.t = (sample.monotonic ?? 0) - origin
            return sample
        }.sorted { $0.t < $1.t }
        let clock = SessionClock(
            startedAt: session.meta.startedAt, anchors: session.clockAnchors.sorted { $0.mono < $1.mono })
        return detect(motion: motion, sport: sport, events: pauseEvents, config: config) {
            session.meta.version >= 4 ? $0 : clock.fromMono($0 + origin)
        }
    }

    /// Strokes in `cycles` outside every `excluded` interval, counted the way session detail
    /// counts them (`init(session:selection:)`): kayak cycles expanded into their two strokes
    /// first, then a stroke left out when it falls in a manual pause (`isPaused`, on the
    /// cycles' clock) or in an excluded interval (on session time, which `toSessionTime` maps
    /// the cycles' clock to), its start included and its end not. For the live count, with
    /// the engine's `autoPausedIntervals`.
    public static func strokeCount(
        cycles: [StrokeDetector.Cycle], strokesPerCycle: Int, excluding excluded: [ClosedRange<Double>],
        isPaused: (Double) -> Bool = { _ in false }, toSessionTime: (Double) -> Double = { $0 }
    ) -> Int {
        func isExcluded(_ t: Double) -> Bool {
            let session = toSessionTime(t)
            return excluded.contains { $0.lowerBound <= session && session < $0.upperBound }
        }
        return expand(cycles, strokesPerCycle: strokesPerCycle) { isPaused($0) || isExcluded($0) }.count
    }

    /// Strokes from cycles: the cycle's own, plus for kayak the other blade's stroke half a
    /// cycle later. A stroke inside a manual pause is left out.
    static func expand(
        _ cycles: [StrokeDetector.Cycle], strokesPerCycle: Int, isPaused: (Double) -> Bool = { _ in false }
    ) -> [Stroke] {
        var strokes: [Stroke] = []
        for (index, cycle) in cycles.enumerated() {
            if !isPaused(cycle.t) { strokes.append(Stroke(t: cycle.t, side: cycle.side)) }
            guard strokesPerCycle == 2 else { continue }
            let next = index + 1 < cycles.count ? cycles[index + 1].period : nil
            let half = (next ?? cycle.period ?? 1.5) / 2
            if !isPaused(cycle.t + half) { strokes.append(Stroke(t: cycle.t + half, side: nil)) }
        }
        return strokes
    }

    /// Analyzes `motion` (session time) for `sport`. See `init(detection:…)`.
    public init(
        motion: [MotionSample], sport: Sport, events: [SessionEvent] = [], distance: Double?,
        retained: [ClosedRange<Double>]? = nil, clock: (Double) -> Double = { $0 },
        config: StrokeDetector.Config = StrokeDetector.Config()
    ) {
        self.init(
            detection: Self.detect(motion: motion, sport: sport, events: events, config: config), sport: sport,
            distance: distance, retained: retained, clock: clock)
    }

    /// Analyzes a detection. Only strokes inside `retained` count when it is given (each on
    /// its own time), and only periods with both ends in the same range count toward rates.
    /// `clock` maps session time to the output clock. `distance` is the distance paddled, m.
    public init(
        detection: Detection, sport: Sport, distance: Double?, retained: [ClosedRange<Double>]? = nil,
        clock: (Double) -> Double = { $0 }
    ) {
        let strokesPerCycle = sport == .kayak ? 2 : 1
        func isRetained(_ t: Double) -> Bool { retained?.contains { $0.contains(t) } ?? true }
        let strokes = detection.strokes.filter { isRetained($0.t) }.map { Stroke(t: clock($0.t), side: $0.side) }

        var rates: [RatePoint] = []
        // Each counted cycle's period in whole microseconds, in order: the session's rate and
        // `rateHalves` are both computed from these (see `rate(strokes:micros:)`).
        var countedMicros: [Double] = []
        var recent: [Double] = []
        var countedStrokes = 0
        for var cycle in detection.cycles {
            if let retained {
                guard let owner = retained.first(where: { $0.contains(cycle.t) }) else { continue }
                if let period = cycle.period, !owner.contains(cycle.t - period) { cycle.period = nil }
            }
            if let period = cycle.period {
                countedMicros.append((period * 1_000_000).rounded())
                countedStrokes += strokesPerCycle
                recent.append(period)
                if recent.count > 4 { recent.removeFirst() }
                if let rate = StrokeDetector.rate(periods: recent, strokesPerCycle: strokesPerCycle) {
                    rates.append(RatePoint(t: clock(cycle.t), strokeRate: rate))
                }
            } else {
                recent.removeAll()
            }
        }
        self.sport = sport
        self.strokes = strokes
        let countedMicroseconds = countedMicros.reduce(0, +)
        averageStrokeRate =
            countedStrokes >= 2 * strokesPerCycle && countedMicroseconds > 0
            ? Self.rate(strokes: Double(countedStrokes), micros: countedMicroseconds) : nil
        rateSeries = rates
        rateHalves =
            countedStrokes < 2 * strokesPerCycle
            ? nil : Self.rateHalves(micros: countedMicros, strokesPerCycle: strokesPerCycle)
        if let distance, distance > 0, !strokes.isEmpty {
            distancePerStroke = distance / Double(strokes.count)
        } else {
            distancePerStroke = nil
        }
        let sides = strokes.compactMap(\.side)
        sideSwitches = zip(sides, sides.dropFirst()).filter { $0 != $1 }.count
        sideBalance = sides.isEmpty ? nil : Double(sides.filter { $0 == 0 }.count) / Double(sides.count)
    }

    /// The selection's retained ranges (source clock) without its auto-paused intervals and
    /// vehicle legs.
    static func movingRanges(of selection: SessionSelection) -> [ClosedRange<Double>] {
        let paused = selection.replay.autoPausedIntervals.map { interval in
            let start = selection.sourceTime(forReplayTime: interval.lowerBound)
            return start...max(start, selection.sourceTime(forReplayTime: interval.upperBound))
        }
        return ranges(selection.retainedRanges, excluding: paused)
    }

    /// `ranges` with the sorted `paused` intervals cut out. A time at a pause's start is
    /// out and one at its resume is in, as for manual pauses.
    static func ranges(
        _ ranges: [ClosedRange<Double>], excluding paused: [ClosedRange<Double>]
    ) -> [ClosedRange<Double>] {
        var result: [ClosedRange<Double>] = []
        for range in ranges {
            var start = range.lowerBound
            var open = true
            for pause in paused where pause.upperBound >= range.lowerBound && pause.lowerBound <= range.upperBound {
                if pause.lowerBound > start { result.append(start...pause.lowerBound.nextDown) }
                if pause.upperBound >= range.upperBound {
                    open = false
                    break
                }
                start = max(start, pause.upperBound)
            }
            if open { result.append(start...range.upperBound) }
        }
        return result
    }

    /// Strokes for a selection of a recording (trimmed or not), on the replay clock, with
    /// distance per stroke from the selection's moving distance. Like distance, strokes and
    /// rates count only in moving time: not in a manual pause or auto-pause, or a vehicle leg.
    public init(session: RawSession, selection: SessionSelection) {
        self.init(detection: Self.detect(session: session), sport: session.meta.sport, selection: selection)
    }

    /// As `init(session:selection:)`, from a detection made earlier with `detect(session:)`.
    public init(detection: Detection, sport: Sport, selection: SessionSelection) {
        self.init(
            detection: detection, sport: sport, distance: selection.replay.metrics.distance,
            retained: Self.movingRanges(of: selection), clock: { selection.replayTime(forSourceTime: $0) })
        if sport.isPaddling {
            strokeIntervals = PaddlingStrokeInterval.makeIntervals(
                strokes: strokes, movement: selection.replay.paddlingMovement,
                start: selection.replayRanges[0].lowerBound)
        }
    }
}
