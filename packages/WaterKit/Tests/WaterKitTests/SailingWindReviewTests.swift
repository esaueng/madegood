import Foundation
import Testing

@testable import WaterKit

/// Regressions from the sailing metrics review (F1–F8, P1, windsurf #6), on synthetic
/// 1 Hz tracks with known answers. True wind is from 000° unless a case says otherwise.
@Suite struct SailingWindReviewTests {
    // MARK: F1: a nearby leg must not blank the estimate

    @Test func aReachNextToABeatLegKeepsTheEstimate() throws {
        var histogram = CourseHistogram()
        histogram.add(course: 315, seconds: 300)
        histogram.add(course: 45, seconds: 600)
        histogram.add(course: 105, seconds: 700)
        let estimate = try #require(histogram.windEstimate())
        #expect(CourseHistogram.axisDifference(estimate.fromDegrees, 0) < 0.001)
        #expect(estimate.legCourses.map { $0.rounded() } == [45, 315])
        // The reach is not on either end of the axis, so it lowers the confidence.
        #expect(abs(estimate.axisConfidence - 900.0 / 1600) < 1e-9)

        var beat = CourseHistogram()
        beat.add(course: 315, seconds: 300)
        beat.add(course: 45, seconds: 600)
        #expect(
            beat.windEstimate().map { abs(GPSFilter.signedDifference(from: 0, to: $0.fromDegrees)) < 0.001 } == true)
    }

    @Test func aBeatThenAPortReachKeepsWindTacksAndVMG() throws {
        let track = ProbeTrack([
            .leg(315, 2.5, 300), .turn(315, 405, 2.5, label: .tack), .leg(45, 2.5, 600),
            .leg(45, 2.5, 10, to: 105), .leg(105, 3.5, 700),
        ])
        let analysis = try SessionSelection(session: track.session()).sailingAnalysis()
        let estimate = try #require(analysis.estimate)
        #expect(CourseHistogram.axisDifference(estimate.fromDegrees, 0) <= 10)
        track.expectMatches(analysis.maneuvers)
        #expect(analysis.axisVMG != nil)
        try track.expectLiveMatches(analysis)
    }

    @Test func aSixtyDegreeVeerWithoutAUserWindStillFindsEveryTack() throws {
        let track = ProbeTrack.veer()
        let analysis = try SessionSelection(session: track.session()).sailingAnalysis()
        #expect(analysis.estimate != nil)
        track.expectMatches(analysis.maneuvers)
        try track.expectLiveMatches(analysis)
    }

    // MARK: F2: mixed upwind and downwind legs

    /// A windward–leeward lap with a one-sided beat: starboard 120 s, a tack, port 600 s,
    /// then a bear-away onto a port-gybe run at 140° true wind angle for 400 s. The beat's
    /// legs (315°/045°) and the port beat and the run (045°/140°) are both 90–95° apart.
    static var oneSidedBeatAndRun: ProbeTrack {
        ProbeTrack([
            .leg(315, 2.5, 120), .turn(315, 405, 2.5, label: .tack), .leg(45, 2.5, 600),
            .leg(45, 2.5, 15, to: 140), .leg(140, 3.5, 400),
        ])
    }

    @Test func aBeatAndARunDoNotMakeAnAxisNinetyDegreesOff() throws {
        let track = Self.oneSidedBeatAndRun
        let selection = try SessionSelection(session: track.session())
        let analysis = selection.sailingAnalysis()
        let estimate = try #require(analysis.estimate)
        #expect(CourseHistogram.axisDifference(estimate.fromDegrees, 0) <= 10, "\(estimate.fromDegrees)")
        // The courses alone fit both axes; only the one tack decides, so the confidence
        // is lower than for a clean beat (it was 0.88 on the wrong axis).
        #expect(estimate.axisConfidence < 0.7)
        track.expectMatches(analysis.maneuvers)
        try track.expectLiveMatches(analysis)

        // Apple Weather's 010° settles the axis and its side; it was inconclusive.
        let resolved = selection.sailingAnalysis(windPrior: 10)
        let withPrior = try #require(resolved.estimate)
        #expect(withPrior.side == .resolvedByPrior)
        #expect(abs(GPSFilter.signedDifference(from: 0, to: withPrior.fromDegrees)) <= 10)
        #expect(resolved.tackCount == 1)
        #expect(resolved.gybeCount == 0)
        // Pointing and upwind VMG are measured against the beat, not the run.
        #expect(abs((resolved.pointingAngle ?? 0) - 45) < 3)
        #expect(abs((resolved.upwindVMG ?? 0) - 2.5 * cos(Double.pi / 4)) < 0.1)

        // A user direction settles it too.
        let user = selection.sailingAnalysis(windFromDegreesTrue: 0)
        #expect(user.tackCount == 1)
        #expect(user.gybeCount == 0)
    }

    @Test func aPriorChoosesBetweenAxesTheCoursesCannotTellApart() {
        // Four legs 90° apart, equal time and no turns: 000° and 090° fit equally.
        var histogram = CourseHistogram()
        for course in [45.0, 135, 225, 315] { histogram.add(course: course, seconds: 200) }
        let plain = histogram.windEstimate()
        #expect(plain != nil)
        // Half the confidence a single clear axis would have.
        #expect(abs((plain?.axisConfidence ?? 0) - 0.5) < 1e-9)
        for prior in [5.0, 95, 185, 265] {
            let estimate = histogram.windEstimate(prior: prior)
            #expect(estimate?.side == .resolvedByPrior)
            #expect(estimate.map { abs(GPSFilter.signedDifference(from: prior, to: $0.fromDegrees)) <= 10 } == true)
        }
    }

    @Test func tacksAndGybesChooseTheAxisOfASquareCourse() throws {
        // Windward–leeward laps: tacks at 315°/045°, gybes at 140°/220°, and bear-aways
        // and round-ups without a speed dip at the marks.
        var segments: [ProbeTrack.Segment] = []
        for _ in 0..<2 {
            segments += [
                .leg(315, 2.5, 90), .turn(315, 405, 2.5, label: .tack), .leg(45, 2.5, 90),
                .turn(45, -45, 2.5, label: .tack), .leg(315, 2.5, 90), .turn(315, 405, 2.5, label: .tack),
                .leg(45, 2.5, 60), .leg(45, 2.5, 12, to: 140), .leg(140, 3.5, 90),
                .turn(140, 220, 3.5, label: .gybe), .leg(220, 3.5, 90), .turn(220, 140, 3.5, label: .gybe),
                .leg(140, 3.5, 60), .leg(140, 3.5, 12, to: 315),
            ]
        }
        let track = ProbeTrack(segments + [.leg(315, 2.5, 60)])
        let selection = try SessionSelection(session: track.session())
        let estimate = try #require(selection.estimatedWind())
        #expect(CourseHistogram.axisDifference(estimate.fromDegrees, 0) <= 10, "\(estimate.fromDegrees)")
        #expect(estimate.supportingLegCourses.count == 2)
        let analysis = selection.sailingAnalysis(windPrior: 350)
        #expect(analysis.windResolved)
        track.expectMatches(analysis.maneuvers)
    }

    // MARK: F4: a persistent shift

    @Test func aPersistentShiftIsTrackedSoEveryTackCounts() throws {
        let track = ProbeTrack.veer()
        #expect(track.labels.count == 8)
        let analysis = try SessionSelection(session: track.session()).sailingAnalysis(windFromDegreesTrue: 0)
        track.expectMatches(analysis.maneuvers)
        #expect(analysis.tackCount == 8)
        let trace = try #require(analysis.windTrace)
        #expect(trace.anchor == 0)
        #expect(abs(GPSFilter.signedDifference(from: 0, to: trace.fromDegrees(at: 100))) <= 5)
        #expect(abs(GPSFilter.signedDifference(from: 60, to: trace.fromDegrees(at: track.duration))) <= 5)
        // Upwind VMG against the local wind: 2.5 m/s at 45°.
        #expect(abs((analysis.upwindVMG ?? 0) - 2.5 * cos(Double.pi / 4)) < 0.15)
    }

    @Test func oscillatingShiftsStayBoundedAndAnOddTurnIsIgnored() throws {
        // Each tack in a wind 12° either side of 000°, alternately, the course lifting or
        // heading along each leg between them. Then one 64° bear-away with a dip
        // (centred 65° off the wind): a lone sample, ignored. Each tack's legs are in the
        // course histogram, so the trace may follow the swings, but never further.
        let winds = (0..<7).map { $0 % 2 == 0 ? 12.0 : -12.0 }
        var segments: [ProbeTrack.Segment] = []
        var side = -1.0
        for leg in 0..<8 {
            let (from, to) = (winds[max(0, leg - 1)], winds[min(6, leg)])
            segments.append(.leg(from + side * 45, 2.5, 90, to: to + side * 45))
            if leg < 7 { segments.append(.turn(winds[leg] + side * 45, winds[leg] - side * 45, 2.5, label: .tack)) }
            side = -side
        }
        segments += [.leg(57, 2.5, 30, to: 33), .leg(33, 2.5, 30), .turn(33, 97, 2.5), .leg(97, 2.5, 90)]
        let track = ProbeTrack(segments)
        let analysis = try SessionSelection(session: track.session()).sailingAnalysis(windFromDegreesTrue: 0)
        let trace = try #require(analysis.windTrace)
        #expect(trace.points.allSatisfy { abs(GPSFilter.signedDifference(from: 0, to: $0.fromDegrees)) <= 13 })
        track.expectMatches(analysis.maneuvers)
    }

    // MARK: F5: light air

    static func lightAirBeat(dip: Double) -> ProbeTrack {
        ProbeTrack([
            .leg(315, 1.2, 120), .turn(315, 405, 1.2, dip: dip, seconds: 8, label: .tack), .leg(45, 1.2, 120),
            .turn(45, -45, 1.2, dip: dip, seconds: 8, label: .tack), .leg(315, 1.2, 120),
        ])
    }

    @Test(arguments: [0.33, 0.5])
    func lightAirTacksBelowTheCourseSpeedAreBridged(dip: Double) throws {
        // At 0.33 the tacks bottom out at 0.4 m/s, below the 0.5 m/s course floor.
        let track = Self.lightAirBeat(dip: dip)
        let selection = try SessionSelection(session: track.session())
        let analysis = selection.sailingAnalysis(windFromDegreesTrue: 0)
        track.expectMatches(analysis.maneuvers)
        // The bridged fixes are the slowest in the turn.
        let tack = try #require(analysis.maneuvers.first)
        #expect((tack.speedLossPercent ?? 0) > (dip < 0.4 ? 50 : 30))
        try track.expectLiveMatches(selection.sailingAnalysis())
    }

    @Test func aLongStopOrAStopBelowTheBridgeSpeedStillEndsTheEvidence() throws {
        // A capsize: 0.1 m/s for 40 s, then on the other tack. No tack.
        let capsize = ProbeTrack([.leg(315, 2.5, 60), .leg(315, 0.1, 40), .leg(45, 2.5, 60)])
        #expect(
            try SessionSelection(session: capsize.session()).sailingAnalysis(windFromDegreesTrue: 0).maneuvers.isEmpty)
        // In irons at 0.3 m/s for 12 s: longer than a bridge.
        let irons = ProbeTrack([.leg(315, 2.5, 60), .leg(330, 0.3, 12, to: 30), .leg(45, 2.5, 60)])
        #expect(
            try SessionSelection(session: irons.session()).sailingAnalysis(windFromDegreesTrue: 0).maneuvers.isEmpty)
        // A 360° penalty turn is no tack either.
        let penalty = ProbeTrack([.leg(315, 2.5, 60), .leg(315, 1.5, 12, to: 675), .leg(315, 2.5, 60)])
        #expect(
            try SessionSelection(session: penalty.session()).sailingAnalysis(windFromDegreesTrue: 0).maneuvers.isEmpty)
    }

    @Test func aLightAirBeatGetsAnEstimateThatSaysSo() throws {
        let track = ProbeTrack([
            .leg(315, 0.8, 150), .turn(315, 405, 0.8, label: .tack), .leg(45, 0.8, 150),
            .turn(45, -45, 0.8, label: .tack), .leg(315, 0.8, 150),
        ])
        let selection = try SessionSelection(session: track.session())
        let estimate = try #require(selection.estimatedWind())
        #expect(estimate.lightAir)
        #expect(estimate.axisConfidence <= WindEstimate.lightAirConfidenceCap)
        #expect(CourseHistogram.axisDifference(estimate.fromDegrees, 0) <= 10)
        // The same beat at 1.2 m/s is not light air and keeps its full confidence.
        let normal = try #require(try SessionSelection(session: Self.lightAirBeat(dip: 0.5).session()).estimatedWind())
        #expect(!normal.lightAir)
        #expect(normal.axisConfidence > WindEstimate.lightAirConfidenceCap)
        try track.expectLiveMatches(selection.sailingAnalysis())
    }

    // MARK: F6: slow time counts toward VMG and the totals

    @Test func vmgAndTackTotalsIncludeTimeBelowOneMetrePerSecond() throws {
        var segments: [ProbeTrack.Segment] = []
        for _ in 0..<6 { segments += [.leg(315, 0.9, 30), .leg(315, 1.5, 30)] }
        let track = ProbeTrack(segments, noise: 1)
        let analysis = try SessionSelection(session: track.session()).sailingAnalysis(windFromDegreesTrue: 0)
        // Hand-computed: a time-mean of 1.2 m/s at 45° (it read 1.05 m/s, +24 %).
        let upwind = try #require(analysis.upwindVMG)
        #expect(abs(upwind - 1.2 * cos(Double.pi / 4)) < 0.02, "\(upwind)")
        #expect(abs(analysis.starboard.time - (track.duration - 1)) < 0.001)
        #expect(analysis.port.time == 0)
    }

    // MARK: F7: gybes on a dead run

    static var deadRun: ProbeTrack {
        var segments: [ProbeTrack.Segment] = []
        for leg in 0..<6 {
            let course = leg % 2 == 0 ? 165.0 : 195.0
            segments.append(.leg(course, 3, 60))
            if leg < 5 { segments.append(.turn(course, 360 - course, 3, dip: 2.0 / 3, seconds: 4, label: .gybe)) }
        }
        return ProbeTrack(segments, noise: 1)
    }

    @Test func deadRunGybesCountWithAResolvedWind() throws {
        let track = Self.deadRun
        let selection = try SessionSelection(session: track.session())
        let analysis = selection.sailingAnalysis(windFromDegreesTrue: 0)
        track.expectMatches(analysis.maneuvers)
        #expect(analysis.gybeCount == 5)
        #expect(selection.sailingManeuvers(windFromDegreesTrue: 0).count == 5)
    }

    @Test func aWobbleOrAnUndippedTurnOnARunIsNoGybe() throws {
        // Swinging ±15° around dead downwind every 8 s, with the speed rising and
        // falling on the waves.
        var wobble: [ProbeTrack.Segment] = [.leg(170, 3, 30)]
        for i in 0..<30 {
            let up = i % 2 == 0
            wobble.append(.leg(up ? 165 : 195, up ? 3.3 : 2.6, 4, to: up ? 195 : 165, toSpeed: up ? 2.6 : 3.3))
        }
        let wobbling = ProbeTrack(wobble + [.leg(170, 3, 30)], noise: 1)
        #expect(
            try SessionSelection(session: wobbling.session()).sailingAnalysis(windFromDegreesTrue: 0).maneuvers.isEmpty)

        // A limit: a dead-run gybe without a speed dip cannot be told from heading up on
        // the same gybe, or sailing by the lee, so it is not counted.
        var flat = Self.deadRun
        for index in flat.fixes.indices { flat.fixes[index].speed = 3 }
        #expect(try SessionSelection(session: flat.session()).sailingAnalysis(windFromDegreesTrue: 0).maneuvers.isEmpty)
        // On an unresolved axis either end could be downwind: no dead-run rule.
        let unresolved = try SessionSelection(session: Self.deadRun.session())
        #expect(SailingManeuverDetector.detect(in: unresolved.sailingObservationRuns(), windFrom: 0).isEmpty)
    }

    // MARK: F8: the speed-dip gate (needs labelled recordings)

    @Test func rollTacksWithLessThanATenPercentDipAreNotCountedYet() throws {
        // A known limit until labelled recordings show what a roll tack looks like at 1 Hz.
        let track = ProbeTrack(
            [
                .leg(315, 2.0, 60), .turn(315, 405, 2.0, dip: 0.92, seconds: 4), .leg(45, 2.0, 60),
                .turn(45, -45, 2.0, dip: 0.92, seconds: 4), .leg(315, 2.0, 60),
            ], noise: 1)
        #expect(
            try SessionSelection(session: track.session()).sailingAnalysis(windFromDegreesTrue: 0).maneuvers.isEmpty)
    }

    // MARK: Windsurfing #6

    @Test func aPlaningGybeWithoutADipCounts() throws {
        var course = SyntheticCourse.beat(
            windFrom: 180, legs: [70, 85, 65, 70], halfAngle: 100, speed: 9, noise: 2, turn: 8)
        for index in course.fixes.indices { course.fixes[index].speed = 9 }
        let selection = try SessionSelection(session: course.session(sport: .windsurfing))
        #expect(selection.windsurfAnalysis()?.estimatedGybeCount == course.labels.count)
        #expect(selection.windsurfAnalysis(windFromDegreesTrue: 180)?.estimatedGybeCount == course.labels.count)
    }

    @Test func aFastCarveAcrossTheAxisInOneSecondCounts() throws {
        // Broad reaches at 300° and 060° in a wind from 180°, carving through north at
        // 30°/s: 330° to 030° between two fixes, 60° in a second.
        var segments: [ProbeTrack.Segment] = []
        for leg in 0..<4 {
            let course = leg % 2 == 0 ? 300.0 : 60.0
            segments.append(.leg(course, 9, 70))
            if leg < 3 {
                let to = leg % 2 == 0 ? 420.0 : -60
                segments.append(.leg(course, 8, 4, to: to, toSpeed: 8, label: .gybe))
            }
        }
        let track = ProbeTrack(segments, noise: 1, sport: .windsurfing)
        let selection = try SessionSelection(session: track.session())
        #expect(selection.windsurfAnalysis(windFromDegreesTrue: 180)?.estimatedGybeCount == 3)
        #expect(selection.windsurfAnalysis()?.estimatedGybeCount == 3)
    }

    @Test func aKnownWindKeepsAWindsurfTackOutOfTheGybes() throws {
        // Legs 320° and 040° at 9 m/s, a tack through north with a dip to 7 m/s.
        let track = ProbeTrack(
            [.leg(320, 9, 70), .leg(320, 7, 5, to: 400, toSpeed: 7), .leg(40, 9, 70)], noise: 0, sport: .windsurfing)
        let selection = try SessionSelection(session: track.session())
        #expect(selection.windsurfAnalysis(windFromDegreesTrue: 0)?.estimatedGybeCount == 0)
        // Without a direction the turns at one end are assumed to be gybes (a limit).
        #expect(selection.windsurfAnalysis()?.estimatedGybeCount == 1)
    }

    // MARK: Independent review regressions

    /// Review 1: a beat, a run and a broad reach fit a 097.5° axis by 19 % more time; the
    /// 85 % cutoff kept the one tack from voting, so the axis was 90° off at 1.0.
    @Test func aTackOutvotesAnAxisThatOnlyTheCoursesPrefer() throws {
        let track = ProbeTrack([
            .leg(315, 2.5, 300), .turn(315, 405, 2.5, label: .tack), .leg(45, 2.5, 600),
            .leg(45, 2.5, 15, to: 150), .leg(150, 3.5, 400), .leg(150, 3.5, 15, to: 250), .leg(250, 3, 300),
        ])
        let analysis = try SessionSelection(session: track.session()).sailingAnalysis()
        let estimate = try #require(analysis.estimate)
        #expect(CourseHistogram.axisDifference(estimate.fromDegrees, 0) <= 10, "\(estimate.fromDegrees)")
        #expect(estimate.axisConfidence < 0.7)
        track.expectMatches(analysis.maneuvers)
        try track.expectLiveMatches(analysis)
    }

    /// Review 2: one tack in 000°, then two in 060°. The lone first sample was ignored and
    /// the 060° regime held back over it, so session detail lost the tack live counted.
    @Test func aLoneTackBeforeAShiftKeepsTheStartingWind() throws {
        let track = ProbeTrack([
            .leg(315, 2.5, 90), .turn(315, 405, 2.5, label: .tack), .leg(45, 2.5, 90),
            .leg(45, 2.5, 20, to: 105), .leg(105, 2.5, 90), .turn(105, 15, 2.5, label: .tack), .leg(15, 2.5, 90),
            .turn(15, 105, 2.5, label: .tack), .leg(105, 2.5, 90),
        ])
        let user = try SessionSelection(session: track.session()).sailingAnalysis(windFromDegreesTrue: 0)
        track.expectMatches(user.maneuvers)
        let analysis = try SessionSelection(session: track.session()).sailingAnalysis()
        track.expectMatches(analysis.maneuvers, checkTypes: false)
        try track.expectLiveMatches(analysis)
    }

    /// Review 3: without a wind estimate every refresh rescanned the whole history for
    /// turns (quadratic over a long passage).
    @Test func aPassageWithoutAnEstimateScansLinearly() {
        var tracker = SailingTracker()
        let count = 8 * 3600
        for t in 0..<count { tracker.ingest(t: Double(t), speed: 3, course: 90, courseAccuracy: nil) }
        tracker.finish(at: Double(count))
        #expect(tracker.wind == nil)
        // Each 10 s refresh looks back a minute; the stop scans everything once.
        #expect(tracker.scannedObservations <= 10 * count, "\(tracker.scannedObservations)")
    }

    /// Review 4: a reach 15° from a beat leg pulled that leg's mean past the 115° limit,
    /// so the beat 315°/065° (wind 010°) gave no estimate.
    @Test func aReachNearABeatLegDoesNotPullItsMean() throws {
        var histogram = CourseHistogram()
        histogram.add(course: 315, seconds: 300)
        histogram.add(course: 65, seconds: 300)
        let beat = try #require(histogram.windEstimate())
        histogram.add(course: 80, seconds: 700)
        let estimate = try #require(histogram.windEstimate())
        #expect(abs(GPSFilter.signedDifference(from: beat.fromDegrees, to: estimate.fromDegrees)) < 0.001)
        #expect(estimate.legCourses.map { $0.rounded() } == [65, 315])
    }

    /// Review 5: a forecast of 000° agreed (within 60°) with both 000° and 055°, and the
    /// axis with more time won although the forecast matched the other exactly.
    @Test func aPriorPrefersTheAxisItMatches() throws {
        var histogram = CourseHistogram()
        for (course, seconds) in [(315.0, 120.0), (45, 120), (10, 600), (100, 600)] {
            histogram.add(course: course, seconds: seconds)
        }
        let estimate = try #require(histogram.windEstimate(prior: 0))
        #expect(estimate.side == .resolvedByPrior)
        #expect(abs(GPSFilter.signedDifference(from: 0, to: estimate.fromDegrees)) < 1, "\(estimate.fromDegrees)")
        let far = try #require(histogram.windEstimate(prior: 50))
        #expect(abs(GPSFilter.signedDifference(from: 55, to: far.fromDegrees)) < 1)
    }

    // MARK: Independent re-check regressions

    /// Re-check 1: a mark rounding 015°→105° with a dip, between 45 s legs, confirmed
    /// itself as a 060° shift through the histogram's 060° axis and counted as a tack,
    /// although the user entered 000°.
    @Test func aDippingRoundingDoesNotShiftAUserWind() throws {
        let track = ProbeTrack([
            .leg(315, 2.5, 90), .turn(315, 405, 2.5, label: .tack), .leg(45, 2.5, 45), .leg(45, 2.5, 20, to: 15),
            .leg(15, 2.5, 45), .turn(15, 105, 2.5), .leg(105, 2.5, 45),
        ])
        let analysis = try SessionSelection(session: track.session()).sailingAnalysis(windFromDegreesTrue: 0)
        track.expectMatches(analysis.maneuvers)
        #expect(analysis.windTrace?.points.isEmpty == true)
    }

    /// Re-check 2: live switched axes on leg time alone, so a tack's vote that chose the
    /// 000° axis after the session could not move the live 097.5° axis before the stop.
    @Test func liveFollowsATackThatOutvotesTheLegTime() throws {
        let track = ProbeTrack([
            .leg(45, 2.5, 600), .leg(45, 2.5, 15, to: 150), .leg(150, 3.5, 400), .leg(150, 3.5, 15, to: 250),
            .leg(250, 3, 300), .leg(250, 3, 20, to: 45), .leg(45, 2.5, 60), .turn(45, -45, 2.5, label: .tack),
            .leg(315, 2.5, 300),
        ])
        let analysis = try SessionSelection(session: track.session()).sailingAnalysis()
        #expect(analysis.estimate.map { CourseHistogram.axisDifference($0.fromDegrees, 0) <= 10 } == true)
        track.expectMatches(analysis.maneuvers, checkTypes: false)
        var engine = SessionEngine(sport: .sailing)
        engine.ingest(.event(SessionEvent(t: 0, type: .start)))
        for fix in track.fixes { engine.ingest(.gps(fix)) }
        // Before the stop.
        let live = try #require(engine.snapshot.sailing)
        #expect(live.wind.map { CourseHistogram.axisDifference($0.fromDegrees, 0) <= 10 } == true)
        #expect(live.maneuverCount == 1)
    }

    /// Re-check 3: a 30° forecast cutoff dropped the axis 1,200 s of legs back for a
    /// 70 s pair that matched a forecast of 000°.
    @Test func aPriorDoesNotOverruleMuchStrongerLegs() throws {
        var histogram = CourseHistogram()
        for (course, seconds) in [(315.0, 35.0), (45, 35), (355, 600), (85, 600)] {
            histogram.add(course: course, seconds: seconds)
        }
        let estimate = try #require(histogram.windEstimate(prior: 0))
        #expect(estimate.side == .resolvedByPrior)
        #expect(abs(GPSFilter.signedDifference(from: 40, to: estimate.fromDegrees)) < 1, "\(estimate.fromDegrees)")
        #expect(estimate.axisConfidence > 0.5)
    }

    /// Re-check 5: the prior weight fell to 0 at 60° and was then floored at 0.01, not the
    /// documented linear ramp to 0.01 at 60°, so a 55°-off axis with 11 times the time lost.
    @Test func thePriorWeightFallsLinearlyTo60Degrees() throws {
        var histogram = CourseHistogram()
        for (course, seconds) in [(315.0, 100.0), (45, 100), (10, 1100), (100, 1100)] {
            histogram.add(course: course, seconds: seconds)
        }
        let estimate = try #require(histogram.windEstimate(prior: 0))
        // 2,200 s × (1 − 0.99 × 55 ÷ 60) = 203.5 s beats 200 s at the prior.
        #expect(abs(GPSFilter.signedDifference(from: 55, to: estimate.fromDegrees)) < 1, "\(estimate.fromDegrees)")
    }

    /// Re-check 4: a dipping rounding outvoted the shown axis live, its turn was counted
    /// against that axis and kept at the stop, so live counted 4 where session detail
    /// counted the 3 tacks.
    @Test func aRoundingCountedLiveIsDroppedAtTheStop() throws {
        let track = ProbeTrack([
            .leg(315, 2.5, 300), .leg(315, 2.5, 15, to: 45), .leg(45, 2.5, 300),
            .leg(45, 2.5, 15, to: 135), .leg(135, 3.5, 200), .leg(135, 3.5, 15, to: 45), .leg(45, 2.5, 100),
            .turn(45, 135, 2.5), .leg(135, 3.5, 150), .leg(135, 3.5, 15, to: 45),
            .leg(45, 2.5, 90), .turn(45, -45, 2.5, label: .tack), .leg(315, 2.5, 90),
            .turn(315, 405, 2.5, label: .tack), .leg(45, 2.5, 90), .turn(45, -45, 2.5, label: .tack),
            .leg(315, 2.5, 90),
        ])
        let analysis = try SessionSelection(session: track.session()).sailingAnalysis()
        #expect(analysis.maneuvers.count == 3)
        try track.expectLiveMatches(analysis)
    }

    /// Re-check 6: legs 73° apart gave a live estimate, then legs 57° apart outweighed them
    /// and the whole session gave none. The stop kept the live estimate and its tack, so
    /// live counted 1 where session detail, without a wind, counted none.
    @Test func noEstimateAtTheStopClearsTheLiveWindAndCounts() throws {
        let track = ProbeTrack([
            .leg(323.5, 2.5, 100), .turn(323.5, 396.5, 2.5, label: .tack), .leg(36.5, 2.5, 100),
            .leg(28.5, 2.5, 500), .leg(331.5, 2.5, 500),
        ])
        let analysis = try SessionSelection(session: track.session()).sailingAnalysis()
        #expect(analysis.estimate == nil)
        #expect(analysis.maneuvers.isEmpty)
        try track.expectLiveMatches(analysis)
    }

    // MARK: Live and session detail agree

    @Test func liveAndSessionDetailAgreeOnEveryReviewTrack() throws {
        let tracks: [(String, ProbeTrack)] = [
            ("one-sided beat and run", Self.oneSidedBeatAndRun), ("veer", .veer()),
            ("light air", Self.lightAirBeat(dip: 0.33)), ("dead run", Self.deadRun),
            ("beat", ProbeTrack(SyntheticCourse.beat(windFrom: 30, legs: [70, 85, 60, 95, 75, 80]))),
        ]
        for (name, track) in tracks {
            let analysis = try SessionSelection(session: track.session()).sailingAnalysis()
            try track.expectLiveMatches(analysis, name)
        }
    }
}

