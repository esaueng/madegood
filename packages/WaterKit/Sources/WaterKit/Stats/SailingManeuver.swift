/// A post-session course-over-ground estimate of a tack or gybe.
public struct SailingManeuver: Sendable, Hashable {
    /// The estimated wind-axis crossing time and the standard tack or gybe event data.
    public let event: SessionEvent
    /// Observed approach and departure fix times on the displayed session clock.
    public let range: ClosedRange<Double>
}

extension SailingManeuver {
    /// Approach-to-departure time, s.
    public var duration: Double { range.upperBound - range.lowerBound }
    /// Lowest Doppler speed in the turn below the approach speed, percent.
    public var speedLossPercent: Double? { number("speedLossPct") }
    /// Course change between the approach and departure legs, degrees (always positive).
    public var turnAngle: Double? { number("angleDeg") }

    private func number(_ key: String) -> Double? {
        if case .number(let value)? = event.data?[key] { return value }
        return nil
    }
}

/// One usable sailing fix: session time, Doppler speed (m/s) and reported course over
/// ground (degrees true).
struct SailingObservation: Sendable, Hashable {
    let t: Double
    let speed: Double
    let course: Double
    /// A slow fix inside a light-air bridge (`SailingEvidenceBuilder`). Its course is
    /// interpolated between the fixes either side, so it is no course evidence for the
    /// wind, but its speed counts toward a turn's dip, VMG and the tack totals.
    var bridged = false
}

/// Splits accepted fixes into runs of sailing evidence. Session detail and the live
/// tracker both use it, so their runs agree.
///
/// A fix is evidence at `minimumCourseSpeed` or faster with a course and a reliable
/// course accuracy. Slower fixes, down to `minimumBridgeSpeed`, do not end the run when
/// a fix with a course follows within `maximumBridge` of the last one (a light-air
/// tack): their courses are interpolated along the shorter arc. Anything else ends the
/// run.
struct SailingEvidenceBuilder: Sendable {
    /// The GPS filter's own minimum speed for a trustworthy course, m/s.
    static let minimumCourseSpeed = GPSFilter.Config().minSpeedForCourse
    /// Fixes from this speed up to `minimumCourseSpeed` can be bridged, m/s. Not yet
    /// checked against light-air recordings.
    static let minimumBridgeSpeed = 0.2
    /// At most this long between the fixes with a course either side of a bridge, s.
    static let maximumBridge = 10.0

    private enum Kind {
        case course(Double)
        case bridgeable
        case invalid
    }

    private static func kind(speed: Double?, course: Double?, courseAccuracy: Double?) -> Kind {
        guard let speed, speed.isFinite else { return .invalid }
        guard speed >= minimumCourseSpeed else { return speed >= minimumBridgeSpeed ? .bridgeable : .invalid }
        guard let course, (0...360).contains(course),
            SailingManeuverDetector.reliableCourseAccuracy(courseAccuracy)
        else { return .invalid }
        return .course(course)
    }

    /// Whether a fix's reported course uncertainty ends the run, also when the GPS
    /// filter rejected the fix. A bridgeable slow fix's course is never used, so its
    /// uncertainty does not.
    static func uncertainCourseBreaksRun(speed: Double?, courseAccuracy: Double?) -> Bool {
        guard !SailingManeuverDetector.reliableCourseAccuracy(courseAccuracy) else { return false }
        if case .bridgeable = kind(speed: speed, course: nil, courseAccuracy: nil) { return false }
        return true
    }

    private var last: SailingObservation?
    private var pending: [(t: Double, speed: Double)] = []
    /// The open run's identifier: every observation `add` returns belongs to it.
    private(set) var runID = 0

    /// A pause, gap, anchor or unreliable course: evidence either side is not joined.
    mutating func breakRun() {
        last = nil
        pending.removeAll()
    }

