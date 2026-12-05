import Foundation
import Testing

@testable import WaterKit

/// Regression tests from a real kayak session: strokes were counted while the session was
/// auto-paused (getting in, a stop, carrying the boat) and in the car afterwards, which
/// inflated the count, the average rate and distance per stroke against moving distance.
/// Post-session strokes now count in moving time only (docs/metrics.md "Strokes").
@Suite struct StrokeGatingTests {
    /// GPS shows paddling (0–60 s), a stop (60–100 s, auto-paused 60–99 s), paddling again,
    /// then a car leg from the last slow fix at 142 s. The wrist paddles at 60 spm, except in
    /// the stop, where it makes the irregular movements of the real session's stops (single
    /// cycles 6.5 s apart, never a steady rhythm), and in the car, where it keeps the paddling
    /// rhythm. A steady rhythm is paddling whatever the speed (docs/metrics.md "Moving time and
    /// auto-pause"), so the stop's movements must not be one for the stop to pause.
    static func session(sampleRate: Double = 100) -> (RawSession, PaddleMotionSimulator.Output) {
        let cycle = PaddleMotionSimulator.Segment(duration: 2, strokeRate: 60)
        func rest(_ duration: Double) -> PaddleMotionSimulator.Segment { .init(duration: duration, strokeRate: 0) }
        var simulator = PaddleMotionSimulator(
            sport: .kayak,
            segments: [.init(duration: 58.5, strokeRate: 60), rest(7)]
                + Array(repeating: [cycle, rest(4.5)], count: 5).flatMap { $0 } + [rest(2)]
                + [.init(duration: 100, strokeRate: 60)])
        simulator.seed = 53
        simulator.sampleRate = sampleRate
        let output = simulator.generate()
        let session = RawSession.synthetic(sport: .kayak, duration: 200, speed: Self.speed, motion: output.samples)
        return (session, output)
    }

    static let speed: @Sendable (Double) -> Double = { t in
        switch t {
        case ..<60: 2
        case ..<100: 0
        case ..<140: 2
        case ..<143: 0.2
        default: min(12, 1 + (t - 143))
        }
    }

    @Test(arguments: [100.0, 50.0])
    func strokesCountOnlyInMovingTime(sampleRate: Double) throws {
        let (session, output) = Self.session(sampleRate: sampleRate)
        let selection = try SessionSelection(session: session)
        #expect(selection.replay.autoPausedIntervals == [60...99, 142...Double.infinity])

        let analysis = StrokeAnalysis(session: session, selection: selection)
        let moving = output.cycleTimes.filter { $0 < 60 || (99..<142).contains($0) }
        #expect(abs(analysis.strokeCount - 2 * moving.count) <= 4)
        #expect(analysis.strokes.allSatisfy { $0.t < 60 || (99..<142).contains($0.t) })
        // The detector itself still finds the cycles in the pauses (live counts them), and
        // counts the strokes in moving time as session detail does.
        let paused = output.cycleTimes.count - moving.count
        #expect(paused >= 33)
        let detected = StrokeAnalysis.detect(session: session).strokes
        let detectedMoving = detected.filter { $0.t < 60 || (99..<142).contains($0.t) }
        #expect(abs(detectedMoving.count - 2 * moving.count) <= 4)
        #expect(detected.count - analysis.strokeCount >= 2 * paused - 4)
        // Known limit (docs/metrics.md, Strokes): the stop's single cycles between rests can
        // each count twice, so the detector's total in the stop is not checked from above.
        // The stop is auto-paused, so what the app reports leaves them out.
        #expect(analysis.averageStrokeRate.map { abs($0 - 60) <= 2 } == true)
        let distance = selection.replay.metrics.distance
        #expect(analysis.distancePerStroke.map { abs($0 - distance / Double(analysis.strokeCount)) < 1e-9 } == true)
        // Paddled at 2 m/s and 60 spm: 2 m per stroke.
        #expect(analysis.distancePerStroke.map { abs($0 - 2) < 0.1 } == true)
    }

