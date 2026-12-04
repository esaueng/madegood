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
    /// the finish summary's max differed from session detail's. Second re-check: so did one
    /// whose main-actor hop ran after the stop's; here the hop never runs.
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

        let inbox = DeliveryInbox<HRSample>()
        _ = await RecorderStop.run(
            finishMotion: {}, releaseHeld: {},
            automaticPauses: { engine.autoPausedIntervals },
            stopWorkout: { _ in
                for reading in late { inbox.post(reading) }
                return true
            },
            ingestDelivered: {
                for reading in inbox.take() where RecorderStop.isUpToTheStop(reading.t, stoppedAt: stop.t) {
                    engine.ingest(.hr(reading))
                }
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
            finishMotion: {}, releaseHeld: {},
            automaticPauses: { engine.autoPausedIntervals },
            stopWorkout: { automaticPauses in
                route = self.route(
                    fixes, endingAt: 100, excluding: WorkoutPause().excludedIntervals(automatic: automaticPauses))
                return true
            },
            ingestDelivered: {},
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
            finishMotion: {}, releaseHeld: { ingest(.event(SessionEvent(t: 99, type: .resume))) },
            automaticPauses: { engine.autoPausedIntervals },
            stopWorkout: { automaticPauses in
                excluded = pause.excludedIntervals(automatic: automaticPauses)
                return true
            },
            ingestDelivered: {},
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

    /// Second re-check: a fix stamped before the stop reached the main actor while the
    /// workout was ending, after the forced release, and the hold kept it for motion. The
    /// stop then queued behind it, and the engine never finished. Third re-check: the test
    /// now also has a fix whose hop never runs, read from the inbox.
    func testAFixDeliveredWhileTheWorkoutEndsReachesTheEngineBeforeTheStop() async {
        let fixes = Self.fixes(seconds: 100) { _ in 2 }
        let stop = SessionEvent(t: 100, type: .stop)
        var engine = SessionEngine(sport: .kayak)
        for fix in fixes.prefix(99) { engine.ingest(.gps(fix)) }
        enum Held {
            case fix(GPSFix)
            case event(SessionEvent)
        }
        var hold = FixHold<Held>()
        let inbox = DeliveryInbox<GPSFix>()
        // Motion is analyzed to 97 s, so the hold keeps fixes from 99 s until forced.
        func release(force: Bool) {
            for item in hold.release(motionTime: 97, now: 100, force: force) {
                switch item {
                case .fix(let fix): engine.ingest(.gps(fix))
                case .event(let event): engine.ingest(.event(event))
                }
            }
        }
        // As `SessionRecorder.ingestDeliveredFixes`.
        func ingestDelivered() {
            for fix in inbox.take() {
                hold.hold(.fix(fix), at: fix.t)
                release(force: false)
            }
        }

        _ = await RecorderStop.run(
            finishMotion: {},
            releaseHeld: {
                ingestDelivered()
                release(force: true)
            },
            automaticPauses: { engine.autoPausedIntervals },
            stopWorkout: { _ in
                // The 99 s fix's hop runs now, and the hold keeps it; the 100 s fix's never does.
                inbox.post(fixes[99])
                ingestDelivered()
                inbox.post(fixes[100])
                return true
            },
            ingestDelivered: {},
            ingestStop: {
                // As `SessionRecorder.ingest`: an event waits behind held fixes.
                if hold.isEmpty { engine.ingest(.event(stop)) } else { hold.hold(.event(stop), at: stop.t) }
            })

        let detail = SessionReplay(
            track: Track(sessionId: UUID(), sport: .kayak, startedAt: Date(), gps: fixes, events: [stop]))
        XCTAssertTrue(hold.isEmpty)
        XCTAssertTrue(engine.snapshot.isFinished)
        XCTAssertEqual(detail.metrics.acceptedFixes, fixes.count)
        XCTAssertEqual(engine.snapshot.acceptedFixes, detail.metrics.acceptedFixes)
        XCTAssertEqual(engine.snapshot.distance, detail.metrics.distance, accuracy: 1e-9)
    }

    /// Third re-check: the workout's delegate wrote a reading and then posted it to the inbox,
    /// so a stop that read the inbox in between, while the delegate was suspended, missed a
    /// reading the recording kept. Fourth re-check: so did one still reading its sample. The
    /// gate closes only after a callback in progress has read, written and posted its line.
    func testClosingTheHeartRateGateWaitsForAReadingBeingDelivered() {
        checkCloseWaits(suspendedWhileMaking: false)
        checkCloseWaits(suspendedWhileMaking: true)
    }

    private func checkCloseWaits(suspendedWhileMaking: Bool) {
        let written = DeliveryInbox<Int>()
        let inbox = DeliveryInbox<Int>()
        let suspended = DispatchSemaphore(value: 0)
        let proceed = DispatchSemaphore(value: 0)
        let sent = DispatchSemaphore(value: 0)
        let closing = DispatchSemaphore(value: 0)
        let closed = DispatchSemaphore(value: 0)
        let gate = DeliveryGate<Int> { line in
            written.post(line)
            if !suspendedWhileMaking {
                // The delegate is suspended between the recording and the inbox.
                suspended.signal()
                proceed.wait()
            }
            inbox.post(line)
        }
        DispatchQueue.global().async {
            gate.send(making: {
                if suspendedWhileMaking {
                    // The delegate is suspended while it reads HealthKit's statistics.
                    suspended.signal()
                    proceed.wait()
                }
                return 170
            })
            sent.signal()
        }
        suspended.wait()
        DispatchQueue.global().async {
            closing.signal()
            gate.close()
            closed.signal()
        }
        closing.wait()
        let closedEarly = closed.wait(timeout: .now() + 0.2) == .success
        XCTAssertFalse(closedEarly)
        proceed.signal()
        if !closedEarly { closed.wait() }
        // What the stop reads once the workout has stopped is what the recording has.
        XCTAssertEqual(inbox.take(), [170])
        XCTAssertEqual(written.take(), [170])
        sent.wait()
        // A reading after the close goes nowhere.
        XCTAssertFalse(gate.send(180))
        XCTAssertEqual(written.take(), [])
        XCTAssertEqual(inbox.take(), [])
    }

    func testFixesAndHeartRateAfterTheStopAreLeftOut() {
        XCTAssertTrue(RecorderStop.isUpToTheStop(500, stoppedAt: nil))
        XCTAssertTrue(RecorderStop.isUpToTheStop(100, stoppedAt: 100))
        XCTAssertFalse(RecorderStop.isUpToTheStop(100.1, stoppedAt: 100))
    }

    func testTheInboxGivesEachLineOnceInOrder() {
        let inbox = DeliveryInbox<Int>()
        inbox.post(1)
        inbox.post(2)
        XCTAssertEqual(inbox.take(), [1, 2])
        XCTAssertEqual(inbox.take(), [])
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