    /// One fix, in time order. Returns the observations it completes: none while a
    /// bridge is open, otherwise the bridged fixes and then this one.
    mutating func add(t: Double, speed: Double?, course: Double?, courseAccuracy: Double?) -> [SailingObservation] {
        guard t.isFinite else { return [] }
        switch Self.kind(speed: speed, course: course, courseAccuracy: courseAccuracy) {
        case .invalid:
            breakRun()
            return []
        case .bridgeable:
            guard let last, let speed, t > (pending.last?.t ?? last.t) else { return [] }
            guard t - last.t < Self.maximumBridge else {
                breakRun()
                return []
            }
            pending.append((t, speed))
            return []
        case .course(let course):
            let observation = SailingObservation(t: t, speed: speed ?? 0, course: course)
            if let last, t <= (pending.last?.t ?? last.t) { return [] }
            if let last, pending.isEmpty || t - last.t <= Self.maximumBridge {
                let turn = GPSFilter.signedDifference(from: last.course, to: course)
                var result = pending.map { fix in
                    SailingObservation(
                        t: fix.t, speed: fix.speed,
                        course: GPSFilter.normalize(last.course + turn * (fix.t - last.t) / (t - last.t)),
                        bridged: true)
                }
                pending.removeAll()
                result.append(observation)
                self.last = observation
                return result
            }
            breakRun()
            runID += 1
            last = observation
            return [observation]
        }
    }
}

extension SessionSelection {
    /// Detect sailing maneuvers on this selection's clock, including after trimming.
    /// Supply a session-wide wind-from direction in degrees true (0...360); it is taken
    /// as resolved, so dead-run gybes count (docs/metrics.md, "Sailing maneuvers").
    /// Missing or invalid wind yields no events. Results are in chronological order.
    public func sailingManeuvers(windFromDegreesTrue wind: Double?) -> [SailingManeuver] {
        guard track.sport == .sailing, let wind, (0...360).contains(wind) else { return [] }
        return SailingManeuverDetector.detect(in: sailingObservationRuns(), windFrom: wind, rules: .resolvedSailing)
    }

    /// Fixes usable for sailing analysis, split into runs of uninterrupted evidence.
    /// Pauses, retained-span cuts, GPS gaps and anchors, a missing or unreliable course
    /// (including on a rejected fix) and speeds too low for a course all end a run,
    /// except for a short light-air bridge (`SailingEvidenceBuilder`).
    func sailingObservationRuns() -> [[SailingObservation]] {
        let timeline = SessionReplayTimeline(replay: replay, recordedFixes: track.gps, endTime: duration)
        var unreliableCourses = track.gps.lazy.filter {
            $0.t.isFinite
                && SailingEvidenceBuilder.uncertainCourseBreaksRun(speed: $0.speed, courseAccuracy: $0.courseAccuracy)
        }.makeIterator()
        var unreliableCourse = unreliableCourses.next()
        var transitions = replay.events.lazy.filter {
            $0.t.isFinite && ($0.type == .start || $0.type == .pause || $0.type == .resume)
        }.makeIterator()
        var transition = transitions.next()
        var builder = SailingEvidenceBuilder()
        var runs: [[SailingObservation]] = []
        var run: [SailingObservation] = []
        var runID = builder.runID
        for (index, (span, range)) in zip(replay.fixSpans, replayRanges).enumerated() {
            // The selection supplies the original manual pause state at each span start.
            // Any previous auto-pause state ends at the cut.
            while index > 0, let event = transition, event.t < range.lowerBound {
                transition = transitions.next()
            }
            var paused = false
            var routeSegment: Int?
            for (fix, point) in zip(span, timeline.points[span.indices]) {
                // A discarded GPS fix can still indicate that course was unreliable
                // between otherwise accepted positions.
                while let uncertain = unreliableCourse, uncertain.t <= fix.t {
                    builder.breakRun()
                    unreliableCourse = unreliableCourses.next()
                }
                if point.routeSegment != routeSegment {
                    builder.breakRun()
                    routeSegment = point.routeSegment
                }
                while let event = transition, event.t <= fix.t {
                    builder.breakRun()
                    paused = event.type == .pause
                    transition = transitions.next()
                }
                guard !paused, fix.t >= 0, fix.t <= duration else {
                    builder.breakRun()
                    continue
                }
                for observation in builder.add(
                    t: fix.t, speed: point.speed, course: fix.course, courseAccuracy: fix.courseAccuracy)
                {
                    if builder.runID != runID {
                        if !run.isEmpty { runs.append(run) }
                        run.removeAll(keepingCapacity: true)
                        runID = builder.runID
                    }
                    run.append(observation)
                }
            }
            builder.breakRun()
        }
        if !run.isEmpty { runs.append(run) }
        return runs
    }
}

/// A turn found without a wind direction: a sustained course change of more than 60°
/// between stable legs with a speed dip, the same checks as a tack or gybe except the
/// axis crossing. Tacks and gybes are such turns; bear-aways and round-ups at a mark
/// rarely dip below the slower leg's speed, so they rarely are.
struct SailingTurn: Sendable, Hashable {
    /// Approach-leg edge to departure-leg edge, session time.
    let range: ClosedRange<Double>
    /// Midway between the approach and departure legs' mean courses, on the arc the boat
    /// turned through, degrees true: the wind for a tack, downwind for a gybe.
    let through: Double
    /// When the course passed `through`, s.
    let t: Double
}

