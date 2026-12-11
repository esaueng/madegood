import Foundation
import Testing

@testable import WaterKit

/// Windward mark, laylines, VMG to the mark and the layline cue (docs/metrics.md,
/// "Windward mark and laylines").
@Suite struct WindwardMarkTests {
    /// A mark at the synthetic origin.
    static let mark = WindwardMark(latitude: 10, longitude: -30, time: 0, fixes: 3, accuracy: 4)

    /// A fix `distance` m from the mark with the mark at `bearing` (degrees true) from it,
    /// heading straight for it unless `course` says otherwise.
    static func fix(
        t: Double, bearingToMark bearing: Double, distance: Double, speed: Double? = 5, course: Double? = nil,
        courseAccuracy: Double? = nil
    ) -> GPSFix {
        let point = Geo.destination(lat: mark.latitude, lon: mark.longitude, bearing: bearing + 180, distance: distance)
        return GPSFix(
            t: t, latitude: point.lat, longitude: point.lon, horizontalAccuracy: 5, speed: speed,
            course: course ?? GPSFilter.normalize(bearing), courseAccuracy: courseAccuracy)
    }

    /// A live wind estimate with the axis through `wind` and legs `legAngle` apart around it,
    /// and the last tack or gybe's measurement of the wind, if any.
    static func sailing(
        wind: Double, legAngle: Double = 90, confidence: Double = 0.9, uncertainty: Double = 4,
        lightAir: Bool = false, tacks: Int = 3, legsAround: Double? = nil, measured: WindMeasurement? = nil,
        measurements: [WindMeasurement] = []
    ) -> LiveSailing {
        let center = legsAround ?? wind
        let estimate = WindEstimate(
            fromDegrees: GPSFilter.normalize(wind), axisConfidence: confidence, axisUncertainty: uncertainty,
            legCourses: [GPSFilter.normalize(center - legAngle / 2), GPSFilter.normalize(center + legAngle / 2)],
            legAngle: legAngle, side: .unresolved, lightAir: lightAir)
        let all = (measurements + (measured.map { [$0] } ?? [])).sorted { $0.t < $1.t }
        return LiveSailing(wind: estimate, tacks: tacks, windMeasurements: all)
    }

    /// Fixes of a tack across `wind`'s axis (a gybe with `gybe`) starting at `start`: 5 s
    /// at 45° (135°) off it on one side, 6 s turning with the speed halved, 5 s at 45°
    /// (135°) off on the other side. The last fix carries the session's measurement of the
    /// turn's axis (`measured`, the axis it crossed unless given), as the engine reports it
    /// once the departure leg is in. With `crossing: false` the boat bears away instead,
    /// from 45° to 135° off on the same side: no maneuver across the axis.
    static func tack(
        from start: Double, wind: Double, gybe: Bool = false, crossing: Bool = true, measured: Double? = nil,
        bearing: Double = 10, distance: Double = 600
    ) -> (fixes: [(GPSFix, LiveSailing)], crossing: Double) {
        let (a, b): (Double, Double) =
            crossing ? (gybe ? (135, 225) : (-45, 45)) : (45, 135)
        var courses = Array(repeating: a, count: 5)
        courses += (1...6).map { a + (b - a) * Double($0) / 7 }
        courses += Array(repeating: b, count: 5)
        let through = (a + b) / 2
        let measurement = WindMeasurement(t: start + 7.5, axis: GPSFilter.normalize(measured ?? wind + through))
        let fixes = courses.enumerated().map { index, course in
            let turning = (5..<11).contains(index)
            return (
                Self.fix(
                    t: start + Double(index), bearingToMark: bearing, distance: distance, speed: turning ? 2.5 : 5,
                    course: GPSFilter.normalize(wind + course)),
                Self.sailing(wind: wind, measured: index == courses.count - 1 ? measurement : nil)
            )
        }
        return (fixes, start + 7.5)
    }

    /// Feeds `tack(…)`'s fixes, processed at the clock time `now` if given.
    @discardableResult
    static func feed(
        _ tack: (fixes: [(GPSFix, LiveSailing)], crossing: Double), into tracker: inout WindwardMarkTracker,
        now: Double? = nil
    ) -> [LaylineCue] {
        tack.fixes.compactMap { tracker.ingest($0.0, sailing: $0.1, now: now).cue }
    }

    /// A tracker on `mark` with the user's wind at `wind` (000° unless said otherwise).
    static func tracker(wind: Double? = 0) -> WindwardMarkTracker {
        var tracker = WindwardMarkTracker(mark: mark)
        tracker.setWind(wind)
        return tracker
    }

    /// Whether an engine's estimate passes the laylines' gates (confident, not light air).
    static func isConfident(_ sailing: LiveSailing?) -> Bool {
        let config = WindwardMarkTracker.Config()
        guard let wind = sailing?.wind else { return false }
        return !wind.lightAir && wind.axisConfidence >= config.minimumConfidence
            && wind.axisUncertainty <= config.maximumAxisUncertainty
    }

    // MARK: Distance, bearing, VMG to the mark

    @Test func vmgToTheMarkHasTheRightSign() throws {
        // The mark due north, 500 m away. The position never moves: VMG comes from the
        // Doppler speed and course only, never from positions.
        for (course, expected) in [(0.0, 5.0), (180, -5), (90, 0), (45, 5 * cos(Double.pi / 4)), (300, 2.5)] {
            var tracker = Self.tracker()
            for t in 0...12 {
                tracker.ingest(Self.fix(t: Double(t), bearingToMark: 0, distance: 500, course: course), sailing: nil)
            }
            let reading = try #require(tracker.reading(at: 12))
            #expect(abs(reading.distance - 500) < 0.5)
            #expect(abs(GPSFilter.signedDifference(from: 0, to: reading.bearing ?? .nan)) < 0.01)
            #expect(abs((reading.vmc ?? .nan) - expected) < 1e-6, "course \(course)")
            if expected >= WindwardMarkTracker.Config().minimumClosingSpeed {
                #expect(abs((reading.timeToMark ?? .nan) - 500 / expected) < 0.5)
            } else {
                #expect(reading.timeToMark == nil, "course \(course): not closing")
            }
        }
    }

    @Test func vmgAveragesTheTrailingWindowAndCountsStoppingAsNotClosing() throws {
        var tracker = Self.tracker()
        // 10 s straight at the mark at 4 m/s, then 5 s stopped (0.2 m/s, no usable course).
        for t in 0...10 {
            tracker.ingest(Self.fix(t: Double(t), bearingToMark: 0, distance: 300, speed: 4, course: 0), sailing: nil)
        }
        #expect(abs((tracker.latest?.vmc ?? 0) - 4) < 1e-9)
        for t in 11...15 {
            tracker.ingest(Self.fix(t: Double(t), bearingToMark: 0, distance: 300, speed: 0.2), sailing: nil)
        }
        // 5 s at 4 m/s and 5 s at 0 in the last 10 s.
        #expect(abs((tracker.latest?.vmc ?? 0) - 2) < 1e-9)
        // A fix with no trusted speed adds nothing; a GPS gap clears the window.
        tracker.ingest(Self.fix(t: 30, bearingToMark: 0, distance: 300, speed: 4, course: 0), sailing: nil)
        #expect(tracker.latest?.vmc == nil)
        #expect(tracker.latest?.timeToMark == nil)
    }