    /// The watch's live count read the detector's total, so it kept the strokes in
    /// auto-pauses and the car leg that session detail leaves out. Live counting now uses
    /// the engine's auto-paused intervals and ends equal to session detail.
    @Test func liveCountMatchesSessionDetail() throws {
        let (session, output) = Self.session()
        let selection = try SessionSelection(session: session)
        let detail = StrokeAnalysis(session: session, selection: selection)
        let live = LiveRun(session: session)

        #expect(live.engine.autoPausedIntervals == [60...99, 142...Double.infinity])
        #expect(live.liveCount == detail.strokeCount)
        #expect(live.engine.snapshot.movingTime == selection.replay.metrics.movingTime)
        // The detector's own total still has the strokes in the stop and the car.
        let paused = output.cycleTimes.filter { !($0 < 60 || (99..<142).contains($0)) }.count
        #expect(live.builder.detector.snapshot.strokeCount - detail.strokeCount >= 2 * paused - 4)
        let stopped = try #require(live.counts[90])
        let driving = try #require(live.counts[155])
        let parked = try #require(live.counts[199])
        // In the stop, once its auto-pause is confirmed: the strokes before 60 s only.
        #expect(abs(stopped - (live.counts[59] ?? 0)) <= 2)
        #expect(output.cycleTimes.filter { (60..<90).contains($0) }.count >= 4)
        // Before the car leg is confirmed its strokes count; once it is, they are taken back.
        #expect(driving > parked)
        #expect(abs(parked - live.liveCount) <= 2)
    }

    /// Review of #173: one bin width added to 8.0 s rounds into the same bin, so the last
    /// bin was never closed. `finish()` closes the open bin itself, whatever its time, and
    /// only once.
    @Test func finishClosesTheLastBin() {
        for t in [8.0, 0.0, 0.04, 12.36, 3_600.0, 7_199.98] {
            var detector = StrokeDetector(sport: .kayak)
            for offset in [0.08, 0.04, 0.0] {
                detector.ingest(
                    MotionSample(
                        t: t + offset - 0.08, userAcceleration: .zero, gravity: .zero, rotationRate: .zero,
                        attitude: Quaternion(x: 0, y: 0, z: 0, w: 1)))
            }
            let open = detector.processedBins
            detector.finish()
            #expect(detector.processedBins == open + 1, "at \(t) s")
            detector.finish()
            #expect(detector.processedBins == open + 1, "at \(t) s, finished twice")
        }
    }

    @Test func liveCountLeavesOutManualPausesAndIntervalEnds() {
        let cycles = [0.0, 10, 20, 30].map { StrokeDetector.Cycle(t: $0, period: 10, side: nil) }
        // A stroke at an interval's start is out, at its end in, as for session detail.
        #expect(StrokeAnalysis.strokeCount(cycles: cycles, strokesPerCycle: 1, excluding: [10...20]) == 3)
        #expect(StrokeAnalysis.strokeCount(cycles: cycles, strokesPerCycle: 1, excluding: [5...Double.infinity]) == 1)
        // Kayak: each cycle's second stroke half a period later is checked on its own time.
        #expect(StrokeAnalysis.strokeCount(cycles: cycles, strokesPerCycle: 2, excluding: [12...28]) == 5)
        #expect(
            StrokeAnalysis.strokeCount(cycles: cycles, strokesPerCycle: 1, excluding: [], isPaused: { $0 >= 25 }) == 3)
    }

    @Test func replayStatsMatchSessionDetail() throws {
        let (session, _) = Self.session()
        let selection = try SessionSelection(session: session)
        let detail = StrokeAnalysis(session: session, selection: selection)
        let stats = SessionStats(session: session)
        #expect(stats.strokes?.count == detail.strokeCount)
        #expect(stats.strokes?.averageRate == detail.averageStrokeRate)
        #expect(stats.strokes?.distancePerStroke == detail.distancePerStroke)
        #expect(stats.movingDistance == selection.replay.metrics.distance)
        #expect(stats.movingTime == selection.replay.metrics.movingTime)
        #expect(stats.maxSpeed2s.map { abs($0 - 2) < 1e-9 } == true)
    }

    @Test func cuttingPausesOutOfRanges() {
        let ranges = StrokeAnalysis.ranges([0...100], excluding: [10...20, 15...30, 90...120])
        #expect(ranges == [0...10.0.nextDown, 30...90.0.nextDown])
        #expect(StrokeAnalysis.ranges([0...100], excluding: []) == [0...100])
        #expect(StrokeAnalysis.ranges([0...10, 20...30], excluding: [5...25]) == [0...5.0.nextDown, 25...30])
    }

    @Test func autoPausedIntervalsCloseAtCutsAndManualEvents() {
        let events = [
            SessionEvent(t: 10, type: .pause, data: ["auto": true]),
            SessionEvent(t: 20, type: .resume, data: ["auto": true]),
            SessionEvent(t: 30, type: .pause, data: ["auto": true]),
            SessionEvent(t: 50, type: .pause),
            SessionEvent(t: 60, type: .resume),
            SessionEvent(t: 70, type: .pause, data: ["auto": true]),
        ]
        let intervals = SessionReplay.autoPausedIntervals(
            events: events + [SessionEvent(t: 120, type: .stop)], transport: [100...130], removed: [80...90], end: 140)
        #expect(intervals == [10...20, 30...50, 70...80, 100...130])
    }
}