struct SailingManeuverDetector {
    static let maximumTurnDuration = 20.0
    static let stableLegDuration = 3.0
    static let maximumLegSpread = 12.0
    static let axisProximity = 20.0
    static let maximumCounterturn = 20.0
    /// A pivot for a wind-free turn search: the smoothed course moved at least this much
    /// in one step, degrees.
    static let turningStep = 3.0

    /// Dead-run gybes (`Rules.deadRunGybes`): a turn of 60° or less across the downwind
    /// axis counts as a gybe when legs of at least `deadRunLegDuration` either side keep
    /// their mean courses between `deadRunMinimumOffset` and `deadRunMaximumOffset` from
    /// dead downwind, on opposite sides, more than `deadRunMinimumTurn` apart, with the
    /// usual speed dip. Not yet checked against labelled recordings.
    static let deadRunMinimumTurn = 20.0
    static let deadRunLegDuration = 10.0
    static let deadRunMinimumOffset = 8.0
    static let deadRunMaximumOffset = 30.0

    /// What counts as a turn.
    struct Rules: Sendable, Hashable {
        /// The turn between the legs' edge fixes, degrees (exclusive bounds).
        var minimumTurnAngle = 60.0
        var maximumTurnAngle = 180.0
        /// Largest course change between consecutive smoothed fixes, degrees.
        var maximumCourseStep = 45.0
        /// When true, the fixes either side of the axis crossing may be as far from the
        /// axis as half their step (a fast turn at 1 Hz); otherwise `axisProximity`.
        var crossingWithinHalfStep = false
        /// The lowest speed in the turn must be this fraction below the slower leg's
        /// mean; 0 requires no dip.
        var minimumSpeedDipFraction = 0.10
        /// Count dead-run gybes. Only with a resolved wind: on an unresolved axis either
        /// end could be downwind.
        var deadRunGybes = false

        static let sailing = Rules()
        static let resolvedSailing = Rules(deadRunGybes: true)
        /// A planing gybe keeps its speed, and a carve can turn 60° between 1 Hz fixes.
        static let windsurfing = Rules(
            maximumTurnAngle: 240, maximumCourseStep: 90, crossingWithinHalfStep: true, minimumSpeedDipFraction: 0)
    }

    static func reliableCourseAccuracy(_ accuracy: Double?) -> Bool {
        accuracy.map { (0...axisProximity).contains($0) } ?? true
    }

    private struct Observation {
        let t: Double
        let speed: Double
        var course: Double
    }

    private var run: [Observation] = []
    private(set) var maneuvers: [SailingManeuver] = []
    private(set) var turns: [SailingTurn] = []
    private let rules: Rules

    private init(rules: Rules) {
        self.rules = rules
    }

    /// Maneuvers in runs of observations, against a wind-from direction in degrees true.
    static func detect(
        in runs: [[SailingObservation]], windFrom wind: Double, rules: Rules = .sailing
    ) -> [SailingManeuver] {
        detect(in: runs, wind: { _ in wind }, rules: rules)
    }

    /// Maneuvers against a wind that changes over the session (degrees true at a time).
    static func detect(
        in runs: [[SailingObservation]], wind: (Double) -> Double, rules: Rules = .sailing
    ) -> [SailingManeuver] {
        var detector = SailingManeuverDetector(rules: rules)
        for run in runs {
            for observation in run {
                detector.append(
                    t: observation.t, speed: observation.speed,
                    courseRelativeToWind: observation.course - wind(observation.t))
            }
            detector.finishRun()
        }
        return detector.maneuvers
    }

    /// Turns found without a wind direction (`SailingTurn`), in time order.
    static func turns(in runs: [[SailingObservation]], rules: Rules = .sailing) -> [SailingTurn] {
        var detector = SailingManeuverDetector(rules: rules)
        for run in runs {
            for observation in run {
                detector.append(t: observation.t, speed: observation.speed, courseRelativeToWind: observation.course)
            }
            detector.finishTurnRun()
        }
        return detector.turns
    }

    mutating func append(t: Double, speed: Double, courseRelativeToWind: Double) {
        let course =
            run.last.map {
                $0.course + GPSFilter.signedDifference(from: $0.course, to: courseRelativeToWind)
            } ?? courseRelativeToWind
        run.append(Observation(t: t, speed: speed, course: course))
    }