/// A 1 Hz track from segments of linearly changing course and Doppler speed, with
/// deterministic course noise and the true maneuvers labelled at their middles.
struct ProbeTrack {
    struct Segment {
        var course: Double
        var speed: Double
        var seconds: Int
        var toCourse: Double?
        var toSpeed: Double?
        var label: EventType?

        static func leg(
            _ course: Double, _ speed: Double, _ seconds: Int, to toCourse: Double? = nil, toSpeed: Double? = nil,
            label: EventType? = nil
        ) -> Segment {
            Segment(course: course, speed: speed, seconds: seconds, toCourse: toCourse, toSpeed: toSpeed, label: label)
        }

        /// A turn at `dip` × `speed` throughout.
        static func turn(
            _ from: Double, _ to: Double, _ speed: Double, dip: Double = 0.5, seconds: Int = 6, label: EventType? = nil
        ) -> Segment {
            Segment(
                course: from, speed: speed * dip, seconds: seconds, toCourse: to, toSpeed: speed * dip, label: label)
        }
    }

    var fixes: [GPSFix] = []
    var labels: [SessionEvent] = []
    var duration = 0.0
    var sport: Sport

    init(_ segments: [Segment], noise: Double = 2, sport: Sport = .sailing) {
        self.sport = sport
        var position = (lat: 10.0, lon: -30.0)
        var random: UInt64 = 0x2545_F491_4F6C_DD1D
        func jitter() -> Double {
            random = random &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return (Double(random >> 11) / Double(1 << 53) * 2 - 1) * noise
        }
        var t = 0.0
        for segment in segments {
            if let label = segment.label {
                labels.append(SessionEvent(t: t + Double(segment.seconds) / 2, type: label))
            }
            for i in 0..<segment.seconds {
                let fraction = Double(i) / Double(max(1, segment.seconds))
                let course = segment.course + ((segment.toCourse ?? segment.course) - segment.course) * fraction
                let speed = segment.speed + ((segment.toSpeed ?? segment.speed) - segment.speed) * fraction
                let reported = GPSFilter.normalize(course + jitter())
                fixes.append(
                    GPSFix(
                        t: t, latitude: position.lat, longitude: position.lon, horizontalAccuracy: 5, speed: speed,
                        course: speed >= 0.3 ? reported : nil))
                position = Geo.destination(lat: position.lat, lon: position.lon, bearing: reported, distance: speed)
                t += 1
            }
        }
        duration = t
    }