    @Test func bearingWrapsAroundNorth() throws {
        // Mark at 359° and 1°, course 1° and 359°: 2° off either way, never 358°.
        for (bearing, course) in [(359.0, 1.0), (1, 359), (0.2, 359.8)] {
            var tracker = Self.tracker()
            for t in 0...10 {
                tracker.ingest(
                    Self.fix(t: Double(t), bearingToMark: bearing, distance: 800, course: course),
                    sailing: Self.sailing(wind: 0))
            }
            let reading = try #require(tracker.latest)
            let off = abs(GPSFilter.signedDifference(from: course, to: bearing))
            #expect(
                abs((reading.bearing ?? .nan) - bearing) < 0.01 || abs((reading.bearing ?? .nan) - bearing) > 359.99)
            #expect(abs((reading.vmc ?? .nan) - 5 * cos(off * .pi / 180)) < 1e-6)
            let arrow = try #require(reading.arrow)
            #expect(arrow >= 0 && arrow < 360)
            #expect(
                abs(
                    GPSFilter.signedDifference(from: 0, to: arrow)
                        - GPSFilter.signedDifference(from: course, to: bearing)) < 0.01)
            #expect(reading.isCourseRelative)
            // Wind from 000°: a mark 1–2° off the wind is between the laylines.
            #expect(reading.layline == .inside)
        }
    }

    @Test func atTheMarkThereIsNoBearingOrLayline() throws {
        var tracker = Self.tracker()
        tracker.ingest(Self.fix(t: 0, bearingToMark: 60, distance: 25, course: 60), sailing: Self.sailing(wind: 0))
        let reading = try #require(tracker.latest)
        #expect(reading.isAtMark)
        #expect(reading.bearing == nil && reading.arrow == nil && reading.vmc == nil && reading.timeToMark == nil)
        #expect(reading.layline == .unavailable(.atMark))
    }

    @Test func unusableCourseKeepsTheArrowNorthUp() throws {
        var tracker = Self.tracker()
        tracker.ingest(
            Self.fix(t: 0, bearingToMark: 70, distance: 400, course: 10, courseAccuracy: 45), sailing: nil)
        let reading = try #require(tracker.latest)
        #expect(!reading.isCourseRelative)
        #expect(abs((reading.arrow ?? .nan) - 70) < 0.01)
        #expect(tracker.reading(at: 10) != nil)
        #expect(tracker.reading(at: 10.5) == nil)
    }

    // MARK: Laylines

    @Test func laylinesWithTheMarkDeadUpwindAndOffAxis() throws {
        // Wind 000° (axis only), measured 90° tacks: laylines 45° either side.
        let cases: [(bearing: Double, expected: LaylineStatus)] = [
            (0, .inside), (30, .inside), (-30, .inside), (44, .inside),
            (50, .reached(.port, beyond: 5)), (-50, .reached(.starboard, beyond: 5)),
            // Far overstood: still the port layline, the wind being the user's end.
            (80, .reached(.port, beyond: 35)),
        ]
        for (bearing, expected) in cases {
            var tracker = Self.tracker()
            tracker.ingest(Self.fix(t: 0, bearingToMark: 0, distance: 900, course: 0), sailing: Self.sailing(wind: 0))
            tracker.ingest(
                Self.fix(t: 1, bearingToMark: bearing, distance: 600, course: 0), sailing: Self.sailing(wind: 0))
            let reading = try #require(tracker.latest)
            switch (reading.layline, expected) {
            case (.reached(let side, let beyond), .reached(let wantSide, let wantBeyond)):
                #expect(side == wantSide, "bearing \(bearing)")
                #expect(abs(beyond - wantBeyond) < 0.01, "bearing \(bearing)")
            default:
                #expect(reading.layline == expected, "bearing \(bearing)")
            }
            #expect(reading.windFrom == 0)
            #expect(reading.tackAngle == 90 && reading.tackAngleIsMeasured)
        }
    }

    /// GPS courses cannot tell a beat from a run, and an estimate lags a shift, so the
    /// laylines use the user's wind alone, wherever the estimate's axis is.
    @Test func theLaylinesUseTheUsersWindNotTheEstimate() throws {
        // The estimate takes its legs (a run's, around 180°) as upwind; the user says 010°.
        var tracker = Self.tracker(wind: 10)
        tracker.ingest(Self.fix(t: 0, bearingToMark: 20, distance: 600), sailing: Self.sailing(wind: 180))
        #expect(tracker.latest?.windFrom == 10)
        #expect(tracker.latest?.layline == .inside)
        // Past the mark, it is downwind, not a beat to a flipped wind.
        tracker.ingest(Self.fix(t: 1, bearingToMark: 170, distance: 300), sailing: Self.sailing(wind: 180))
        #expect(tracker.latest?.layline == .unavailable(.markDownwind))
        // An estimate 90° off changes nothing either.
        tracker.ingest(Self.fix(t: 2, bearingToMark: 20, distance: 600), sailing: Self.sailing(wind: 100))
        #expect(tracker.latest?.windFrom == 10)
        // The user says 170°: now the mark is dead upwind.
        tracker.setWind(170)
        #expect(tracker.windSetting == 170)
        tracker.ingest(Self.fix(t: 3, bearingToMark: 170, distance: 300), sailing: Self.sailing(wind: 0))
        #expect(tracker.latest?.windFrom == 170)
        #expect(tracker.latest?.layline == .inside)
        // A new ping keeps the user's wind; clearing the mark too.
        tracker.set(Self.mark)
        tracker.clear()
        #expect(tracker.windSetting == 170)
        tracker.setWind(.nan)
        #expect(tracker.windSetting == nil)
    }

    /// Sol re-check of #306 (3ad5eef), 1: a beat in a 000° wind, 70 s stopped while the wind
    /// moves to 050°, then six fixes on 095° (close-hauled in the new wind), and the user sets
    /// the right wind, 050°. The laylines came from the estimate's axis, still 000°, being
    /// within 60° of the setting, and showed "inside" for a mark at 316.4°, which is downwind
    /// in the real wind.
    @Test func theSettingNotTheEstimatesOldAxisPlacesTheLaylines() throws {
        let beat = SyntheticCourse.beat(windFrom: 0, legs: [150, 150, 150, 150])
        let last = try #require(beat.fixes.last)
        let point = Geo.destination(lat: last.latitude, lon: last.longitude, bearing: 316.4, distance: 400)
        var tracker = WindwardMarkTracker(
            mark: WindwardMark(latitude: point.lat, longitude: point.lon, time: 0, fixes: 3, accuracy: 4))
        var engine = SessionEngine(sport: .sailing)
        engine.ingest(.event(SessionEvent(t: 0, type: .start)))
        for fix in beat.fixes {
            engine.ingest(.gps(fix))
            if tracker.windSetting == nil, Self.isConfident(engine.snapshot.sailing) { tracker.setWind(0) }
            tracker.ingest(fix, sailing: engine.snapshot.sailing)
        }
        var t = last.t
        for _ in 1...70 {
            t += 1
            let fix = GPSFix(
                t: t, latitude: last.latitude, longitude: last.longitude, horizontalAccuracy: 5, speed: 0.1,
                course: nil)
            engine.ingest(.gps(fix))
            tracker.ingest(fix, sailing: engine.snapshot.sailing)
        }
        var position = (lat: last.latitude, lon: last.longitude)
        for step in 1...6 {
            t += 1
            let fix = GPSFix(
                t: t, latitude: position.lat, longitude: position.lon, horizontalAccuracy: 5, speed: 5, course: 95)
            position = Geo.destination(lat: position.lat, lon: position.lon, bearing: 95, distance: 5)
            engine.ingest(.gps(fix))
            // The user sets the right wind between the first two fixes.
            if step == 2 { tracker.setWind(50, at: t - 0.5) }
            tracker.ingest(fix, sailing: engine.snapshot.sailing)
        }
        // The premise: the estimate is confident and still on the old axis.
        let estimate = try #require(engine.snapshot.sailing?.wind)
        #expect(Self.isConfident(engine.snapshot.sailing))
        #expect(Self.axisOffset(estimate.fromDegrees, from: 0) < 5)
        let reading = try #require(tracker.reading(at: t))
        #expect(reading.windFrom == 50)
        #expect(reading.layline == .unavailable(.markDownwind))
    }

    /// No wind from the user: distance, bearing and VMG to the mark, but no layline and no
    /// cue, however clearly the boat crosses one.
    @Test func withoutTheUsersWindThereIsNoLaylineOrCue() throws {
        var tracker = Self.tracker(wind: nil)
        let cues = Self.cues(Array(stride(from: 30.5, through: 60, by: 1)), into: &tracker)
        #expect(cues.isEmpty)
        #expect(tracker.latest?.layline == .unavailable(.windNotSet))
        #expect(tracker.latest?.windFrom == nil)
        #expect(tracker.latest?.bearing != nil && tracker.latest?.vmc != nil)
        // Set at the layline: the next crossing is quiet (seen first from outside), and
        // back inside and out again cues.
        tracker.setWind(0)
        #expect(Self.cues([60, 61], start: 30, into: &tracker).isEmpty)
        #expect(Self.cues([30, 30, 50], start: 32, into: &tracker).map(\.side) == [.port])
    }

    /// Only tacks and gybes measure the wind. One whose axis is `windSettingTolerance` or more
    /// off the user's wind ends the hold, a mark rounding included (Sol re-check of #306,
    /// cd49748, 1a); one within it changes nothing: the hold runs `windHoldTime` from the tap
    /// and no longer. A gybe measures the downwind end, so the axis counts, not the end.
    @Test func eachTurnEndsTheHoldOrChangesNothing() throws {
        let hold = WindwardMarkTracker.Config().windHoldTime
        enum Outcome { case holds, ends }
        for (axis, outcome) in [
            (0.0, Outcome.holds), (29, .holds), (331, .holds), (180, .holds), (151, .holds), (209, .holds),
            (30, .ends), (69, .ends), (330, .ends), (120, .ends), (240, .ends),
            (70, .ends), (90, .ends), (290, .ends), (110, .ends), (250, .ends), (270, .ends),
        ] {
            var tracker = Self.tracker()
            tracker.ingest(Self.fix(t: 0, bearingToMark: 10, distance: 600), sailing: Self.sailing(wind: 0))
            let gybe = Self.axisOffset(axis, from: 180) < Self.axisOffset(axis, from: 0) || axis == 180
            let tack = Self.tack(
                from: 1, wind: 0, gybe: gybe && abs(GPSFilter.signedDifference(from: 180, to: axis)) < 90,
                measured: axis)
            #expect(Self.feed(tack, into: &tracker).isEmpty)
            switch outcome {
            case .holds:
                #expect(tracker.holdUntil == hold, "axis \(axis): held from the first fix, not extended")
                #expect(tracker.holdEnded == nil, "axis \(axis)")
                #expect(tracker.latest?.windFrom == 0, "axis \(axis)")
            case .ends:
                #expect(tracker.holdEnded == .shifted, "axis \(axis)")
                #expect(tracker.holdUntil == nil, "axis \(axis)")
                #expect(tracker.latest?.layline == .unavailable(.windShifted), "axis \(axis)")
                #expect(tracker.latest?.windFrom == nil, "axis \(axis)")
            }
        }
    }

    /// Sol re-check of #306, 1eee61e, 1: set 000° at 321 s, the true wind 090°. A turn from
    /// 315° to 045° while slowing, on one side of the true wind, measured 000° at 473.5 s, and
    /// a lone sweep across the setting's axis renewed the hold from 501 s to 653.5 s. Nothing
    /// extends the hold now: no laylines from the setting's `windHoldTime` on.
    @Test func aLoneSweepDoesNotExtendTheHold() throws {
        let hold = WindwardMarkTracker.Config().windHoldTime
        var tracker = WindwardMarkTracker(mark: Self.mark)
        var t = 300.0
        func sail(_ course: Double, speed: Double = 5, measured: WindMeasurement? = nil) {
            t += 1
            tracker.ingest(
                Self.fix(t: t, bearingToMark: 339, distance: 600, speed: speed, course: course),
                sailing: Self.sailing(wind: 0, measured: measured), now: t)
        }
        while t < 320 { sail(315) }
        tracker.setWind(0, at: 321)
        while t < 470 { sail(315) }
        // 315° to 045° through 000° at 473.5 s, slowing.
        for step in 1...6 { sail(GPSFilter.normalize(315 + 90 * Double(step) / 7), speed: 5 - 0.4 * Double(step)) }
        while t < 488 { sail(45) }
        sail(45, measured: WindMeasurement(t: 473.5, axis: 0))
        while t < 321 + hold + 40 {
            sail(45)
            let shown = tracker.reading(at: t)?.windFrom != nil
            #expect(shown == (t < 321 + hold), "t \(t)")
        }
    }

    /// Sol re-check of #306, 1eee61e, 2: a backward step of the wall clock with fixes released
    /// late stamped a tack 30 s after it happened, and dated its renewal 30 s late. However a
    /// turn is dated, it cannot hold the laylines past the setting's `windHoldTime`.
    @Test func aTackDatedLateDoesNotExtendTheHold() throws {
        let hold = WindwardMarkTracker.Config().windHoldTime
        var tracker = WindwardMarkTracker(mark: Self.mark)
        tracker.ingest(Self.fix(t: 0, bearingToMark: 10, distance: 600), sailing: Self.sailing(wind: 0), now: 0)
        tracker.setWind(0, at: 0)
        for t in stride(from: 4.0, through: hold - 30, by: 4) {
            tracker.ingest(Self.fix(t: t, bearingToMark: 10, distance: 600), sailing: Self.sailing(wind: 0), now: t)
        }
        // A tack crossing at hold − 20 s, its fixes stamped 30 s late, processed on time.
        let tack = Self.tack(from: hold + 2.5, wind: 0)
        for (fix, sailing) in tack.fixes {
            tracker.ingest(fix, sailing: sailing, now: fix.t - 30)
        }
        #expect(tracker.holdUntil == hold)
        #expect(tracker.reading(at: hold + 20, continuous: hold - 0.01)?.windFrom == 0)
        #expect(tracker.reading(at: hold + 20, continuous: hold)?.layline == .unavailable(.windExpired))
        tracker.advance(to: hold)
        #expect(tracker.holdEnded == .expired)
        #expect(tracker.reading(at: hold + 20)?.windFrom == nil)
    }

    /// Sol re-check of #306, 1eee61e, 3: a fix whose clock read stalled was processed with a
    /// time from before the deadline after the deadline had passed, and its tack renewed a
    /// hold that had already ended. A stale time cannot extend the hold either: no laylines at
    /// or past the setting's `windHoldTime`, whatever the call's clock says.
    @Test func aStalledReadDoesNotExtendTheHold() throws {
        let hold = WindwardMarkTracker.Config().windHoldTime
        var tracker = WindwardMarkTracker(mark: Self.mark)
        tracker.ingest(Self.fix(t: 0, bearingToMark: 10, distance: 600), sailing: Self.sailing(wind: 0), now: 0)
        tracker.setWind(0, at: 0)
        for t in stride(from: 4.0, through: hold - 20, by: 4) {
            tracker.ingest(Self.fix(t: t, bearingToMark: 10, distance: 600), sailing: Self.sailing(wind: 0), now: t)
        }
        // A tack crossing at hold − 9.5 s, found on its last fix, whose call read the clock 1 s
        // before the deadline and then stalled 9 s: no tick ran in between.
        let tack = Self.tack(from: hold - 17, wind: 0)
        for (index, (fix, sailing)) in tack.fixes.enumerated() {
            tracker.ingest(fix, sailing: sailing, now: index == tack.fixes.count - 1 ? hold - 1 : fix.t)
        }
        #expect(tracker.holdUntil == hold)
        // The deadline as the next tick or probe reads it, after the stall.
        for probe in [hold, hold + 0.5, hold + 8] {
            #expect(tracker.reading(at: probe)?.windFrom == nil, "probe \(probe)")
        }
    }

    /// Sol re-check of #306 (cd49748), 1: set 000°, the true wind 090°. A tack from 045° to
    /// 135° measures 090°, which was ignored as a rounding; then a turn from 135° to 225°, on
    /// the same side of the true wind, measured 180° and renewed the 000° hold, and the
    /// laylines showed "inside" 385 s after Set for a mark at 339°, downwind in the real
    /// wind. The engine's own measurements, here.
    @Test func aTackFarOffEndsTheHoldAndNothingAfterRestoresIt() throws {
        var engine = SessionEngine(sport: .sailing)
        engine.ingest(.event(SessionEvent(t: 0, type: .start)))
        var tracker = WindwardMarkTracker(mark: Self.mark)
        tracker.setWind(0, at: 0)
        var t = 0.0
        var shownAfterTheTack: [Double] = []
        var firstMeasurement: Double?
        func sail(_ course: Double, speed: Double = 5, for seconds: Int) {
            for _ in 0..<seconds {
                t += 1
                let fix = Self.fix(t: t, bearingToMark: 339, distance: 600, speed: speed, course: course)
                engine.ingest(.gps(fix))
                let measured = engine.snapshot.sailing?.windMeasurements ?? []
                if firstMeasurement == nil { firstMeasurement = measured.first?.axis }
                // A confident estimate, so only the hold decides.
                tracker.ingest(
                    fix, sailing: LiveSailing(wind: Self.sailing(wind: 0).wind, tacks: 3, windMeasurements: measured))
                if !measured.isEmpty, tracker.reading(at: t)?.windFrom != nil { shownAfterTheTack.append(t) }
            }
        }
        func turn(from a: Double, to b: Double) {
            for step in 1...6 { sail(a + (b - a) * Double(step) / 7, speed: 2.5, for: 1) }
        }
        sail(45, for: 60)
        turn(from: 45, to: 135)
        sail(135, for: 120)
        turn(from: 135, to: 225)
        sail(225, for: 200)
        // The premise: the session measured the tack near 090°.
        let first = try #require(firstMeasurement)
        #expect(Self.axisOffset(first, from: 90) < 10)
        #expect(shownAfterTheTack.isEmpty, "\(shownAfterTheTack.prefix(3))")
        #expect(tracker.reading(at: t)?.layline == .unavailable(.windShifted))
        #expect(t >= 385)
    }

    /// Sol re-check of #306, aefd334, 1: in the shifty race the rounding at 2504.644 s was
    /// found at the 2520 s scan and again, unrevised, at 2540 s, its axis different only by
    /// float rounding (about 3e-14°). The user set 022.5° at 2532 s, after the first; the
    /// second counted as a new measurement and ended the hold at once. A rescan of a counted
    /// turn reports it again only once its axis has moved more than 1°.
    @Test func aRescanOfTheSameTurnIsNotANewMeasurement() throws {
        let (fixes, _) = Self.raceFixes(Race(amplitude: 15, period: 300, veer: 30, noise: 6))
        let start = try #require(fixes.first)
        let up = Geo.destination(lat: start.latitude, lon: start.longitude, bearing: 0, distance: 3000)
        var tracker = WindwardMarkTracker(
            mark: WindwardMark(latitude: up.lat, longitude: up.lon, time: 0, fixes: 3, accuracy: 4))
        var engine = SessionEngine(sport: .sailing)
        engine.ingest(.event(SessionEvent(t: 0, type: .start)))
        var rounding: [WindMeasurement] = []
        for fix in fixes where fix.t <= 2600 {
            engine.ingest(.gps(fix))
            let sailing = engine.snapshot.sailing
            let measurements = sailing?.windMeasurements ?? []
            // No turn is ever reported twice within 1° of itself.
            for (i, a) in measurements.enumerated() {
                for b in measurements[(i + 1)...] where abs(a.t - b.t) < 5 {
                    #expect(
                        Self.axisOffset(a.axis, from: b.axis) > 1, "t \(fix.t): \(a) and \(b) are the same turn")
                }
            }
            rounding = measurements.filter { abs($0.t - 2504.644) < 0.01 }
            if fix.t == 2532 {
                #expect(rounding.count == 1, "the rounding is found before the setting")
                tracker.setWind(22.5, at: fix.t)
            }
            tracker.ingest(fix, sailing: sailing)
            if fix.t >= 2532, fix.t <= 2560 {
                #expect(tracker.holdEnded == nil, "t \(fix.t)")
            }
        }
        #expect(rounding.count == 1)
    }

    /// Runs `headings` (one a second, at 5 m/s, or 2.5 m/s at the `slow` seconds) through the
    /// live sailing engine and a tracker, setting the wind to 000° after the fix at `setAt`
    /// s, and returns the hold's end after each fix, by time.
    static func holdEnds(
        headings: [Double], slow: (Int) -> Bool, setAt: Double
    ) -> (ends: [Double: WindHoldEnd?], measurements: [Double: [WindMeasurement]]) {
        var engine = SailingTracker()
        var tracker = WindwardMarkTracker(
            mark: WindwardMark(latitude: 10.02, longitude: -30, time: 0, fixes: 3, accuracy: 4))
        var ends: [Double: WindHoldEnd?] = [:]
        var measurements: [Double: [WindMeasurement]] = [:]
        for (i, course) in headings.enumerated() {
            let (t, speed) = (Double(i), slow(i) ? 2.5 : 5)
            engine.ingest(t: t, speed: speed, course: course, courseAccuracy: 5)
            tracker.ingest(
                GPSFix(
                    t: t, latitude: 10, longitude: -30, horizontalAccuracy: 4, speed: speed, course: course,
                    courseAccuracy: 5),
                sailing: LiveSailing(
                    wind: engine.wind, tacks: engine.tacks, gybes: engine.gybes,
                    windMeasurements: engine.windMeasurements),
                now: t)
            if t == setAt { tracker.setWind(0, at: t) }
            ends[t] = tracker.holdEnded
            measurements[t] = engine.windMeasurements
        }
        return (ends, measurements)
    }

    /// Sol re-check of #306, 9d9bfd5, 1: with 000° set at 20 s, the 30 s scan revised a turn
    /// from 29.875° to 30.5° (and its time by 21 ms). The 1° filter dropped the revision as
    /// too small, and the laylines stayed up. A revision is weighed by status: the turn agreed
    /// at the tap and now disagrees.
    @Test func aRevisionAcrossTheToleranceEndsTheHoldHoweverSmall() {
        let headings =
            Array(repeating: 330.0, count: 14) + [0, 30, 60, 91, 91, 91, 86] + Array(repeating: 91, count: 20)
        let (ends, measurements) = Self.holdEnds(headings: headings, slow: { (14...16).contains($0) }, setAt: 20)
        #expect(measurements[20]?.map(\.axis) == [29.875], "the premise: found agreeing before the tap")
        #expect(ends[20] == .some(nil))
        #expect(measurements[30]?.contains { $0.axis == 30.5 } == true, "the revision is passed on")
        #expect(ends[30] == .shifted)
    }

    /// Sol re-check of #306, 760a756: with 000° set at 320 s on a turn measured at 29.875°,
    /// fixes stop at 329 s and resume after a GPS gap. The first scan after it revises the
    /// turn to 30.5°, but the revision kept the turn's first scan's date, so the same scan
    /// dropped it as more than 2 minutes old when the gap ended at 441 s: no shift, and the
    /// laylines stayed up. At 440 s it was kept and ended the hold. A revision is dated by
    /// the scan that made it, so both end the hold, and it stays passed on afterwards.
    @Test(arguments: [440.0, 441.0])
    func aRevisionAfterAGPSGapEndsTheHold(resumeAt: Double) {
        var engine = SailingTracker()
        var tracker = WindwardMarkTracker(
            mark: WindwardMark(latitude: 10.02, longitude: -30, time: 0, fixes: 3, accuracy: 4))
        var ends: [Double: WindHoldEnd?] = [:]
        var measurements: [Double: [WindMeasurement]] = [:]
        var laylines: [Double: LaylineStatus?] = [:]
        func feed(_ t: Double, _ course: Double, _ speed: Double) {
            engine.ingest(t: t, speed: speed, course: course, courseAccuracy: 5)
            tracker.ingest(
                GPSFix(
                    t: t, latitude: 10, longitude: -30, horizontalAccuracy: 4, speed: speed, course: course,
                    courseAccuracy: 5),
                sailing: LiveSailing(
                    wind: engine.wind, tacks: engine.tacks, gybes: engine.gybes,
                    windMeasurements: engine.windMeasurements),
                now: t)
            if t == 320 { tracker.setWind(0, at: t) }
            ends[t] = tracker.holdEnded
            measurements[t] = engine.windMeasurements
            laylines[t] = tracker.latest?.layline
        }
        for i in 0..<150 { feed(Double(i), 45, 5) }
        engine.breakRun()
        for i in 150..<300 { feed(Double(i), 330, 5) }
        let turn = Array(repeating: 330.0, count: 14) + [0, 30, 60, 91, 91, 91, 86] + Array(repeating: 91, count: 9)
        for (i, heading) in turn.enumerated() { feed(300 + Double(i), heading, (14...16).contains(i) ? 2.5 : 5) }
        for i in 0...10 { feed(resumeAt + Double(i), 330, 5) }

        #expect(measurements[320]?.map(\.axis) == [29.875], "the premise: found agreeing before the tap")
        #expect(ends[320] == .some(nil))
        #expect(ends[329] == .some(nil), "the premise: nothing has disagreed before the gap")
        #expect(measurements[resumeAt]?.map(\.axis) == [30.5], "the revision is passed on")
        #expect(ends[resumeAt] == .shifted)
        #expect(laylines[resumeAt] == .unavailable(.windShifted))
        #expect(measurements[resumeAt + 10]?.map(\.axis) == [30.5], "and stays passed on for its horizon")
        #expect(ends[resumeAt + 10] == .shifted)
    }

    /// Sol re-check of #306, 9d9bfd5, 2: two distinct turns, 10…17 s measuring 29.875° (before
    /// 000° was set at 20 s) and 17…24 s measuring 30.5°, shared an endpoint, so the second
    /// was taken for the first revised under 1° and dropped. Turns that only touch are
    /// different turns.
    @Test func turnsThatShareAnEndpointAreDifferentTurns() {
        let headings =
            Array(repeating: 329.75, count: 11) + [0, 40, 60, 80, 80, 80, 85, 95, 95, 85, 55, 25, 0]
            + Array(repeating: 339.75, count: 20)
        let (ends, measurements) = Self.holdEnds(
            headings: headings, slow: { $0 == 17 || (21...23).contains($0) }, setAt: 20)
        #expect(measurements[20]?.map(\.axis) == [29.875], "the premise: found agreeing before the tap")
        #expect(ends[20] == .some(nil))
        let both = measurements[30] ?? []
        #expect(both.map(\.axis) == [29.875, 30.5], "both turns are passed on")
        #expect(ends[30] == .shifted)
        if both.count == 2 {
            #expect(both[0].range.upperBound == both[1].range.lowerBound, "the premise: they touch")
            #expect(!both[0].isSameTurn(as: both[1]))
        }
    }

    /// Sol re-check of #306, 9d9bfd5: a turn's readings are the same turn only if their ranges
    /// overlap by more than an instant and start within half a second; otherwise they are
    /// different turns (which can only hide the laylines).
    @Test func aTurnIsTheSameOnlyByAClearOverlap() {
        let a = WindMeasurement(t: 12, axis: 29.875, range: 10...17)
        #expect(a.isSameTurn(as: WindMeasurement(t: 12.02, axis: 30.5, range: 10...17)))
        #expect(a.isSameTurn(as: WindMeasurement(t: 12.4, axis: 31, range: 10.5...18)))
        #expect(!a.isSameTurn(as: WindMeasurement(t: 20, axis: 30.5, range: 17...24)), "touching")
        #expect(!a.isSameTurn(as: WindMeasurement(t: 13, axis: 29.875, range: 11...17)), "starting 1 s later")
        #expect(!a.isSameTurn(as: WindMeasurement(t: 30, axis: 29.875, range: 25...32)), "apart")
        // Readings with no range match only themselves.
        let bare = WindMeasurement(t: 12, axis: 29.875)
        #expect(bare.isSameTurn(as: WindMeasurement(t: 12, axis: 29.875)))
        #expect(!bare.isSameTurn(as: WindMeasurement(t: 12, axis: 30)))
    }

    /// Sol re-check of #306, 9d9bfd5: a turn known at the tap as agreeing, revised in small
    /// steps, hides the laylines at the step that takes it past the tolerance, and not before;
    /// one known as disagreeing that still disagrees changes nothing, and one found
    /// disagreeing after the tap ends the hold.
    @Test func eachTurnIsJudgedByItsStatusAtTheTap() {
        func sailing(_ measurements: [WindMeasurement]) -> LiveSailing {
            LiveSailing(
                wind: WindEstimate(
                    fromDegrees: 0, axisConfidence: 0.9, axisUncertainty: 4, legCourses: [-45, 45], legAngle: 90,
                    side: .unresolved),
                tacks: 3, windMeasurements: measurements)
        }
        let rounding = WindMeasurement(t: 5, axis: 95, range: 2...9)
        func turn(_ axis: Double, _ dt: Double) -> WindMeasurement {
            WindMeasurement(t: 15 + dt, axis: axis, range: 12...19)
        }
        var tracker = WindwardMarkTracker(
            mark: WindwardMark(latitude: 10.02, longitude: -30, time: 0, fixes: 3, accuracy: 4))
        func fix(_ t: Double) -> GPSFix {
            GPSFix(t: t, latitude: 10, longitude: -30, horizontalAccuracy: 4, speed: 5, course: 330, courseAccuracy: 5)
        }
        tracker.ingest(fix(20), sailing: sailing([rounding, turn(29.0, 0)]), now: 20)
        tracker.setWind(0, at: 20)
        // The rounding rescanned with noise, and the turn revised by 0.3° a step.
        var t = 21.0
        for (axis, dt) in [(29.3, 0.01), (29.6, 0.02), (29.9, 0.03)] {
            let noisy = WindMeasurement(t: 5, axis: 95 + 1e-13, range: 2...9)
            tracker.ingest(fix(t), sailing: sailing([noisy, turn(axis, dt)]), now: t)
            #expect(tracker.holdEnded == nil, "\(axis)")
            t += 1
        }
        tracker.ingest(fix(t), sailing: sailing([rounding, turn(30.2, 0.04)]), now: t)
        #expect(tracker.holdEnded == .shifted)
        // Set again: the revised turn is known as disagreeing now; a new disagreeing one ends it.
        tracker.setWind(0, at: t)
        tracker.ingest(fix(t + 1), sailing: sailing([rounding, turn(30.4, 0.05)]), now: t + 1)
        #expect(tracker.holdEnded == nil)
        let another = WindMeasurement(t: 30, axis: 40, range: 27...33)
        tracker.ingest(fix(t + 2), sailing: sailing([rounding, turn(30.4, 0.05), another]), now: t + 2)
        #expect(tracker.holdEnded == .shifted)
    }

    /// Sol re-check of #306, ccdc976, 1: a turn from 315° through a short 40° leg was found
    /// at 357.5° (agreeing with a 000° setting made at 320 s); the fixes since, on toward
    /// 110°, revised it to 32.5° at the 330 s scan, but the engine dropped the revision as it
    /// overlapped the first, and the watch still showed "Inside". A revision is a measurement
    /// too: one 30° or more off ends the hold. The turns themselves keep the first reading.
    @Test func aRevisedTurnIsWeighedLikeANewOne() throws {
        let p = Geo.destination(lat: 10, lon: -30, bearing: 0, distance: 1800)
        var tracker = WindwardMarkTracker(
            mark: WindwardMark(latitude: p.lat, longitude: p.lon, time: 0, fixes: 3, accuracy: 4))
        var engine = SessionEngine(sport: .sailing)
        engine.ingest(.event(SessionEvent(t: 0, type: .start)))
        var t = 0.0
        var position = (lat: 10.0, lon: -30.0)
        func sail(_ course: Double, _ speed: Double) {
            let fix = GPSFix(
                t: t, latitude: position.lat, longitude: position.lon, horizontalAccuracy: 4, speed: speed,
                course: course, courseAccuracy: 5)
            engine.ingest(.gps(fix))
            tracker.ingest(fix, sailing: engine.snapshot.sailing, now: t)
            position = Geo.destination(lat: position.lat, lon: position.lon, bearing: course, distance: speed)
            t += 1
        }
        for _ in 0..<80 { sail(315, 5) }
        for j in 1...6 { sail(Double((315 + 13 * j) % 360), 2.5) }
        for _ in 0..<80 { sail(45, 5) }
        for j in 1...6 { sail(Double((405 - 13 * j) % 360), 2.5) }
        while t < 300 { sail(315, 5) }
        let courses: [Double] =
            Array(repeating: 315, count: 10) + [330, 345, 0, 15, 25, 25, 25, 40, 40, 22, 40, 22, 55, 82]
            + Array(repeating: 110, count: 8)
        var found: [WindMeasurement] = []
        for (i, course) in courses.enumerated() {
            sail(course, (10...16).contains(i) || (20...23).contains(i) ? 2.5 : 5)
            if i == 20 {
                // The premise: found at 357.5°, and the setting agrees.
                found = engine.snapshot.sailing?.windMeasurements ?? []
                tracker.setWind(0, at: 320)
                #expect(tracker.reading(at: t - 1, continuous: t - 1)?.layline == .inside)
            }
        }
        #expect(found.contains { $0.axis == 357.5 }, "\(found)")
        // The revision, 32.5°, reached the tracker and ended the hold.
        let measured = engine.snapshot.sailing?.windMeasurements ?? []
        #expect(measured.contains { $0.axis == 32.5 }, "\(measured)")
        #expect(tracker.holdEnded == .shifted)
        #expect(tracker.reading(at: t - 1, continuous: t - 1)?.layline == .unavailable(.windShifted))
    }

    /// The hold: `windHoldTime` after the setting, up to but not at its end, then ended until
    /// the user sets the wind again. Nothing measured extends it, and nothing found before the
    /// setting ends it.
    @Test func theWindHoldsForTheHoldTimeAfterTheSetting() throws {
        let hold = WindwardMarkTracker.Config().windHoldTime
        // Set before any fix: held from the first one.
        var tracker = Self.tracker()
        tracker.ingest(Self.fix(t: 0, bearingToMark: 10, distance: 600), sailing: Self.sailing(wind: 0))
        #expect(tracker.holdUntil == hold)
        // An agreeing tack changes nothing.
        let tack = Self.tack(from: 100, wind: 0, measured: 10)
        Self.feed(tack, into: &tracker)
        #expect(tracker.holdUntil == hold)
        tracker.ingest(Self.fix(t: hold - 0.5, bearingToMark: 10, distance: 600), sailing: Self.sailing(wind: 0))
        #expect(tracker.latest?.windFrom == 0)
        tracker.ingest(Self.fix(t: hold, bearingToMark: 10, distance: 600), sailing: Self.sailing(wind: 0))
        #expect(tracker.latest?.layline == .unavailable(.windExpired))
        #expect(tracker.holdEnded == .expired && tracker.holdUntil == nil)
        // Ended: an agreeing tack after it does not resume; only the user does.
        Self.feed(Self.tack(from: hold + 2, wind: 0), into: &tracker)
        #expect(tracker.latest?.layline == .unavailable(.windExpired))
        let resumed = hold + 20
        tracker.setWind(0, at: resumed)
        #expect(tracker.latest?.windFrom == 0)
        #expect(tracker.holdUntil == resumed + hold && tracker.holdEnded == nil)
        // A measurement already in the sailing state at the setting says nothing about it,
        // agreeing or not, however it is reported again.
        var before = Self.tracker()
        let old = WindMeasurement(t: 49, axis: 45)
        before.ingest(
            Self.fix(t: 49.5, bearingToMark: 10, distance: 600), sailing: Self.sailing(wind: 0, measured: old))
        #expect(before.holdEnded == .shifted)
        before.setWind(0, at: 50)
        before.ingest(Self.fix(t: 51, bearingToMark: 10, distance: 600), sailing: Self.sailing(wind: 0, measured: old))
        #expect(before.holdEnded == nil)
        #expect(before.holdUntil == 50 + hold)
        // One found after the setting counts however it is dated: it may have been made before
        // the tap, and a disagreeing one only hides the laylines early.
        before.ingest(
            Self.fix(t: 52, bearingToMark: 10, distance: 600),
            sailing: Self.sailing(wind: 0, measurements: [old, WindMeasurement(t: 48, axis: 50)]))
        #expect(before.holdEnded == .shifted)
        // At the mark, without a bearing, turns are still weighed.
        var atMark = Self.tracker()
        atMark.ingest(
            Self.fix(t: 0, bearingToMark: 10, distance: 10),
            sailing: Self.sailing(wind: 0, measured: WindMeasurement(t: 0, axis: 45)))
        #expect(atMark.holdEnded == .shifted)
    }

    /// Sol re-check of #306, ccdc976, 4: on a straight leg with no wind estimate, the hold
    /// ran out at 300 s but the watch said "The wind appears after a few tacks", though the
    /// user must set the wind again whatever the estimate does. Once the hold has ended, its
    /// reason comes before the estimate's gates; at the mark still says "At the mark".
    @Test func anEndedHoldsReasonComesBeforeTheEstimatesGates() throws {
        let hold = WindwardMarkTracker.Config().windHoldTime
        var tracker = WindwardMarkTracker(mark: Self.mark)
        tracker.setWind(0, at: 0)
        for t in [0.0, hold - 1] {
            tracker.ingest(Self.fix(t: t, bearingToMark: 0, distance: 600), sailing: LiveSailing(), now: t)
        }
        #expect(tracker.latest?.layline == .unavailable(.noWind), "the premise: no estimate")
        // At the deadline, before anything latches it, and after.
        #expect(tracker.reading(at: hold, continuous: hold)?.layline == .unavailable(.windExpired))
        tracker.ingest(Self.fix(t: hold, bearingToMark: 0, distance: 600), sailing: LiveSailing(), now: hold)
        #expect(tracker.holdEnded == .expired)
        #expect(tracker.latest?.layline == .unavailable(.windExpired))
        #expect(tracker.reading(at: hold, continuous: hold)?.layline == .unavailable(.windExpired))
        // Light air, low confidence and a downwind mark give way to it too; a shift says so.
        for sailing in [
            Self.sailing(wind: 0, lightAir: true), Self.sailing(wind: 0, confidence: 0.3, uncertainty: 30),
            Self.sailing(wind: 180),
        ] {
            tracker.ingest(Self.fix(t: (tracker.latest?.t ?? 0) + 1, bearingToMark: 0, distance: 600), sailing: sailing)
            #expect(tracker.latest?.layline == .unavailable(.windExpired))
        }
        var shifted = WindwardMarkTracker(mark: Self.mark)
        shifted.setWind(0, at: 0)
        shifted.ingest(
            Self.fix(t: 1, bearingToMark: 0, distance: 600),
            sailing: LiveSailing(windMeasurements: [WindMeasurement(t: 0.5, axis: 60)]), now: 1)
        #expect(shifted.latest?.layline == .unavailable(.windShifted))
        // At the mark the title stands.
        tracker.ingest(
            Self.fix(t: (tracker.latest?.t ?? 0) + 1, bearingToMark: 0, distance: 10), sailing: LiveSailing())
        #expect(tracker.reading(at: tracker.latest?.t ?? 0)?.layline == .unavailable(.atMark))
    }

    /// Sol re-check of #306 (cd49748), 2: set at 614 s, the hold ran out and the watch showed
    /// it; then a fix stamped before the deadline arrived after it, carrying a tack, and the
    /// laylines came back. The hold ends on the clock: nothing processed after it lifts it,
    /// however early its data.
    @Test func aLateFixDoesNotRestoreAnExpiredHold() throws {
        let hold = WindwardMarkTracker.Config().windHoldTime
        let until = 614 + hold
        var tracker = WindwardMarkTracker(mark: Self.mark)
        tracker.ingest(Self.fix(t: 600, bearingToMark: 10, distance: 600), sailing: Self.sailing(wind: 0))
        tracker.setWind(0, at: 614)
        for t in stride(from: 620.0, through: until - 34, by: 4) {
            tracker.ingest(Self.fix(t: t, bearingToMark: 10, distance: 600), sailing: Self.sailing(wind: 0))
        }
        #expect(tracker.holdUntil == until)
        // The watch's tick 1 s past the deadline: ended.
        tracker.advance(to: until + 1)
        #expect(tracker.holdEnded == .expired)
        #expect(tracker.latest?.layline == .unavailable(.windExpired))
        // Fixes stamped from 26 s before the deadline, with a tack, processed after it.
        let tack = Self.tack(from: until - 26, wind: 0)
        Self.feed(tack, into: &tracker, now: until + 1)
        #expect(tracker.holdEnded == .expired)
        #expect(tracker.latest?.layline == .unavailable(.windExpired))
        #expect(tracker.latest?.windFrom == nil)
        #expect(tracker.holdUntil == nil)
    }

    /// Sol re-check of #306 (3ad5eef), 3: the hold's end was checked only when a fix
    /// arrived, so a reading asked for after it still showed the laylines until the next
    /// fix. `reading(at:)` applies it by the clock, and `advance(to:)` latches it.
    @Test func theHoldEndsByTheClockNotAtTheNextFix() throws {
        let hold = WindwardMarkTracker.Config().windHoldTime
        var tracker = Self.tracker()
        tracker.ingest(Self.fix(t: 0, bearingToMark: 10, distance: 600), sailing: Self.sailing(wind: 0))
        Self.feed(Self.tack(from: 1, wind: 0), into: &tracker)
        let until = hold
        tracker.ingest(Self.fix(t: until - 1, bearingToMark: 10, distance: 600), sailing: Self.sailing(wind: 0))
        let held = try #require(tracker.reading(at: until - 0.01))
        #expect(held.layline == .inside && held.windFrom == 0)
        #expect(tracker.holdUntil == until)
        // No fix since, and the hold is over, from its end on.
        for t in [until, until + 1] {
            let after = try #require(tracker.reading(at: t))
            #expect(after.layline == .unavailable(.windExpired))
            #expect(after.windFrom == nil && after.tackAngle == nil && !after.tackAngleIsMeasured)
            #expect(after.distance == held.distance && after.bearing == held.bearing && after.vmc == held.vmc)
        }
        // And the clock latches it.
        tracker.advance(to: until + 0.5)
        #expect(tracker.holdEnded == .expired)
        #expect(tracker.latest?.layline == .unavailable(.windExpired))
    }

    /// Sol re-check of #306 (3ad5eef), 4: Set was dated to the last fix, so a setting made
    /// 29 s after it was already 29 s old. It is dated by the clock when the user set it.
    @Test func aSettingIsDatedByTheClock() throws {
        let hold = WindwardMarkTracker.Config().windHoldTime
        var tracker = WindwardMarkTracker(mark: Self.mark)
        tracker.ingest(Self.fix(t: 100, bearingToMark: 10, distance: 600), sailing: Self.sailing(wind: 0))
        tracker.setWind(0, at: 129)
        #expect(tracker.holdUntil == 129 + hold)
        tracker.ingest(Self.fix(t: 129 + hold - 0.5, bearingToMark: 10, distance: 600), sailing: Self.sailing(wind: 0))
        #expect(tracker.latest?.windFrom == 0)
        // Without a clock time, from the latest one seen.
        var undated = WindwardMarkTracker(mark: Self.mark)
        undated.ingest(Self.fix(t: 100, bearingToMark: 10, distance: 600), sailing: Self.sailing(wind: 0))
        undated.setWind(0)
        #expect(undated.holdUntil == 100 + hold)
    }

    @Test func tackAngleFromOwnTacksElseTheConservativeDefault() throws {
        // At 48° off the wind: past a 90° layline, inside the default 100° one.
        let fix = Self.fix(t: 0, bearingToMark: 48, distance: 600)
        var measured = Self.tracker()
        measured.ingest(fix, sailing: Self.sailing(wind: 0, tacks: 2))
        if case .reached(.port, _) = measured.latest?.layline {} else { Issue.record("expected the port layline") }

        for sailing in [
            Self.sailing(wind: 0, tacks: 1),  // not enough tacks
            Self.sailing(wind: 0, legAngle: 80, tacks: 4, legsAround: 180),  // the run's legs
        ] {
            var tracker = Self.tracker()
            tracker.ingest(fix, sailing: sailing)
            #expect(tracker.latest?.layline == .inside)
            #expect(tracker.latest?.tackAngle == WindwardMarkTracker.Config().defaultTackAngle)
            #expect(tracker.latest?.tackAngleIsMeasured == false)
        }
    }

    @Test func gatesMissingLightAndLowConfidenceWind() throws {
        let fix = Self.fix(t: 100, bearingToMark: 50, distance: 600)
        let cases: [(LiveSailing?, LaylineGate)] = [
            (nil, .noWind),
            (LiveSailing(), .noWind),
            // A tack measured, but no estimate.
            (LiveSailing(windMeasurements: [WindMeasurement(t: 99, axis: 0)]), .noWind),
            (Self.sailing(wind: 0, confidence: 0.5, lightAir: true), .lightAir),
            (Self.sailing(wind: 0, confidence: 0.55), .lowConfidence),
            (Self.sailing(wind: 0, uncertainty: 20), .lowConfidence),
        ]
        for (sailing, gate) in cases {
            var tracker = Self.tracker()
            tracker.ingest(Self.fix(t: 99, bearingToMark: 40, distance: 600), sailing: Self.sailing(wind: 0))
            tracker.ingest(fix, sailing: sailing)
            #expect(tracker.latest?.layline == .unavailable(gate))
            #expect(tracker.latest?.windFrom == nil)
            // Distance, bearing and VMG do not need the wind.
            #expect(tracker.latest?.bearing != nil)
            // A gate neither ends the hold nor lifts a latch.
            #expect(tracker.holdEnded == nil)
        }
        // Any confident estimate passes the gates, wherever its axis is (its legs are not the
        // beat's, so the default tack angle: the port layline at 50°).
        var far = Self.tracker()
        far.ingest(Self.fix(t: 100, bearingToMark: 60, distance: 600), sailing: Self.sailing(wind: 135))
        if case .reached(.port, _) = far.latest?.layline {} else { Issue.record("expected the port layline") }
        #expect(far.latest?.windFrom == 0)
    }

    // MARK: Cue

    /// Feeds bearings (one a second) at `distance` m with wind 000° and returns the cues.
    static func cues(
        _ bearings: [Double], distance: Double = 600, wind: (Int) -> Double = { _ in 0 }, start: Double = 0,
        into tracker: inout WindwardMarkTracker
    ) -> [LaylineCue] {
        bearings.enumerated().compactMap { index, bearing in
            tracker.ingest(
                Self.fix(t: start + Double(index), bearingToMark: bearing, distance: distance, course: 315),
                sailing: Self.sailing(wind: wind(index))
            ).cue
        }
    }

    @Test func reachingALaylineCuesOnceOnEitherTack() throws {
        // Starboard tack toward the port layline: the mark's bearing grows past 45°.
        var tracker = Self.tracker()
        let port = Self.cues(Array(stride(from: 30.5, through: 60, by: 1)), into: &tracker)
        #expect(port.map(\.side) == [.port])
        #expect(port.first?.t == 15)
        #expect(abs((port.first?.distance ?? 0) - 600) < 0.5)
        // Port tack toward the starboard layline.
        var other = Self.tracker()
        let starboard = Self.cues(Array(stride(from: -30.5, through: -60, by: -1)), into: &other)
        #expect(starboard.map(\.side) == [.starboard])
    }

    @Test func tackingNearTheLaylineDoesNotSpam() throws {
        var tracker = Self.tracker()
        // In, then GPS noise and tacks right at the layline: 44°/46° for a minute.
        let jitter = [30.0, 40, 44] + (0..<60).map { $0 % 2 == 0 ? 46.0 : 44.0 }
        #expect(Self.cues(jitter, into: &tracker).count == 1)
        // Back inside by only 3°: not re-armed.
        #expect(Self.cues([42, 42, 46], start: 63, into: &tracker).isEmpty)
        // Back inside by 5°+ and 30 s after the last cue: re-armed.
        #expect(Self.cues([39, 39, 46], start: 66, into: &tracker).map(\.side) == [.port])
        // Re-armed but within 30 s of that cue: dropped.
        #expect(Self.cues([39, 46], start: 69, into: &tracker).isEmpty)
        #expect(tracker.latest?.windFrom == 0, "the wind stayed continuous throughout")
    }

    @Test func nearTheMarkTheRearmMarginWidens() {
        var tracker = Self.tracker()
        // 60 m out, 15 m across is 14°: 8° inside does not re-arm, 15° does.
        #expect(Self.cues([20, 46], distance: 60, into: &tracker).count == 1)
        // Outside until 30 s after that cue, the wind seen every second.
        #expect(Self.cues([37] + Array(repeating: 46, count: 37), distance: 60, start: 2, into: &tracker).isEmpty)
        #expect(Self.cues([30, 46], distance: 60, start: 40, into: &tracker).count == 1)
    }

    @Test func aLaylineFirstSeenFromOutsideOrAfterAGateIsQuiet() {
        // Already past it when the mark is pinged or the wind first appears.
        var tracker = Self.tracker()
        #expect(Self.cues([50, 52, 55], into: &tracker).isEmpty)
        // Crossed while the wind was missing: no cue when it returns.
        var gated = Self.tracker()
        gated.ingest(Self.fix(t: 0, bearingToMark: 30, distance: 600), sailing: Self.sailing(wind: 0))
        gated.ingest(Self.fix(t: 1, bearingToMark: 40, distance: 600), sailing: nil)
        let cue = gated.ingest(Self.fix(t: 2, bearingToMark: 50, distance: 600), sailing: Self.sailing(wind: 0)).cue
        #expect(cue == nil)
    }

    /// The estimate moving never moves the laylines; the user setting the wind does, and
    /// silently: a new setting is no crossing.
    @Test func onlyTheUsersWindMovesTheLaylines() throws {
        // The estimate backing 1° a second with the mark at a fixed 30.5°.
        var tracker = Self.tracker()
        let drift = Self.cues(Array(repeating: 30.5, count: 25), wind: { -Double($0) }, into: &tracker)
        #expect(drift.isEmpty)
        #expect(tracker.latest?.windFrom == 0)
        #expect(tracker.latest?.layline == .inside)
        // The user says 345°: the port layline (45° off it) is reached, without a cue.
        tracker.setWind(345, at: 24.5)
        if case .reached(.port, let beyond) = tracker.latest?.layline {
            #expect(abs(beyond - 0.5) < 0.01)
        } else {
            Issue.record("expected the port layline")
        }
        #expect(Self.cues([30.5, 30.5], start: 25, into: &tracker).isEmpty)
        // Back inside and out again cues as usual.
        #expect(Self.cues([20, 20, 35], start: 27, into: &tracker).map(\.side) == [.port])
        #expect(tracker.latest?.windFrom == 345)
    }

    /// Sol re-check of #306 (686fbab), 1: a run gybing at 135°/225° in a 000° wind gives a
    /// confident estimate of 180° (its legs taken as upwind), and a boat approaching its mark
    /// from above then took 180° as the wind. The engine's own estimate, here; with the
    /// user's 000° the mark is downwind and nothing cues, while 180° would have cued.
    @Test func aGybingRunApproachingTheMarkFromAboveNeverCues() throws {
        let run = SyntheticCourse.beat(windFrom: 0, legs: [150, 150, 150, 150, 400], halfAngle: 135, gybing: true)
        // The mark 500 m south of where the last leg starts: the boat runs down past it.
        let start = try #require(run.fixes.first { $0.t == 4 * (150 + 6) })
        let point = Geo.destination(lat: start.latitude, lon: start.longitude, bearing: 180, distance: 500)
        let mark = WindwardMark(latitude: point.lat, longitude: point.lon, time: 0, fixes: 3, accuracy: 4)
        var engine = SessionEngine(sport: .sailing)
        engine.ingest(.event(SessionEvent(t: 0, type: .start)))
        var right = WindwardMarkTracker(mark: mark)
        var wrong = WindwardMarkTracker(mark: mark)
        var cues: (right: [LaylineCue], wrong: [LaylineCue]) = ([], [])
        var downwind = 0
        for fix in run.fixes {
            engine.ingest(.gps(fix))
            let sailing = engine.snapshot.sailing
            // Set at the last leg's start (once there is an estimate), as the user would after a ping.
            if right.windSetting == nil, fix.t >= start.t, Self.isConfident(sailing) {
                right.setWind(0)
                wrong.setWind(180)
            }
            if let cue = right.ingest(fix, sailing: sailing).cue { cues.right.append(cue) }
            if let cue = wrong.ingest(fix, sailing: sailing).cue { cues.wrong.append(cue) }
            if right.latest?.layline == .unavailable(.markDownwind) { downwind += 1 }
            if let wind = right.latest?.windFrom { #expect(abs(GPSFilter.signedDifference(from: 0, to: wind)) <= 15) }
        }
        // The premise: a confident estimate from the run's end.
        let estimate = try #require(engine.snapshot.sailing?.wind)
        #expect(abs(GPSFilter.signedDifference(from: 180, to: estimate.fromDegrees)) <= 15)
        #expect(estimate.axisConfidence >= WindwardMarkTracker.Config().minimumConfidence)
        #expect(cues.right.isEmpty)
        #expect(downwind > 100)
        #expect(!cues.wrong.isEmpty, "the run does cross a layline of the wrong wind")
    }

    /// Sol re-check of #306 (686fbab), 2: three minutes stopped while the wind turns to 120°.
    /// Every fix used to renew the side from an estimate that had taken in nothing since the
    /// boat stopped. Stopped, nothing measures the wind, and the hold runs out.
    @Test func aStopLongerThanTheHoldHidesTheLaylines() throws {
        let beat = SyntheticCourse.beat(windFrom: 0, legs: [150, 150, 150, 150])
        let last = try #require(beat.fixes.last)
        // The mark 400 m upwind of where the boat stops.
        let point = Geo.destination(lat: last.latitude, lon: last.longitude, bearing: 20, distance: 400)
        var tracker = WindwardMarkTracker(
            mark: WindwardMark(latitude: point.lat, longitude: point.lon, time: 0, fixes: 3, accuracy: 4))
        var engine = SessionEngine(sport: .sailing)
        engine.ingest(.event(SessionEvent(t: 0, type: .start)))
        for fix in beat.fixes {
            engine.ingest(.gps(fix))
            // Set 200 s before the stop (once there is an estimate), as the user would after a ping.
            if tracker.windSetting == nil, fix.t >= last.t - 200, Self.isConfident(engine.snapshot.sailing) {
                tracker.setWind(0)
            }
            tracker.ingest(fix, sailing: engine.snapshot.sailing)
        }
        #expect(tracker.latest?.layline == .inside)
        let stopped = last.t
        let heldUntil = try #require(tracker.holdUntil)
        #expect(heldUntil > stopped && heldUntil < stopped + 180, "the premise: the hold runs out while stopped")
        for step in 1...180 {
            let fix = GPSFix(
                t: stopped + Double(step), latitude: last.latitude, longitude: last.longitude, horizontalAccuracy: 5,
                speed: 0.1, course: nil)
            engine.ingest(.gps(fix))
            let cue = tracker.ingest(fix, sailing: engine.snapshot.sailing).cue
            #expect(cue == nil)
            let measured = engine.snapshot.sailing?.windMeasurements ?? []
            #expect(measured.allSatisfy { $0.t <= stopped }, "no tack measured while stopped")
            if fix.t >= heldUntil {
                #expect(tracker.latest?.layline == .unavailable(.windExpired), "\(step) s stopped")
                #expect(tracker.latest?.windFrom == nil)
            } else {
                #expect(tracker.latest?.windFrom == 0, "\(step) s stopped")
            }
        }
        #expect(engine.snapshot.sailing?.wind != nil, "the estimate itself is still there")
    }

    /// Sol re-check of #306 (219ff48), 2: three minutes stopped while the wind shifts from
    /// 000° to 120°, then the boat sails off at 075° (close-hauled in the new wind). The first
    /// moving fix renewed the evidence time while the estimate still said 000°, and a
    /// starboard cue sounded for a mark that is now downwind. The hold ran out while stopped,
    /// so nothing the boat does afterwards shows the laylines until the user sets the wind.
    @Test func aSingleFixAfterAStopDoesNotRenewTheWind() throws {
        let beat = SyntheticCourse.beat(windFrom: 0, legs: [150, 150, 150, 150])
        let last = try #require(beat.fixes.last)
        // The mark 150 m off at 330°: inside the old wind's laylines, downwind in the new one.
        let point = Geo.destination(lat: last.latitude, lon: last.longitude, bearing: 330, distance: 150)
        var tracker = WindwardMarkTracker(
            mark: WindwardMark(latitude: point.lat, longitude: point.lon, time: 0, fixes: 3, accuracy: 4))
        var engine = SessionEngine(sport: .sailing)
        engine.ingest(.event(SessionEvent(t: 0, type: .start)))
        for fix in beat.fixes {
            engine.ingest(.gps(fix))
            // Set 200 s before the stop (once there is an estimate), as the user would after a ping.
            if tracker.windSetting == nil, fix.t >= last.t - 200, Self.isConfident(engine.snapshot.sailing) {
                tracker.setWind(0)
            }
            tracker.ingest(fix, sailing: engine.snapshot.sailing)
        }
        let stopped = last.t
        for step in 1...180 {
            let fix = GPSFix(
                t: stopped + Double(step), latitude: last.latitude, longitude: last.longitude, horizontalAccuracy: 5,
                speed: 0.1, course: nil)
            engine.ingest(.gps(fix))
            tracker.ingest(fix, sailing: engine.snapshot.sailing)
        }
        #expect(tracker.latest?.layline == .unavailable(.windExpired))
        // Off again in a 120° wind, from where the boat stopped.
        let resumed = stopped + 181
        let away = SyntheticCourse.beat(windFrom: 120, legs: [60, 60, 60, 60, 60, 60])
        var cues: [LaylineCue] = []
        for fix in away.fixes {
            let moved = GPSFix(
                t: resumed + fix.t, latitude: fix.latitude - 10 + last.latitude,
                longitude: fix.longitude + 30 + last.longitude, horizontalAccuracy: 5, speed: fix.speed,
                course: fix.course)
            engine.ingest(.gps(moved))
            if let cue = tracker.ingest(moved, sailing: engine.snapshot.sailing).cue { cues.append(cue) }
            #expect(tracker.latest?.windFrom == nil, "t \(moved.t): a wind shown after the stop")
        }
        #expect(cues.isEmpty, "\(cues)")
        #expect(tracker.latest?.layline == .unavailable(.windExpired))
        #expect(tracker.suggestedWind(sailing: engine.snapshot.sailing) == nil)
    }

    /// Sol re-check of #306 (3ad5eef), 2: after a beat in a 000° wind, 240 s on 225° at 5 m/s
    /// while the wind veers steadily to 120°. Every steady-course fix renewed the evidence,
    /// the axis stayed at 000°, and the laylines showed "inside" for a mark at 012.4°, which
    /// by then is downwind. Only tacks and gybes measure the wind; a straight leg holds it no
    /// longer than `windHoldTime` after the last one.
    @Test func aStraightLegDoesNotKeepAnOldWind() throws {
        let hold = WindwardMarkTracker.Config().windHoldTime
        let beat = SyntheticCourse.beat(windFrom: 0, legs: [150, 150, 150, 150])
        let last = try #require(beat.fixes.last)
        // The leg, and the mark 400 m off at 012.4° from where it ends.
        var leg: [GPSFix] = []
        var position = (lat: last.latitude, lon: last.longitude)
        for step in 1...240 {
            leg.append(
                GPSFix(
                    t: last.t + Double(step), latitude: position.lat, longitude: position.lon, horizontalAccuracy: 5,
                    speed: 5, course: 225))
            position = Geo.destination(lat: position.lat, lon: position.lon, bearing: 225, distance: 5)
        }
        let end = try #require(leg.last)
        let point = Geo.destination(lat: end.latitude, lon: end.longitude, bearing: 12.4, distance: 400)
        var tracker = WindwardMarkTracker(
            mark: WindwardMark(latitude: point.lat, longitude: point.lon, time: 0, fixes: 3, accuracy: 4))
        var engine = SessionEngine(sport: .sailing)
        engine.ingest(.event(SessionEvent(t: 0, type: .start)))
        var measuredLast: Double?
        var setAt: Double?
        for fix in beat.fixes {
            engine.ingest(.gps(fix))
            // Set 200 s before the leg (once there is an estimate), as the user would after a ping.
            if tracker.windSetting == nil, fix.t >= last.t - 200, Self.isConfident(engine.snapshot.sailing) {
                tracker.setWind(0)
                setAt = fix.t
            }
            tracker.ingest(fix, sailing: engine.snapshot.sailing)
            measuredLast = engine.snapshot.sailing?.windMeasurements.last?.t ?? measuredLast
        }
        let lastTack = try #require(measuredLast)
        var shown = 0
        for fix in leg {
            engine.ingest(.gps(fix))
            tracker.ingest(fix, sailing: engine.snapshot.sailing)
            #expect(
                (engine.snapshot.sailing?.windMeasurements ?? []).allSatisfy { $0.t <= lastTack },
                "a straight leg measures nothing")
            // The true wind, veering from 000° to 120° over the leg.
            let wind = 120 * (fix.t - last.t) / 240
            guard let reading = tracker.reading(at: fix.t), reading.windFrom != nil else { continue }
            shown += 1
            #expect(fix.t < (setAt ?? 0) + hold, "t \(fix.t): shown past the hold")
            if abs(
                GPSFilter.signedDifference(
                    from: wind,
                    to: Geo.bearing(
                        lat1: fix.latitude, lon1: fix.longitude, lat2: point.lat, lon2: point.lon))) > 90
            {
                #expect(reading.layline == .unavailable(.markDownwind), "t \(fix.t): the mark is downwind")
            }
        }
        #expect(shown > 0, "the premise: shown at the start of the leg")
        #expect(tracker.reading(at: end.t)?.layline == .unavailable(.windExpired))
        #expect(tracker.reading(at: end.t)?.windFrom == nil)
    }

    /// Sol re-check of #306 (219ff48), 3: with 000° set, the wind turned through 90° to 125°.
    /// The first tack in it measures 090°, which ends the hold at once (Sol re-check of
    /// cd49748: no rounding exemption), and the laylines stay hidden until the user sets the
    /// wind again, whatever the boat or the estimate does.
    @Test func aWindThatTurnedThroughNinetyDegreesStaysHidden() throws {
        var tracker = Self.tracker()
        var t = 0.0
        var cues: [LaylineCue] = []
        func feed(_ axis: Double, _ bearings: [Double], tack: Bool = true) {
            for bearing in bearings {
                t += 1
                let measured = tack ? WindMeasurement(t: t - 0.5, axis: axis) : nil
                if let cue = tracker.ingest(
                    Self.fix(t: t, bearingToMark: bearing, distance: 600),
                    sailing: Self.sailing(wind: axis, measured: measured)
                ).cue {
                    cues.append(cue)
                }
            }
        }
        feed(90, [335, 335])
        #expect(tracker.holdEnded == .shifted)
        feed(100, [335, 335])
        feed(125, Array(stride(from: 335.0, through: 357, by: 1)))
        #expect(cues.isEmpty, "\(cues)")
        #expect(tracker.latest?.layline == .unavailable(.windShifted))
        #expect(tracker.latest?.windFrom == nil)
        #expect(tracker.holdEnded == .shifted)
        #expect(tracker.suggestedWind(sailing: Self.sailing(wind: 125)) == nil)
        // A new mark, or clearing it, keeps the latch; the user saying 120° clears it.
        tracker.set(Self.mark)
        tracker.clear()
        tracker.set(Self.mark)
        feed(125, [340])
        #expect(tracker.latest?.layline == .unavailable(.windShifted))
        tracker.setWind(120, at: t + 0.5)
        #expect(tracker.holdEnded == nil)
        feed(125, [130])
        #expect(tracker.latest?.windFrom == 120)
        #expect(tracker.suggestedWind(sailing: Self.sailing(wind: 125)) == 125)
    }

    /// Sol re-check of #306 (a59f974), 1: with 000° set, the estimate is 000°, then after
    /// 90 s without a fix a fresh one says 150°. Its nearer end, 330°, was taken as the wind,
    /// and a port cue sounded as the mark's bearing passed 015°. The estimate no longer places
    /// the laylines, and a gap is only time: within the hold they stay on the setting, and a
    /// gap past it hides them.
    @Test func aGapIsHeldOnlyForTheHoldTime() throws {
        let hold = WindwardMarkTracker.Config().windHoldTime
        var tracker = Self.tracker()
        var cues: [LaylineCue] = []
        for t in 0...5 {
            tracker.ingest(Self.fix(t: Double(t), bearingToMark: 350, distance: 600), sailing: Self.sailing(wind: 0))
        }
        for (index, bearing) in stride(from: 350.0, through: 390, by: 2).enumerated() {
            if let cue = tracker.ingest(
                Self.fix(t: 95 + Double(index), bearingToMark: bearing, distance: 600),
                sailing: Self.sailing(wind: 150)
            ).cue {
                cues.append(cue)
            }
            #expect(tracker.latest?.windFrom == 0, "bearing \(bearing)")
        }
        #expect(cues.isEmpty, "\(cues)")
        // Then GPS lost until past the hold.
        tracker.ingest(Self.fix(t: hold + 1, bearingToMark: 30, distance: 600), sailing: Self.sailing(wind: 0))
        #expect(tracker.latest?.layline == .unavailable(.windExpired))
        #expect(tracker.suggestedWind(sailing: Self.sailing(wind: 150)) == nil)
    }

    /// Sol re-check of #306 (a59f974), 2: a beat in a 000° wind, then 70 s stopped while the
    /// wind reverses to 180°, then off northward gybing on 045°/315° legs. The gybing legs
    /// agreed with the old estimate, renewed its evidence at 113 s, and the laylines came
    /// back for 359.9°, a wind 180° wrong. The hold ran out during the stop, and no maneuver
    /// after it lifts that: only the user setting the wind does. (A gybe in a reversed wind
    /// agrees with the setting's axis, so a reversal within the hold would go unseen: the
    /// hold assumes no wind turns that far that fast.)
    @Test func noManeuverAfterAStopRestoresTheLaylines() throws {
        let beat = SyntheticCourse.beat(windFrom: 0, legs: [150, 150, 150, 150])
        let last = try #require(beat.fixes.last)
        let point = Geo.destination(lat: last.latitude, lon: last.longitude, bearing: 0, distance: 600)
        var tracker = WindwardMarkTracker(
            mark: WindwardMark(latitude: point.lat, longitude: point.lon, time: 0, fixes: 3, accuracy: 4))
        var engine = SessionEngine(sport: .sailing)
        engine.ingest(.event(SessionEvent(t: 0, type: .start)))
        for fix in beat.fixes {
            engine.ingest(.gps(fix))
            // Set so the hold ends 35 s into the stop (once there is an estimate).
            if tracker.windSetting == nil, fix.t >= last.t + 35 - WindwardMarkTracker.Config().windHoldTime,
                Self.isConfident(engine.snapshot.sailing)
            {
                tracker.setWind(0)
            }
            tracker.ingest(fix, sailing: engine.snapshot.sailing)
        }
        #expect(tracker.latest?.windFrom != nil, "shown before the stop")
        let stopped = last.t
        #expect((tracker.holdUntil ?? 0) < stopped + 70, "the premise: the hold runs out while stopped")
        for step in 1...70 {
            let fix = GPSFix(
                t: stopped + Double(step), latitude: last.latitude, longitude: last.longitude, horizontalAccuracy: 5,
                speed: 0.1, course: nil)
            engine.ingest(.gps(fix))
            tracker.ingest(fix, sailing: engine.snapshot.sailing)
        }
        #expect(tracker.latest?.layline == .unavailable(.windExpired))
        // Off northward, gybing in the reversed wind.
        let resumed = stopped + 71
        let away = SyntheticCourse.beat(windFrom: 180, legs: [60, 60, 60, 60, 60], halfAngle: 135, gybing: true)
        var cues: [LaylineCue] = []
        var renewed = false
        for fix in away.fixes {
            let moved = GPSFix(
                t: resumed + fix.t, latitude: fix.latitude - 10 + last.latitude,
                longitude: fix.longitude + 30 + last.longitude, horizontalAccuracy: 5, speed: fix.speed,
                course: fix.course)
            engine.ingest(.gps(moved))
            let sailing = engine.snapshot.sailing
            if Self.isConfident(sailing) { renewed = true }
            if let cue = tracker.ingest(moved, sailing: sailing).cue { cues.append(cue) }
            if let wind = tracker.latest?.windFrom {
                #expect(
                    abs(GPSFilter.signedDifference(from: 180, to: wind)) < 90,
                    "t \(moved.t - resumed) after the stop: wind \(wind) shown, the wind is from 180°")
            }
        }
        #expect(renewed, "the premise: the gybing legs give a usable estimate again")
        #expect(cues.isEmpty, "\(cues)")
        #expect(tracker.latest?.layline == .unavailable(.windExpired))
        #expect(tracker.suggestedWind(sailing: engine.snapshot.sailing) == nil)
    }

    /// Sol re-check of #306 (a59f974), 3: Clear Wind left the last layline in the latest
    /// reading, readable for `freshFor` (until the next fix). Setting or clearing the wind
    /// redoes the latest reading's layline at once; distance, bearing and VMG stay.
    @Test func settingOrClearingTheWindRedoesTheLatestReadingAtOnce() throws {
        var tracker = Self.tracker()
        for t in 0...3 {
            tracker.ingest(
                Self.fix(t: Double(t), bearingToMark: 50, distance: 600, course: 50), sailing: Self.sailing(wind: 0))
        }
        let before = try #require(tracker.reading(at: 3))
        #expect(before.windFrom == 0)
        if case .reached(.port, _) = before.layline {} else { Issue.record("expected the port layline") }
        tracker.setWind(nil)
        let cleared = try #require(tracker.reading(at: 4))
        #expect(cleared.layline == .unavailable(.windNotSet))
        #expect(cleared.windFrom == nil && cleared.tackAngle == nil && !cleared.tackAngleIsMeasured)
        #expect(cleared.distance == before.distance && cleared.bearing == before.bearing)
        #expect(cleared.vmc == before.vmc && cleared.timeToMark == before.timeToMark && cleared.t == before.t)
        // Set again, to 220° (the mark downwind), then 010°: at once.
        tracker.setWind(220)
        #expect(tracker.reading(at: 4)?.layline == .unavailable(.markDownwind))
        tracker.setWind(10)
        #expect(tracker.reading(at: 4)?.windFrom == 10)
        // Setting the wind lifts a latch at once too.
        let past = 4 + WindwardMarkTracker.Config().windHoldTime
        tracker.ingest(Self.fix(t: past, bearingToMark: 50, distance: 600, course: 50), sailing: Self.sailing(wind: 0))
        #expect(tracker.latest?.layline == .unavailable(.windExpired))
        tracker.setWind(0, at: past + 0.5)
        #expect(tracker.reading(at: past + 1)?.windFrom == 0)
    }

    /// Property (Sol re-checks of #306, through 1eee61e): the laylines last a fixed
    /// `windHoldTime` from the tap that set the wind, on a clock that counts sleep, and the
    /// session's wind check can only hide them early. They never show at or past the tap's
    /// continuous time plus the hold (exactly: the deadline is never moved), nor once a
    /// measurement `windSettingTolerance` or more off the setting has reached the tracker (one
    /// not already in the sailing state at the tap) until the next setting; and no cue sounds
    /// without them.
    ///
    /// The world tries to stretch the hold. The device sleeps now and then (0.1 to 120 s), so
    /// the continuous clock runs ahead of session time. Every call reads the continuous clock
    /// first and then sometimes stalls (up to 30 s, sometimes with a sleep in it) before it
    /// runs, so the tracker gets a stale time: a fix processed after the deadline with a time
    /// from before it. A Set is dated by its read, which is the tap's true moment here. The
    /// wall clock steps either way now and then (up to 60 s), and the fixes and the turns
    /// they carry are stamped by it, so fixes arrive out of order and turns are dated early or
    /// late. Turns come every 20 s to 6 min and are found 0 to 15 s after: tacks and gybes
    /// across the true wind (within ±5°), fake tacks (a lone sweep, or a bear-away on one
    /// side, whose measurement agrees with the setting), and bear-aways and roundings that
    /// measure anything. While held, the true wind drifts, and now and then jumps 30° to 90°;
    /// past the hold it does anything. The user sets the wind within 22.5° of the truth, more
    /// often once the laylines are hidden, sometimes to nothing; some taps come just after a
    /// turn the session has not found yet. The estimate gates the laylines only: confident
    /// ones point anywhere, and some are light-air, low-confidence or missing. GPS drops out
    /// for 20 s to 6 min, and the mark is anywhere and sometimes pinged again.
    @Test func laylinesNeverOutlastTheHoldOrADisagreement() throws {
        struct SplitMix: RandomNumberGenerator {
            var state: UInt64
            mutating func next() -> UInt64 {
                state &+= 0x9E37_79B9_7F4A_7C15
                var z = state
                z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
                z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
                return z ^ (z >> 31)
            }
        }
        var rng = SplitMix(state: 1_306)
        func chance(_ p: Double) -> Bool { Double.random(in: 0..<1, using: &rng) < p }
        func uniform(_ range: ClosedRange<Double>) -> Double { Double.random(in: range, using: &rng) }
        let config = WindwardMarkTracker.Config()
        let hold = config.windHoldTime
        var counts = (
            probes: 0, shown: 0, shownInTheLastSecond: 0, cues: 0, sets: 0, expired: 0, disagreed: 0,
            hiddenByDisagreement: 0, tacks: 0, fakeTacks: 0, agreeingAfterSet: 0, others: 0, jumps: 0,
            madeBeforeTheTap: 0, sleeps: 0, stalls: 0, staleAfterTheDeadline: 0, clockSteps: 0, backwardSteps: 0,
            outOfOrder: 0, gaps: 0
        )
        enum Turn: CaseIterable { case tack, fake, other }
        trials: for trial in 0..<200 {
            var wind = uniform(0...360)
            var tracker = WindwardMarkTracker(mark: Self.mark)
            // Session time, the sleep so far (continuous time = t + slept), and the wall clock's
            // offset that stamps fixes and turns.
            var t = 0.0
            var slept = 0.0
            var stamp = 0.0
            // The latest setting: its tap on the continuous clock (nil without a wind), the
            // measurements the tracker had then, and whether one off it has reached it since.
            var setting: Double?
            var tap: Double?
            var snapshot: Set<WindMeasurement> = []
            var disagreed = false
            // What the tracker saw on its latest accepted fix.
            var delivered: [WindMeasurement] = []
            var lastStamp = -Double.infinity
            var pending: [(found: Double, measurement: WindMeasurement, made: Double)] = []
            var nextTurn = uniform(20...360)
            var stopped = false
            var quality = 0
            var bearing = wind + uniform(-50...50)
            var distance = uniform(300...800)
            // Reads the continuous clock for a call, then now and then stalls before the call
            // runs: the tracker gets the time read, the world goes on.
            func read() -> Double {
                let now = t + slept
                if chance(0.01) {
                    counts.stalls += 1
                    t += chance(0.5) ? uniform(0.001...1) : uniform(1...30)
                    if chance(0.1) {
                        slept += uniform(0.1...60)
                        counts.sleeps += 1
                    }
                    if let tap, now < tap + hold, t + slept >= tap + hold { counts.staleAfterTheDeadline += 1 }
                }
                return now
            }
            func held(_ continuous: Double) -> Bool { tap.map { continuous < $0 + hold } ?? false }
            func setWind() {
                let now = read()
                setting = chance(0.05) ? nil : wind + uniform(-22.5...22.5)
                tracker.setWind(setting, at: now)
                tap = setting == nil ? nil : now
                snapshot = Set(delivered)
                disagreed = false
                counts.sets += 1
                if pending.contains(where: { $0.made < now && $0.found > t }) { counts.madeBeforeTheTap += 1 }
            }
            if chance(0.9) { setWind() }
            for _ in 0..<1500 {
                var dt = 1.0
                if t > 0, chance(0.004) {
                    dt = uniform(20...360)
                    counts.gaps += 1
                }
                let start = t + slept
                t += dt
                // The wind: drifting while held, now and then jumping; anything once free.
                let span = t + slept - start
                if held(t + slept) {
                    wind += uniform(-0.05...0.05) * span
                    if chance(0.002) {
                        wind += uniform(30...90) * (chance(0.5) ? 1 : -1)
                        counts.jumps += 1
                    }
                } else if chance(0.05) {
                    wind += chance(0.3) ? uniform(0...360) : uniform(-20...20)
                }
                // The device sleeps, between fixes.
                if chance(0.004) {
                    slept += chance(0.5) ? uniform(0.1...1) : uniform(1...120)
                    counts.sleeps += 1
                }
                // The wall clock steps.
                if chance(0.003) {
                    let step = uniform(-60...60)
                    stamp += step
                    counts.clockSteps += 1
                    if step < 0 { counts.backwardSteps += 1 }
                }
                if chance(0.01) { stopped.toggle() }
                // A turn, found 0–15 s later.
                if !stopped, dt == 1, t >= nextTurn {
                    let made = t + slept
                    let at = t + stamp - 3
                    let found = t + uniform(0...15)
                    let axis: Double
                    switch Turn.allCases.randomElement(using: &rng) ?? .tack {
                    case .tack:
                        axis = wind + uniform(-5...5) + (chance(0.3) ? 180 : 0)
                        counts.tacks += 1
                    case .fake:
                        axis = (setting ?? wind) + uniform(-15...15) + (chance(0.3) ? 180 : 0)
                        counts.fakeTacks += 1
                    case .other:
                        axis = wind + uniform(30...150) * (chance(0.5) ? 1 : -1)
                        counts.others += 1
                    }
                    pending.append((found, WindMeasurement(t: at, axis: GPSFilter.normalize(axis)), made))
                    nextTurn = t + 6 + uniform(20...360)
                }
                pending.removeAll { t - $0.found > LiveSailing.measurementHorizon }
                // The user sets the wind (more often once the laylines are hidden), at a tap.
                if chance(tracker.holdEnded != nil || tap == nil ? 0.02 : 0.003) { setWind() }
                let measured = pending.filter { $0.found <= t }.map(\.measurement).sorted { $0.t < $1.t }
                if chance(0.05) { quality = [0, 0, 0, 0, 1, 2, 3, 4].randomElement(using: &rng) ?? 0 }
                let estimate = uniform(0...360)
                let sailing: LiveSailing? =
                    switch quality {
                    case 0: Self.sailing(wind: estimate, measurements: measured)
                    case 1: Self.sailing(wind: estimate, lightAir: true, measurements: measured)
                    case 2: Self.sailing(wind: estimate, confidence: 0.3, uncertainty: 30, measurements: measured)
                    case 3: LiveSailing(windMeasurements: measured)
                    default: nil
                    }
                if chance(0.01) {
                    tracker.set(Self.mark)
                    bearing = uniform(0...360)
                }
                bearing += uniform(-15...15)
                distance = chance(0.02) ? 10 : min(900, max(40, distance + uniform(-20...20)))
                // The watch's tick, then the fix, each reading the clock first.
                let endedBefore = tracker.holdEnded
                tracker.advance(to: read())
                let fix = Self.fix(
                    t: t + stamp, bearingToMark: bearing, distance: distance, speed: stopped ? 0.1 : 5,
                    course: wind + uniform(-60...60))
                let cue = tracker.ingest(fix, sailing: sailing, now: read()).cue
                if fix.t > lastStamp {
                    lastStamp = fix.t
                    delivered = sailing?.windMeasurements ?? []
                    if let setting {
                        for measurement in delivered where !snapshot.contains(measurement) {
                            if Self.axisOffset(measurement.axis, from: setting) >= config.windSettingTolerance {
                                disagreed = true
                            } else {
                                counts.agreeingAfterSet += 1
                            }
                        }
                    }
                } else {
                    counts.outOfOrder += 1
                }
                if endedBefore == nil, let ended = tracker.holdEnded {
                    if ended == .expired { counts.expired += 1 } else { counts.disagreed += 1 }
                }
                // The deadline is the tap's, never moved.
                #expect(
                    tracker.holdUntil == nil || tracker.holdUntil == tap.map { $0 + hold },
                    "trial \(trial) at \(t): held until \(String(describing: tracker.holdUntil))")
                // Probed at the clock and before the next tick.
                let now = t + slept
                for probe in [now, now + uniform(0...0.99)] {
                    counts.probes += 1
                    guard tracker.reading(at: t + probe - now, continuous: probe)?.windFrom != nil else {
                        if disagreed { counts.hiddenByDisagreement += 1 }
                        continue
                    }
                    counts.shown += 1
                    let deadline = tap.map { $0 + hold } ?? -.infinity
                    if probe > deadline - 1 { counts.shownInTheLastSecond += 1 }
                    #expect(probe < deadline, "trial \(trial): shown at \(probe), \(probe - deadline) s past the hold")
                    #expect(!disagreed, "trial \(trial) at \(probe): shown after a disagreeing measurement")
                    if probe >= deadline || disagreed { continue trials }
                }
                if let cue {
                    counts.cues += 1
                    #expect(tracker.latest?.windFrom != nil, "trial \(trial): \(cue.side) cue at \(t) without laylines")
                }
            }
        }
        print("Property counts: \(counts)")
        // About two thirds of what the seed gives, so the world keeps exercising each case.
        #expect(counts.shown > 100_000 && counts.shownInTheLastSecond > 160 && counts.cues > 580)
        #expect(counts.sets > 1_500 && counts.expired > 640 && counts.disagreed > 300)
        #expect(counts.hiddenByDisagreement > 36_000 && counts.agreeingAfterSet > 36_000)
        #expect(counts.tacks > 400 && counts.fakeTacks > 400 && counts.others > 370 && counts.jumps > 320)
        #expect(counts.madeBeforeTheTap > 70 && counts.sleeps > 1_250 && counts.stalls > 4_000)
        #expect(counts.staleAfterTheDeadline > 65 && counts.clockSteps > 620 && counts.backwardSteps > 300)
        #expect(counts.outOfOrder > 7_000 && counts.gaps > 840)
    }

    /// What holding the wind costs (Sol re-checks of a59f974, 3ad5eef and 1eee61e): how often
    /// a synthetic 1 h windward-leeward race asks for the wind again, for fixed holds of 3, 5
    /// and 10 minutes (nothing extends them). No recorded race is in the fixtures (only the
    /// straight-line one, which never has an estimate), so the races are synthetic: three laps
    /// and a last beat, 10 s roundings. The user sets the wind (to the picker's nearest 22.5°)
    /// as soon as the estimate is confident, and again at the next confident estimate after
    /// the hold ends, at most once a minute.
    @Test func howOftenARaceAsksForTheWindAgain() throws {
        let races: [(name: String, race: Race)] = [
            ("steady", Race()),
            ("tacks every 1–3 min", Race(legs: 60...180)),
            ("steady, luff", Race(luff: true)),
            ("shifty", Race(amplitude: 15, period: 300, veer: 30, noise: 6)),
            ("shifty, tacks every 1–3 min", Race(amplitude: 15, period: 300, veer: 30, noise: 6, legs: 60...180)),
        ]
        var costs: [String: RaceCost] = [:]
        for hold in [180.0, 300, 600] {
            for (name, race) in races {
                var config = WindwardMarkTracker.Config()
                config.windHoldTime = hold
                let cost = try Self.raceCost(race, config: config)
                costs["\(Int(hold)) \(name)"] = cost
                print("Race T=\(Int(hold)) s, \(name): \(cost)")
            }
        }
        // Measured on macOS (docs/metrics.md has the table): at the default 300 s, 7 to 15
        // ends an hour (each rounding is one: it disagrees; the rest are the hold running
        // out), laylines for nearly all the upwind time the estimate is confident (the rest is
        // the user's next set after an end), and in the steady races never more than the
        // tolerance off. A longer hold never asks more.
        let chosen = Int(WindwardMarkTracker.Config().windHoldTime)
        for (name, _) in races {
            let cost = try #require(costs["\(chosen) \(name)"])
            #expect(cost.perHour < 15, "\(name): \(cost)")
            #expect(cost.shownUpwind >= 0.85 * cost.confidentUpwind, "\(name): \(cost)")
            if !name.hasPrefix("shifty") { #expect(cost.wrong == 0, "\(name): \(cost)") }
            for (shorter, longer) in [(180, 300), (300, 600)] {
                let (a, b) = try (#require(costs["\(shorter) \(name)"]), #require(costs["\(longer) \(name)"]))
                #expect(b.latches <= a.latches, "\(name): \(longer) s against \(shorter) s")
            }
        }
    }

    struct Race {
        var amplitude = 8.0, period = 480.0, veer = 10.0, noise = 3.0
        /// How long each leg between tacks or gybes lasts, s.
        var legs: ClosedRange<Double> = 60...150
        var luff = false
    }

    struct RaceCost: CustomStringConvertible {
        var hours = 0.0, sets = 0, latches = 0, shownUpwind = 0.0, upwind = 0.0, confidentUpwind = 0.0
        /// Why each latch happened: a disagreeing tack or gybe, or the hold running out.
        var disagreed = 0, expired = 0
        /// Upwind time shown with the user's wind more than the tolerance from the true wind,
        /// and the worst difference shown.
        var wrong = 0.0, worst = 0.0
        var perHour: Double { Double(latches) / max(hours, 1e-9) }
        var description: String {
            String(
                format: "%.2f h, %d sets, %d latches (%.1f/h: disagreed %d, expired %d), laylines %.0f%% of upwind "
                    + "(estimate confident %.0f%%), %.0f s shown > tolerance off (worst %.0f°)", hours, sets, latches,
                perHour, disagreed, expired, 100 * shownUpwind / max(upwind, 1),
                100 * confidentUpwind / max(upwind, 1), wrong, worst)
        }
    }

    /// A synthetic race (see `howOftenARaceAsksForTheWindAgain`): the true wind from
    /// `amplitude`·sin(2πt/`period`) + `veer`·t/1 h, degrees; beats at 45° either side and runs
    /// at 150°. With `luff`, four minutes of tacking before the start, then 40 s luffing at
    /// 0.5 m/s and 20 s bearing away to the line.
    static func raceCost(_ race: Race, config: WindwardMarkTracker.Config) throws -> RaceCost {
        let (fixes, wind) = raceFixes(race)
        let start = try #require(fixes.first)
        let up = Geo.destination(lat: start.latitude, lon: start.longitude, bearing: 0, distance: 3000)
        var tracker = WindwardMarkTracker(
            config: config, mark: WindwardMark(latitude: up.lat, longitude: up.lon, time: 0, fixes: 3, accuracy: 4))
        var engine = SessionEngine(sport: .sailing)
        engine.ingest(.event(SessionEvent(t: 0, type: .start)))
        var cost = RaceCost()
        var lastSet = -Double.infinity
        for fix in fixes {
            engine.ingest(.gps(fix))
            let sailing = engine.snapshot.sailing
            let wasEnded = tracker.holdEnded != nil
            var didSet = false
            // At most once a minute: the user is racing.
            if tracker.windSetting == nil || wasEnded, Self.isConfident(sailing), fix.t - lastSet >= 60 {
                tracker.setWind((wind(fix.t) / 22.5).rounded() * 22.5, at: fix.t)
                (didSet, lastSet) = (true, fix.t)
                cost.sets += 1
            }
            tracker.ingest(fix, sailing: sailing)
            // Every end of the hold, a setting refused at once included.
            if let ended = tracker.holdEnded, didSet || !wasEnded {
                cost.latches += 1
                if ended == .expired { cost.expired += 1 } else { cost.disagreed += 1 }
            }
            let upwind = abs(GPSFilter.signedDifference(from: fix.course ?? 0, to: wind(fix.t))) < 90
            if upwind { cost.upwind += 1 }
            if upwind, Self.isConfident(sailing) { cost.confidentUpwind += 1 }
            if let shown = tracker.latest?.windFrom {
                let off = abs(GPSFilter.signedDifference(from: wind(fix.t), to: shown))
                cost.worst = max(cost.worst, off)
                if off > config.windSettingTolerance { cost.wrong += 1 }
                if upwind { cost.shownUpwind += 1 }
            }
        }
        cost.hours = (fixes.last?.t ?? 0) / 3600
        return cost
    }

    /// The fixes of a synthetic race (see `raceCost`) and its true wind.
    static func raceFixes(_ race: Race) -> (fixes: [GPSFix], wind: (Double) -> Double) {
        var random: UInt64 = 0x2545_F491_4F6C_DD1D
        func uniform(_ range: ClosedRange<Double>) -> Double {
            random = random &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return range.lowerBound + Double(random >> 11) / Double(1 << 53) * (range.upperBound - range.lowerBound)
        }
        func wind(_ t: Double) -> Double {
            race.amplitude * sin(2 * .pi * t / race.period) + race.veer * t / 3600
        }
        let legs: [(duration: Double, angle: Double, speed: Double)] =
            (race.luff ? [(240.0, 45.0, 5.0)] : [])
            + Array(repeating: [(540.0, 45.0, 5.0), (420, 150, 6)], count: 3).flatMap { $0 } + [(540, 45, 5)]
        var fixes: [GPSFix] = []
        var position = (lat: 10.0, lon: -30.0)
        var t = 0.0
        var side = -1.0
        func sail(_ angle: Double, speed: Double, for duration: Double) {
            for _ in 0..<Int(duration) {
                let course = GPSFilter.normalize(wind(t) + angle + uniform(-race.noise...race.noise))
                fixes.append(
                    GPSFix(
                        t: t, latitude: position.lat, longitude: position.lon, horizontalAccuracy: 5, speed: speed,
                        course: course))
                position = Geo.destination(lat: position.lat, lon: position.lon, bearing: course, distance: speed)
                t += 1
            }
        }
        for (index, leg) in legs.enumerated() {
            let end = t + leg.duration
            while t < end {
                sail(side * leg.angle, speed: leg.speed, for: min(end - t, uniform(race.legs)))
                guard t < end else { break }
                // A tack through the wind, or a gybe through the run, with a speed dip.
                let from = side * leg.angle
                let to = -side * leg.angle + (leg.angle > 90 ? side * 360 : 0)
                for step in 0..<6 {
                    let fraction = Double(step) / 6
                    sail(
                        from + (to - from) * fraction, speed: leg.speed * (1 - 0.5 * (1 - abs(fraction * 2 - 1))),
                        for: 1)
                }
                side = -side
            }
            if race.luff, index == 0 {
                sail(side * 30, speed: 0.5, for: 40)
                sail(side * 70, speed: 4, for: 20)
            }
            // Rounding onto the next leg: 10 s from this leg's angle to the next one's.
            if index < legs.count - 1 {
                let next = legs[index + 1].angle
                for step in 0..<10 {
                    sail(side * (leg.angle + (next - leg.angle) * Double(step) / 10), speed: leg.speed * 0.7, for: 1)
                }
            }
        }
        return (fixes, wind)
    }

    /// How far an axis is from a direction, degrees in [0, 90].
    static func axisOffset(_ axis: Double, from direction: Double) -> Double {
        let off = abs(GPSFilter.signedDifference(from: direction, to: axis))
        return min(off, 180 - off)
    }

    /// Sol review of #306: armed 60 m out at 25° off a 45° layline, then a 35 s outage, and
    /// the first fix back (a new GPS anchor) at 52°. The cue stayed armed across the gap and
    /// sounded at once for a crossing nobody saw. A discontinuity rebases it silently. (An
    /// outage past the hold hides the laylines altogether; a 10 s one is shown.)
    @Test func gpsReacquisitionRebasesTheCueSilently() throws {
        func run(_ second: (inout WindwardMarkTracker) -> LaylineCue?) -> LaylineCue? {
            var tracker = Self.tracker()
            tracker.ingest(Self.fix(t: 0, bearingToMark: 25, distance: 60, course: 315), sailing: Self.sailing(wind: 0))
            return second(&tracker)
        }
        // A gap longer than the engine observes, flagged or not as an anchor.
        #expect(
            run {
                $0.ingest(Self.fix(t: 10, bearingToMark: 52, distance: 60, course: 315), sailing: Self.sailing(wind: 0))
                    .cue
            } == nil)
        #expect(
            run {
                $0.ingest(
                    Self.fix(t: 10, bearingToMark: 52, distance: 60, course: 315), sailing: Self.sailing(wind: 0),
                    isAnchor: true
                ).cue
            } == nil)
        var long = Self.tracker()
        long.ingest(Self.fix(t: 0, bearingToMark: 25, distance: 60, course: 315), sailing: Self.sailing(wind: 0))
        long.ingest(
            Self.fix(t: WindwardMarkTracker.Config().windHoldTime + 1, bearingToMark: 52, distance: 60, course: 315),
            sailing: Self.sailing(wind: 0))
        #expect(long.latest?.layline == .unavailable(.windExpired))
        // A re-anchor without a long gap (recovering from rejected fixes) rebases too.
        #expect(
            run {
                $0.ingest(
                    Self.fix(t: 1, bearingToMark: 52, distance: 60, course: 315), sailing: Self.sailing(wind: 0),
                    isAnchor: true
                ).cue
            } == nil)
        // Without the discontinuity the same step is a crossing.
        #expect(
            run {
                $0.ingest(Self.fix(t: 1, bearingToMark: 52, distance: 60, course: 315), sailing: Self.sailing(wind: 0))
                    .cue
            }?.side == .port)
        // After the rebase, back inside and out again cues as usual.
        var tracker = Self.tracker()
        tracker.ingest(Self.fix(t: 0, bearingToMark: 25, distance: 60), sailing: Self.sailing(wind: 0))
        tracker.ingest(Self.fix(t: 10, bearingToMark: 52, distance: 60), sailing: Self.sailing(wind: 0), isAnchor: true)
        if case .reached(.port, _) = tracker.latest?.layline {} else { Issue.record("a 10 s outage keeps the wind") }
        tracker.ingest(Self.fix(t: 20, bearingToMark: 25, distance: 60), sailing: Self.sailing(wind: 0))
        #expect(
            tracker.ingest(Self.fix(t: 21, bearingToMark: 52, distance: 60), sailing: Self.sailing(wind: 0)).cue?.side
                == .port)
    }

    /// The engine reports which accepted fix started a new anchor, for the recorder to pass on.
    @Test func theEngineFlagsANewGPSAnchor() {
        var engine = SessionEngine(sport: .sailing)
        var flags: [Bool] = []
        for (t, distance) in [(0.0, 600.0), (1, 595), (2, 590), (40, 450)] {
            let before = engine.snapshot.acceptedFixes
            engine.ingest(.gps(Self.fix(t: t, bearingToMark: 0, distance: distance, course: 0)))
            if engine.snapshot.acceptedFixes > before { flags.append(engine.latestAcceptedIsAnchor) }
        }
        #expect(flags == [true, false, false, true])
    }

    // MARK: Pings

    @Test func pingAveragesTheFixesAroundThePress() throws {
        var tracker = WindwardMarkTracker()
        let origin = (lat: 10.0, lon: -30.0)
        // Sailing east at 4 m/s past the mark; pressed at t = 10 when abeam of it.
        func fix(_ t: Double) -> GPSFix {
            let p = Geo.destination(lat: origin.lat, lon: origin.lon, bearing: 90, distance: 4 * (t - 10))
            return GPSFix(t: t, latitude: p.lat, longitude: p.lon, horizontalAccuracy: 5, speed: 4, course: 90)
        }
        for t in 0...10 { tracker.ingest(fix(Double(t)), sailing: nil) }
        tracker.startPing(at: 10)
        #expect(tracker.pending != nil)
        tracker.ingest(fix(11), sailing: nil)
        #expect(tracker.mark == nil)
        let update = tracker.ingest(fix(12), sailing: nil)
        guard case .marked(let mark) = update.ping else {
            Issue.record("expected a mark")
            return
        }
        #expect(tracker.pending == nil)
        #expect(mark.fixes == 6)
        #expect(mark.time == 10)
        #expect(Geo.distance(lat1: mark.latitude, lon1: mark.longitude, lat2: origin.lat, lon2: origin.lon) < 0.01)
        #expect(tracker.mark == mark)
        // The next fix reads toward it.
        tracker.ingest(fix(13), sailing: nil)
        #expect(abs((tracker.latest?.distance ?? 0) - 12) < 0.1)
    }

    @Test func aPingWithoutFixesFailsAndKeepsTheOldMark() {
        var tracker = Self.tracker()
        tracker.startPing(at: 100)
        #expect(tracker.finishPing() == .failed)
        #expect(tracker.mark == Self.mark)
        #expect(tracker.finishPing() == nil)
        tracker.clear()
        #expect(tracker.mark == nil)
        tracker.ingest(Self.fix(t: 0, bearingToMark: 0, distance: 100), sailing: nil)
        #expect(tracker.latest == nil)
    }

    @Test func markPingEventRoundTripsAndClears() throws {
        let mark = WindwardMark(latitude: 10.001, longitude: -30.002, time: 42, fixes: 4, accuracy: 4.26)
        let event = SessionEvent(t: 42, type: .markPing, data: mark.eventData)
        let read = try #require(WindwardMark(event: event))
        #expect(read.latitude == mark.latitude && read.longitude == mark.longitude)
        #expect(read.time == 42 && read.fixes == 4 && read.accuracy == 4.3)
        let cleared = SessionEvent(t: 60, type: .markPing)
        #expect(WindwardMark.latest(in: [event]) == read)
        #expect(WindwardMark.latest(in: [event, cleared]) == nil)
        #expect(WindwardMark.latest(in: [cleared, event]) == read)
        // Published recordings never carry it.
        #expect(!Anonymizer.allowedEventTypes.contains(.markPing))
    }

    /// Sol review of #306: a `fixes` count of 1e20 passed `isFinite` and then trapped in
    /// `Int(_:)`, crashing whoever read the recording. A count that is not a whole number in
    /// range reads as 0, for the mark and for a start line ping (which did not even check
    /// `isFinite`).
    @Test func aDamagedFixCountReadsAsZeroInsteadOfTrapping() throws {
        for bad in [1e20, -1e20, .nan, .infinity, -3, 2.5, Double(Int32.max) + 1] {
            let mark = try #require(
                WindwardMark(
                    event: SessionEvent(
                        t: 1, type: .markPing, data: ["lat": .number(10), "lon": .number(-30), "fixes": .number(bad)])))
            #expect(mark.fixes == 0, "\(bad)")
            let ping = try #require(
                StartLinePing(
                    event: SessionEvent(
                        t: 1, type: .linePing,
                        data: ["end": .string("pin"), "lat": .number(10), "lon": .number(-30), "fixes": .number(bad)])))
            #expect(ping.fixes == 0, "\(bad)")
        }
        let good = WindwardMark(
            event: SessionEvent(
                t: 1, type: .markPing,
                data: ["lat": .number(10), "lon": .number(-30), "fixes": .number(4), "hacc": .number(-1)]))
        #expect(good?.fixes == 4)
        #expect(good?.accuracy == nil, "a negative accuracy is dropped")
    }

    @Test func spokenLaylineCue() {
        #expect(SpokenCue.layline(.port, markDistance: 420, unit: .metric) == "Port layline, mark 420 meters.")
        #expect(
            SpokenCue.text(
                for: .layline(.starboard, markDistance: 1852), sport: .sailing, values: SpokenCueValues(distance: 0),
                speedUnit: .knots, distanceUnit: .nauticalMiles) == "Starboard layline, mark 1 nautical mile.")
        var gate = SpokenCueGate(settings: SpokenCueSettings(onLap: true))
        let spoke = gate.shouldSpeak(.layline(.port, markDistance: 100), at: 0)
        #expect(spoke)
        #expect(!SpokenCueGate(settings: .off).isEnabled(.layline(.port, markDistance: 100)))
        #expect(
            !gate.maySpeak(.layline(.port, markDistance: 100), at: 60, blockers: SpokenCueBlockers(manOverboard: true)))
    }

    // MARK: Replay

    /// The synthetic straight-line fixture (north at 1.11 m/s for 300 s) toward a mark
    /// 500 m north of its start: VMG to the mark is the Doppler speed, the time to the mark
    /// counts down, and without a wind estimate there is no layline.
    @Test func replaySyntheticFixtureTowardAMark() throws {
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let session = try RawSessionReader.read(
            folder: repository.appendingPathComponent("fixtures/sailing/synthetic-straight-line"), includeMotion: false)
        let start = try #require(session.gps.first)
        let ahead = Geo.destination(lat: start.latitude, lon: start.longitude, bearing: 0, distance: 500)
        let abeam = Geo.destination(lat: ahead.lat, lon: ahead.lon, bearing: 90, distance: 500)
        var engine = SessionEngine(sport: .sailing)
        engine.ingest(.event(SessionEvent(t: 0, type: .start)))
        var straight = WindwardMarkTracker(
            mark: WindwardMark(latitude: ahead.lat, longitude: ahead.lon, time: 0, fixes: 3, accuracy: 4))
        var oblique = WindwardMarkTracker(
            mark: WindwardMark(latitude: abeam.lat, longitude: abeam.lon, time: 0, fixes: 3, accuracy: 4))
        straight.setWind(0)
        var times: [Double] = []
        for fix in session.gps {
            let before = engine.snapshot.acceptedFixes
            engine.ingest(.gps(fix))
            guard engine.snapshot.acceptedFixes > before else { continue }
            straight.ingest(fix, sailing: engine.snapshot.sailing)
            oblique.ingest(fix, sailing: engine.snapshot.sailing)
            if let time = straight.latest?.timeToMark { times.append(time) }
            #expect(straight.latest?.layline == .unavailable(.noWind))
        }
        let last = try #require(straight.latest)
        #expect(abs((last.vmc ?? 0) - 1.11) < 0.01)
        #expect(abs(last.distance - (500 - 1.11 * 299)) < 3)
        #expect(times.count > 250)
        #expect(zip(times, times.dropFirst()).allSatisfy { $0 >= $1 })
        // The other mark is ahead and to the right: VMG to it is speed × cos(bearing).
        let other = try #require(oblique.latest)
        #expect(abs((other.vmc ?? 0) - 1.11 * cos((other.bearing ?? 0) * .pi / 180)) < 0.02)
    }

    /// A live beat (wind 000°, 90° tacks, ±3° course noise) whose last, long starboard leg
    /// crosses the port layline 150 s after the last tack (within the hold): the user's wind
    /// and the session's own tack angle place it, and it cues once.
    @Test func liveBeatCuesThePortLaylineOnce() throws {
        let course = SyntheticCourse.beat(windFrom: 0, legs: [80, 80, 80, 80, 80, 80, 300])
        // Where the boat is 150 s into the last leg (six legs and turns of 86 s, then 150 s).
        let crossing = 6 * 86 + 150.0
        let at = try #require(course.fixes.first { $0.t == crossing })
        let markPoint = Geo.destination(lat: at.latitude, lon: at.longitude, bearing: 45, distance: 400)
        var tracker = WindwardMarkTracker(
            mark: WindwardMark(latitude: markPoint.lat, longitude: markPoint.lon, time: 0, fixes: 3, accuracy: 4))
        var engine = SessionEngine(sport: .sailing)
        engine.ingest(.event(SessionEvent(t: 0, type: .start)))
        var cues: [(cue: LaylineCue, reading: WindwardMarkReading?)] = []
        var laylineSince: Double?
        for fix in course.fixes {
            engine.ingest(.gps(fix))
            // Once there is an estimate, 210 s before the crossing, the user picks north.
            if tracker.windSetting == nil, fix.t >= crossing - 210, Self.isConfident(engine.snapshot.sailing) {
                tracker.setWind(0)
            }
            let update = tracker.ingest(fix, sailing: engine.snapshot.sailing)
            if let cue = update.cue { cues.append((cue, tracker.latest)) }
            if laylineSince == nil, tracker.latest?.windFrom != nil { laylineSince = fix.t }
        }
        #expect((laylineSince ?? .infinity) < crossing)
        #expect(cues.map(\.cue.side) == [.port])
        #expect(abs((cues.first?.cue.t ?? 0) - crossing) <= 20)
        let reading = try #require(cues.first?.reading)
        #expect(reading.tackAngleIsMeasured)
        #expect(abs((reading.tackAngle ?? 0) - 90) <= 10)
        #expect(reading.windFrom == 0)
        // The rest of the 300 s leg is past the hold.
        #expect(tracker.latest?.layline == .unavailable(.windExpired))
    }

    /// Sol re-check of #306 (bcb2d59), 1: set 000° at 200 s, then two turns at 1 Hz, 045°
    /// to 135° through 090° at 216.5 s and 135° to 225° through 180° at 224.5 s. The scan
    /// at 231 s found both, but only the second was exposed: it agrees with 000° and is a
    /// gybe across its axis, so the hold ran to 404.5 s and the laylines showed "inside" for
    /// a mark at 339°. Every measurement is weighed now, and the first latches the shift.
    @Test func aLaterTurnInTheSameScanDoesNotHideAnEarlierOne() throws {
        var engine = SessionEngine(sport: .sailing)
        engine.ingest(.event(SessionEvent(t: 0, type: .start)))
        var tracker = WindwardMarkTracker(mark: Self.mark)
        var t = 0.0
        var shown: [Double] = []
        func sail(_ course: Double, speed: Double = 5, for seconds: Int) {
            for _ in 0..<seconds {
                t += 1
                if t == 200 { tracker.setWind(0, at: 200) }
                let fix = Self.fix(t: t, bearingToMark: 339, distance: 600, speed: speed, course: course)
                engine.ingest(.gps(fix))
                // A confident estimate, so only the hold decides.
                let sailing = LiveSailing(
                    wind: Self.sailing(wind: 0).wind, tacks: 3,
                    windMeasurements: engine.snapshot.sailing?.windMeasurements ?? [])
                tracker.ingest(fix, sailing: sailing)
                if t >= 231, tracker.reading(at: t)?.windFrom != nil { shown.append(t) }
            }
        }
        func turn(from a: Double, to b: Double) {
            for step in 1...4 { sail(a + (b - a) * Double(step) / 5, speed: 2.5, for: 1) }
        }
        sail(45, for: 214)
        turn(from: 45, to: 135)
        sail(135, for: 4)
        turn(from: 135, to: 225)
        sail(225, for: 20)
        // The premise: one scan, at 231 s, found both.
        let measured = try #require(engine.snapshot.sailing?.windMeasurements)
        try #require(measured.count == 2)
        #expect(abs(measured[0].t - 216.5) < 0.01 && Self.axisOffset(measured[0].axis, from: 90) < 5)
        #expect(abs(measured[1].t - 224.5) < 0.01 && Self.axisOffset(measured[1].axis, from: 0) < 5)
        #expect(tracker.holdEnded == .shifted)
        #expect(tracker.holdUntil == nil)
        #expect(shown.isEmpty, "\(shown.prefix(3))")
        // In either order, and with the agreeing one weighed first, the disagreeing one latches.
        for order in [measured, measured.reversed()] {
            for split in [false, true] {
                var tracker = WindwardMarkTracker(mark: Self.mark)
                tracker.ingest(Self.fix(t: 200, bearingToMark: 339, distance: 600), sailing: Self.sailing(wind: 0))
                tracker.setWind(0, at: 200)
                if split {
                    tracker.ingest(
                        Self.fix(t: 230, bearingToMark: 339, distance: 600),
                        sailing: Self.sailing(wind: 0, measurements: [measured[1]]))
                }
                tracker.ingest(
                    Self.fix(t: 231, bearingToMark: 339, distance: 600),
                    sailing: Self.sailing(wind: 0, measurements: Array(order)))
                #expect(tracker.holdEnded == .shifted, "order \(order.map(\.t)), split \(split)")
            }
        }
    }

    // MARK: The hold's clock

    /// A tracker on `mark` with the user's wind at 000° set at 0 s, a fix every second up to
    /// `seconds`, the device awake (session and continuous time agree).
    static func awake(for seconds: Int) -> WindwardMarkTracker {
        var tracker = WindwardMarkTracker(mark: mark)
        tracker.ingest(fix(t: 0, bearingToMark: 10, distance: 600), sailing: sailing(wind: 0), now: 0)
        tracker.setWind(0, at: 0)
        for t in 1...seconds {
            tracker.ingest(
                fix(t: Double(t), bearingToMark: 10, distance: 600), sailing: sailing(wind: 0), now: Double(t))
        }
        return tracker
    }

    /// Feeds fixes at whole seconds of session time `from`...`through`, the continuous clock
    /// `lead` s ahead.
    static func sail(_ tracker: inout WindwardMarkTracker, from: Int, through: Int, lead: Double) {
        guard from <= through else { return }
        for t in from...through {
            tracker.ingest(
                fix(t: Double(t), bearingToMark: 10, distance: 600), sailing: sailing(wind: 0),
                now: Double(t) + lead)
        }
    }

    /// Sol re-check of #306 (bcb2d59), 2: session time stops while the device sleeps, so
    /// after a stretch awake, 60 s asleep and a fix 1 s after waking, the tracker saw less
    /// time than had passed and still held the wind. The hold runs on a clock that counts
    /// sleep (Sol re-check of 79f817e).
    @Test func theHoldRunsOnAClockThatCountsSleep() throws {
        let hold = WindwardMarkTracker.Config().windHoldTime
        let awake = Int(hold) - 10
        let woke = (session: Double(awake) + 1, continuous: Double(awake) + 61)
        // The tick on waking, then the fix.
        var ticked = Self.awake(for: awake)
        #expect(ticked.holdUntil == hold)
        ticked.advance(to: woke.continuous)
        #expect(ticked.holdEnded == .expired)
        #expect(ticked.latest?.layline == .unavailable(.windExpired))
        // Or the fix first.
        var fixed = Self.awake(for: awake)
        fixed.ingest(
            Self.fix(t: woke.session, bearingToMark: 10, distance: 600), sailing: Self.sailing(wind: 0),
            now: woke.continuous)
        #expect(fixed.holdEnded == .expired)
        #expect(fixed.latest?.windFrom == nil)
        // A setting after waking holds for the full time from the tap.
        ticked.setWind(0, at: woke.continuous)
        #expect(ticked.holdUntil == woke.continuous + hold)
        ticked.advance(to: woke.continuous + hold - 0.01)
        #expect(ticked.holdEnded == nil)
        #expect(ticked.isHeld(at: woke.continuous + hold - 0.01) && !ticked.isHeld(at: woke.continuous + hold))
    }

    /// Sol re-check of #306 (79f817e), 1: a stall once took 60 s as sleep, and smaller totals
    /// after it were ignored, even across a new setting. The hold compares the continuous
    /// clock with its reading at the tap, and nothing else: after a fresh Set, time awake and
    /// asleep add up.
    @Test func aStallBeforeASettingDoesNotHideALaterSleep() throws {
        let hold = WindwardMarkTracker.Config().windHoldTime
        var tracker = Self.awake(for: 100)
        // The session clock read 60 s behind the continuous one, once; both ran on.
        tracker.advance(to: 160.5)
        Self.sail(&tracker, from: 161, through: 169, lead: 0)
        tracker.setWind(0, at: 170)
        let awake = 170 + hold - 45
        Self.sail(&tracker, from: 170, through: Int(awake), lead: 0)
        #expect(tracker.reading(at: awake, continuous: awake)?.layline == .inside, "the premise: held awake")
        // 45 s asleep: `hold` s since the tap.
        let woke = (session: awake + 0.5, continuous: awake + 45.5)
        #expect(tracker.reading(at: woke.session, continuous: woke.continuous)?.layline == .unavailable(.windExpired))
        tracker.advance(to: woke.continuous)
        #expect(tracker.holdEnded == .expired)
    }

    /// Sol re-check of #306 (79f817e), 2: sleeps under 0.5 s were taken for the clocks'
    /// jitter, so the watch still showed "inside" 0.2 s past the hold after 0.4 s asleep.
    @Test func aShortSleepStillCounts() throws {
        let hold = WindwardMarkTracker.Config().windHoldTime
        var tracker = Self.awake(for: Int(hold) - 1)
        #expect(tracker.reading(at: hold - 0.2, continuous: hold - 0.2)?.layline == .inside, "the premise: held awake")
        #expect(tracker.reading(at: hold - 0.2, continuous: hold + 0.2)?.layline == .unavailable(.windExpired))
        tracker.advance(to: hold + 0.2)
        #expect(tracker.holdEnded == .expired)
    }

    /// Sleeps too short to tell from jitter one at a time still add up: 0.4 s asleep after
    /// every second awake, and the hold ends `hold` s after the tap on the continuous clock,
    /// at `hold` / 1.4 s of session time.
    @Test func shortSleepsAddUp() throws {
        let hold = WindwardMarkTracker.Config().windHoldTime
        var tracker = WindwardMarkTracker(mark: Self.mark)
        tracker.ingest(Self.fix(t: 0, bearingToMark: 10, distance: 600), sailing: Self.sailing(wind: 0), now: 0)
        tracker.setWind(0, at: 0)
        let last = Int((hold / 1.4).rounded(.down)) - 1
        for n in 1...last {
            let t = Double(n)
            tracker.ingest(
                Self.fix(t: t, bearingToMark: 10, distance: 600), sailing: Self.sailing(wind: 0), now: 1.4 * t)
        }
        #expect(tracker.holdEnded == nil)
        let end = hold / 1.4
        #expect(tracker.reading(at: end - 0.1, continuous: hold - 0.1)?.layline == .inside)
        #expect(tracker.reading(at: end + 0.1, continuous: hold + 0.1)?.layline == .unavailable(.windExpired))
        tracker.advance(to: hold + 0.1)
        #expect(tracker.holdEnded == .expired)
    }

    /// Sol re-check of #306 (79f817e), 3: `reading(at:)` used the deadline cached on the
    /// latest reading, so once a sleep moved the deadline in session time, a reading just
    /// past it still showed the wind until the next tick. It checks the hold at the
    /// continuous time it is given.
    @Test func readingAtChecksTheHoldNow() throws {
        let hold = WindwardMarkTracker.Config().windHoldTime
        var tracker = Self.awake(for: Int(hold) - 35)
        // 30 s asleep: the hold now ends 30 s earlier in session time.
        let end = hold - 30
        tracker.advance(to: hold - 4)
        #expect(tracker.holdEnded == nil)
        #expect(tracker.reading(at: end - 0.1, continuous: hold - 0.1)?.windFrom == 0)
        #expect(tracker.reading(at: end + 0.1, continuous: hold + 0.1)?.layline == .unavailable(.windExpired))
    }

    /// Sol re-check of #306 (4e4480b), 1: a tap at 100 s whose clock read stalled 30 s held
    /// the wind to 310 s. The tap reads the continuous clock first thing, and the hold runs
    /// from that read however late the setting is processed: fixes and ticks since cannot move
    /// it later.
    @Test func aSettingProcessedLateIsDatedByItsRead() throws {
        let hold = WindwardMarkTracker.Config().windHoldTime
        var tracker = WindwardMarkTracker(mark: Self.mark)
        Self.sail(&tracker, from: 0, through: 130, lead: 0)
        tracker.setWind(0, at: 100)
        #expect(tracker.holdUntil == 100 + hold)
        Self.sail(&tracker, from: 131, through: Int(hold) + 99, lead: 0)
        #expect(tracker.reading(at: 99.5 + hold)?.layline == .inside, "the premise: held to the end")
        #expect(tracker.reading(at: 100 + hold)?.layline == .unavailable(.windExpired))
    }
}