    /// A centered median on unwrapped courses removes single-fix spikes without
    /// delaying a steady turn or averaging across north or the downwind axis.
    private func smoothedRun() -> [Observation]? {
        guard run.count >= 6 else { return nil }
        var smoothed = run
        for i in 1..<(run.count - 1) {
            let (a, b, c) = (run[i - 1].course, run[i].course, run[i + 1].course)
            smoothed[i].course = max(min(a, b), min(max(a, b), c))
        }
        return smoothed
    }

    mutating func finishRun() {
        defer { run.removeAll(keepingCapacity: true) }
        guard let smoothed = smoothedRun() else { return }
        for i in 1..<smoothed.count {
            guard let maneuver = Self.maneuver(in: smoothed, crossingAt: i, rules: rules),
                maneuvers.last.map({ $0.range.upperBound <= maneuver.range.lowerBound }) ?? true
            else { continue }
            maneuvers.append(maneuver)
        }
    }

    private mutating func finishTurnRun() {
        defer { run.removeAll(keepingCapacity: true) }
        guard let fixes = smoothedRun() else { return }
        var floor = 0
        var pivot = 1
        while pivot < fixes.count {
            if abs(fixes[pivot].course - fixes[pivot - 1].course) >= Self.turningStep,
                let (turn, departure) = Self.turn(in: fixes, pivot: pivot, floor: floor, rules: rules)
            {
                turns.append(turn)
                floor = departure
                pivot = departure + 1
            } else {
                pivot += 1
            }
        }
    }

    /// The turn around a pivot step (from `pivot - 1` to `pivot`): the nearest stable
    /// legs either side, no earlier than `floor`.
    private static func turn(in fixes: [Observation], pivot: Int, floor: Int, rules: Rules)
        -> (SailingTurn, departure: Int)?
    {
        let approach = stride(from: pivot - 1, through: floor, by: -1)
            .prefix { fixes[pivot - 1].t - fixes[$0].t < maximumTurnDuration }
            .first { stableLeg(in: fixes, at: $0, direction: -1) != nil }
        let departure = (pivot..<fixes.count)
            .prefix { fixes[$0].t - fixes[pivot].t < maximumTurnDuration }
            .first { stableLeg(in: fixes, at: $0, direction: 1) != nil }
        guard let approach, let departure else { return nil }
        let start = fixes[approach]
        let end = fixes[departure]
        let turn = end.course - start.course
        guard end.t - start.t <= maximumTurnDuration, abs(turn) > rules.minimumTurnAngle,
            abs(turn) < rules.maximumTurnAngle,
            let checked = turnChecks(in: fixes, approach: approach, departure: departure, turn: turn, rules: rules)
        else { return nil }
        let through = (checked.before.course + checked.after.course) / 2
        var crossing = (start.t + end.t) / 2
        for i in (approach + 1)...departure
        where (fixes[i - 1].course - through) * (fixes[i].course - through) <= 0
            && fixes[i].course != fixes[i - 1].course
        {
            let (a, b) = (fixes[i - 1], fixes[i])
            crossing = a.t + (through - a.course) / (b.course - a.course) * (b.t - a.t)
            break
        }
        return (SailingTurn(range: start.t...end.t, through: GPSFilter.normalize(through), t: crossing), departure)
    }

    /// The checks a turn shares with a maneuver: every step at most `maximumCourseStep`,
    /// little counter-turn, stable legs either side and the speed dip. Returns the legs.
    private static func turnChecks(
        in fixes: [Observation], approach: Int, departure: Int, turn: Double, rules: Rules,
        axis: Double? = nil
    ) -> (before: (speed: Double, course: Double), after: (speed: Double, course: Double), minimumSpeed: Double)? {
        var counterturn = 0.0
        var minimumSpeed = min(fixes[approach].speed, fixes[departure].speed)
        for i in (approach + 1)...departure {
            let delta = fixes[i].course - fixes[i - 1].course
            guard abs(delta) <= rules.maximumCourseStep else { return nil }
            if let axis, abs(fixes[i].course - axis) >= 180 { return nil }
            counterturn += max(0, turn > 0 ? -delta : delta)
            minimumSpeed = min(minimumSpeed, fixes[i].speed)
        }
        guard counterturn <= maximumCounterturn,
            let legBefore = stableLeg(in: fixes, at: approach, direction: -1),
            let legAfter = stableLeg(in: fixes, at: departure, direction: 1),
            rules.minimumSpeedDipFraction <= 0
                || minimumSpeed <= min(legBefore.speed, legAfter.speed) * (1 - rules.minimumSpeedDipFraction)
        else { return nil }
        return (legBefore, legAfter, minimumSpeed)
    }