    init(_ course: SyntheticCourse) {
        sport = .sailing
        fixes = course.fixes
        labels = course.labels
        duration = course.duration + 1
    }

    /// 4 tacks in 000°, a 60° veer, then 4 tacks in 060°.
    static func veer() -> ProbeTrack {
        func beat(_ wind: Double) -> [Segment] {
            var segments: [Segment] = []
            var side = -1.0
            for leg in 0..<5 {
                segments.append(.leg(wind + side * 45, 2.5, 90))
                if leg < 4 { segments.append(.turn(wind + side * 45, wind - side * 45, 2.5, label: .tack)) }
                side = -side
            }
            return segments
        }
        return ProbeTrack(beat(0) + [.leg(315, 2.5, 20, to: 375)] + beat(60))
    }

    func session() -> RawSession {
        let start = 946_684_800.0
        let meta = RawFormat.Meta(
            sessionId: UUID(), sport: sport, startedAt: start, endedAt: start + duration,
            device: RawFormat.Device(kind: "watch", model: "Synthetic", os: "watchOS"),
            app: RawFormat.App(version: "1.0", build: "test"))
        return RawSession(
            meta: meta, gps: fixes, events: [.init(t: 0, type: .start), .init(t: duration, type: .stop)])
    }

    /// PLAN §5: every labelled maneuver found within 2 s (one-to-one), no false
    /// positives. The type is checked only when the analysis knew the wind's side.
    func expectMatches(
        _ maneuvers: [SailingManeuver], checkTypes: Bool = true, sourceLocation: SourceLocation = #_sourceLocation
    ) {
        var unmatched = maneuvers
        var missed: [Double] = []
        for label in labels {
            if let index = unmatched.firstIndex(where: {
                abs($0.event.t - label.t) <= 2 && (!checkTypes || $0.event.type == label.type)
            }) {
                unmatched.remove(at: index)
            } else {
                missed.append(label.t)
            }
        }
        #expect(missed.isEmpty, "missed labels at \(missed)", sourceLocation: sourceLocation)
        #expect(
            unmatched.isEmpty, "false positives at \(unmatched.map(\.event.t))", sourceLocation: sourceLocation)
    }

    /// The live engine on the same fixes ends with session detail's count and axis.
    func expectLiveMatches(
        _ analysis: SailingAnalysis, _ name: String = "", sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        var engine = SessionEngine(sport: .sailing)
        engine.ingest(.event(SessionEvent(t: 0, type: .start)))
        for fix in fixes { engine.ingest(.gps(fix)) }
        engine.ingest(.event(SessionEvent(t: duration, type: .stop)))
        let live = try #require(engine.snapshot.sailing, sourceLocation: sourceLocation)
        #expect(live.maneuverCount == analysis.maneuvers.count, "\(name)", sourceLocation: sourceLocation)
        switch (live.wind, analysis.windTrace) {
        case (nil, nil): break
        case (let wind?, let trace?):
            let end = trace.fromDegrees(at: duration)
            #expect(
                CourseHistogram.axisDifference(wind.fromDegrees, end) <= 1, "\(name): \(wind.fromDegrees) vs \(end)",
                sourceLocation: sourceLocation)
        default:
            Issue.record(
                "\(name): live wind \(String(describing: live.wind)), post \(String(describing: analysis.windTrace))",
                sourceLocation: sourceLocation)
        }
    }
}
