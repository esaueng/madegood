import Foundation
import HealthKit
import WaterKit
import XCTest

@testable import MadeGood

/// The end of a recording, as `SessionRecorder.stop()` runs it through `RecorderStop`, with
/// the real engine and the workout's route filter in place of the sensors and HealthKit.
@MainActor
final class RecorderStopTests: XCTestCase {
    private let start = 1_000.0

    /// Re-check: the engine read the stop before HealthKit's collection ended, so a heart-rate
    /// reading the workout delivered meanwhile went to the recording but not the engine, and
    /// the finish summary's max differed from session detail's.
    func testHeartRateDeliveredWhileTheWorkoutEndsCounts() async {
        let fixes = Self.fixes(seconds: 100) { _ in 2 }
        let earlier = stride(from: 0.0, through: 90, by: 10).map { HRSample(t: $0, bpm: 120) }
        // Delivered while `endCollection` runs: one taken before the stop, one after it.
        let late = [HRSample(t: 99.9, bpm: 170), HRSample(t: 100.5, bpm: 180)]
        let stop = SessionEvent(t: 100, type: .stop)
        var engine = SessionEngine(sport: .kayak)
        for sample in (fixes.map(Sample.gps) + earlier.map(Sample.hr)).sorted(by: { $0.t < $1.t }) {
            engine.ingest(sample)
        }

        _ = await RecorderStop.run(
            releaseHeld: {},
            automaticPauses: { engine.autoPausedIntervals },
            stopWorkout: { _ in
                for reading in late where RecorderStop.acceptsHeartRate(at: reading.t, stoppedAt: stop.t) {
                    engine.ingest(.hr(reading))
                }
                return true
            },
            ingestStop: { engine.ingest(.event(stop)) })

        let detail = SessionReplay(
            track: Track(
                sessionId: UUID(), sport: .kayak, startedAt: Date(), gps: fixes, hr: earlier + late, events: [stop]))
        XCTAssertEqual(detail.metrics.heartRateMax, 170)
        XCTAssertEqual(engine.snapshot.heartRateMax, detail.metrics.heartRateMax)
        XCTAssertEqual(engine.snapshot.heartRateAverage, detail.metrics.heartRateAverage)
        XCTAssertEqual(engine.snapshot.elapsed, detail.metrics.elapsed)
    }

    /// Re-check: the route read the automatic pauses after the stop had closed an open
    /// auto-pause at the stop time, so the half-open route filter let a fix at that time in.
    func testAFixAtTheStopInsideAnOpenAutoPauseStaysOutOfTheRoute() async {
        let fixes = Self.fixes(seconds: 100) { $0 < 80 ? 2 : 0.1 }
        var engine = SessionEngine(sport: .kayak)
        for fix in fixes { engine.ingest(.gps(fix)) }
        XCTAssertEqual(engine.snapshot.pauseState, .autoPaused)
        XCTAssertEqual(engine.snapshot.acceptedFixes, fixes.count)

        var route: [Double] = []
        _ = await RecorderStop.run(
            releaseHeld: {},
            automaticPauses: { engine.autoPausedIntervals },
            stopWorkout: { automaticPauses in
                route = self.route(
                    fixes, endingAt: 100, excluding: WorkoutPause().excludedIntervals(automatic: automaticPauses))
                return true
            },
            ingestStop: { engine.ingest(.event(SessionEvent(t: 100, type: .stop))) })

        // The auto-pause is dated back to the first slow fix.
        XCTAssertEqual(engine.autoPausedIntervals.first?.lowerBound, 80)
        XCTAssertEqual(route, fixes.map(\.t).filter { $0 < 80 })
        XCTAssertFalse(route.contains(100))
    }

    /// Re-check: a resume tapped at 99 s and held behind a fix reached HealthKit as an undated
    /// `session.resume()` while stopping, after the workout's end at 100 s. It now ends the
    /// route's pause at the tap and leaves HealthKit's pause to the end of the workout.
    func testAResumeReleasedAtTheStopEndsTheRoutePauseOnly() async {
        let fixes = Self.fixes(seconds: 100) { _ in 2 }
        var engine = SessionEngine(sport: .kayak)
        var pause = WorkoutPause()
        var commands: [HKWorkoutEventType] = []
        var isRecording = true
        func ingest(_ sample: Sample) {
            engine.ingest(sample)
            let update = RecorderStop.workoutPauseUpdate(
                isRecording: isRecording, isStopping: !isRecording, engineFinished: engine.snapshot.isFinished)
            guard update != .none else { return }
            let commandsSession = update == .sessionAndRoute
            pause.update(
                engine.snapshot.pauseState, at: sample.t,
                pause: { if commandsSession { commands.append(.pause) } },
                resume: { if commandsSession { commands.append(.resume) } })
        }
        for fix in fixes {
            ingest(.gps(fix))
            if fix.t == 50 { ingest(.event(SessionEvent(t: 50.5, type: .pause))) }
        }
        // The stop: the resume tapped at 99 s waited behind a held fix.
        isRecording = false
        var excluded: [Range<Double>] = []
        _ = await RecorderStop.run(
            releaseHeld: { ingest(.event(SessionEvent(t: 99, type: .resume))) },
            automaticPauses: { engine.autoPausedIntervals },
            stopWorkout: { automaticPauses in
                excluded = pause.excludedIntervals(automatic: automaticPauses)
                return true
            },
            ingestStop: { ingest(.event(SessionEvent(t: 100, type: .stop))) })

        XCTAssertEqual(commands, [.pause])
        XCTAssertEqual(excluded, [50.5..<99])
        XCTAssertEqual(route(fixes, endingAt: 100, excluding: excluded).filter { $0 > 50 }, [99, 100])
    }

    func testHealthKitFollowsPausesOnlyWhileRecording() {
        typealias Update = RecorderStop.WorkoutPauseUpdate
        let update = RecorderStop.workoutPauseUpdate
        XCTAssertEqual(update(true, false, false), Update.sessionAndRoute)
        XCTAssertEqual(update(false, true, false), Update.routeOnly)
        XCTAssertEqual(update(false, true, true), Update.none)
        XCTAssertEqual(update(false, false, false), Update.none)
    }

    func testHeartRateAfterTheStopIsLeftOut() {
        XCTAssertTrue(RecorderStop.acceptsHeartRate(at: 500, stoppedAt: nil))
        XCTAssertTrue(RecorderStop.acceptsHeartRate(at: 100, stoppedAt: 100))
        XCTAssertFalse(RecorderStop.acceptsHeartRate(at: 100.1, stoppedAt: 100))
    }

    /// One fix a second from 0 to `seconds`, east along a parallel at `speed(t)`.
    private static func fixes(seconds: Int, speed: (Double) -> Double) -> [GPSFix] {
        var along = 0.0
        return (0...seconds).map { second in
            let t = Double(second)
            if second > 0 { along += speed(t - 1) }
            return GPSFix(
                t: t, latitude: 10, longitude: -30 + along / 109_640, horizontalAccuracy: 5, speed: speed(t), course: 90
            )
        }
    }

    /// The times of the fixes the workout would save in its route.
    private func route(_ fixes: [GPSFix], endingAt end: Double, excluding pauses: [Range<Double>]) -> [Double] {
        let lines = fixes.map {
            RawFormat.GPSLine(ts: start + $0.t, mono: start + $0.t, lat: $0.latitude, lon: $0.longitude, hacc: 5)
        }
        return WorkoutSource.routeLocations(lines[...], startMono: start, endMono: start + end, excluding: pauses)
            .map { $0.timestamp.timeIntervalSince1970 - start }
    }
}