    private static func maneuver(
        in fixes: [Observation], crossingAt right: Int, rules: Rules
    ) -> SailingManeuver? {
        let before = fixes[right - 1]
        let after = fixes[right]
        let beforeHalf = (before.course / 180).rounded(.down)
        let afterHalf = (after.course / 180).rounded(.down)
        guard beforeHalf != afterHalf else { return nil }

        let axis = max(beforeHalf, afterHalf) * 180
        let step = after.course - before.course
        let proximity = rules.crossingWithinHalfStep ? max(axisProximity, abs(step) / 2) : axisProximity
        guard abs(step) <= rules.maximumCourseStep,
            min(abs(before.course - axis), abs(after.course - axis)) <= proximity
        else { return nil }
        let crossing = before.t + (axis - before.course) / step * (after.t - before.t)

        let approach = stride(from: right - 1, through: 0, by: -1)
            .prefix { crossing - fixes[$0].t < maximumTurnDuration }
            .first { stableLeg(in: fixes, at: $0, direction: -1) != nil }
        let departure = (right..<fixes.count)
            .prefix { fixes[$0].t - crossing < maximumTurnDuration }
            .first { stableLeg(in: fixes, at: $0, direction: 1) != nil }
        guard let approach, let departure else { return nil }

        let start = fixes[approach]
        let end = fixes[departure]
        let turn = end.course - start.course
        let isGybe = axis.truncatingRemainder(dividingBy: 360) != 0
        guard end.t - start.t <= maximumTurnDuration, abs(turn) < rules.maximumTurnAngle,
            (start.course - axis) * (end.course - axis) < 0
        else { return nil }
        if abs(turn) <= rules.minimumTurnAngle {
            // A dead-run gybe: a smaller turn, but held on both sides of the run. The
            // edge fixes of so small a turn can be inside it, so it is measured between
            // the long legs' means.
            guard rules.deadRunGybes, isGybe,
                let longBefore = stableLeg(in: fixes, at: approach, direction: -1, duration: deadRunLegDuration),
                let longAfter = stableLeg(in: fixes, at: departure, direction: 1, duration: deadRunLegDuration),
                abs(longAfter.course - longBefore.course) > deadRunMinimumTurn,
                (longBefore.course - axis) * (longAfter.course - axis) < 0,
                [longBefore.course, longAfter.course].allSatisfy({
                    (deadRunMinimumOffset...deadRunMaximumOffset).contains(abs($0 - axis))
                })
            else { return nil }
        }

        guard
            let checked = turnChecks(
                in: fixes, approach: approach, departure: departure, turn: turn, rules: rules, axis: axis)
        else { return nil }
        let (legBefore, legAfter, minimumSpeed) = checked
        let speedBefore = legBefore.speed

        let event = SessionEvent(
            t: crossing, type: isGybe ? .gybe : .tack,
            data: [
                "durationS": .number(end.t - start.t),
                "speedLossPct": .number((1 - minimumSpeed / speedBefore) * 100),
                // Between the legs' mean courses: the edge fixes can already be turning.
                "angleDeg": .number(abs(legAfter.course - legBefore.course)),
            ])
        return SailingManeuver(event: event, range: start.t...end.t)
    }

    /// Mean Doppler speed and (unwrapped) course of a sustained course leading into or out
    /// of a turn. Require at least three fixes spanning `duration` to `duration` + 2
    /// seconds (3–5 s by default) within a 12° course band.
    private static func stableLeg(
        in fixes: [Observation], at start: Int, direction: Int, duration: Double = stableLegDuration
    ) -> (speed: Double, course: Double)? {
        let anchor = fixes[start]
        var low = anchor.course
        var high = anchor.course
        var speedSum = anchor.speed
        var courseSum = anchor.course
        var count = 1
        var index = start + direction
        while fixes.indices.contains(index) {
            let sample = fixes[index]
            let span = abs(sample.t - anchor.t)
            guard span <= duration + 2 else { break }
            low = min(low, sample.course)
            high = max(high, sample.course)
            guard high - low <= maximumLegSpread else { break }
            speedSum += sample.speed
            courseSum += sample.course
            count += 1
            if count >= 3, span >= duration {
                return (speedSum / Double(count), courseSum / Double(count))
            }
            index += direction
        }
        return nil
    }
}
