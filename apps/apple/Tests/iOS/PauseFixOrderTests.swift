import HealthKit
import WaterKit
import XCTest

@testable import MadeGood

/// #230: a tap on Pause or Resume is read on the main actor at once, while a fix measured
/// before it can still be on its way there. The fix must count on its own side of the tap, as
/// session detail counts it, and the tap must not wait for it.
@MainActor
final class PauseFixOrderTests: XCTestCase {
    /// 1 Hz fixes heading east, faster every second, so a step lost or moved shows.
    private let fixes: [GPSFix] = {
        var along = 0.0
        return (0...130).map { second in
            let speed = 3 + Double(second) / 50
            if second > 0 { along += speed }
            let point = Geo.destination(lat: 0, lon: 0, bearing: 90, distance: along)
            return GPSFix(
                t: Double(second), latitude: point.lat, longitude: point.lon, horizontalAccuracy: 5, speed: speed,
                speedAccuracy: 0.3, course: 90)
        }
    }()

    private func recorder() -> SessionRecorder {
        let recorder = SessionRecorder()
        recorder.startForTesting(
            sport: .sailing, settings: .standard(for: .sailing), records: { [:] }, haptic: { _ in })
        return recorder
    }

    private func detail(_ fixes: [GPSFix], _ events: [SessionEvent]) -> LiveMetrics {
        SessionReplay(track: Track(sessionId: UUID(), sport: .sailing, startedAt: Date(), gps: fixes, events: events))
            .metrics
    }

    private func check(
        _ recorder: SessionRecorder, matches detail: LiveMetrics, file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertEqual(recorder.metrics?.movingTime, detail.movingTime, file: file, line: line)
        XCTAssertEqual(recorder.metrics?.distance, detail.distance, file: file, line: line)
        XCTAssertEqual(recorder.metrics?.acceptedFixes, detail.acceptedFixes, file: file, line: line)
        XCTAssertEqual(recorder.metrics?.maxSpeed2s, detail.maxSpeed2s, file: file, line: line)
        XCTAssertEqual(recorder.metrics?.pauseState, detail.pauseState, file: file, line: line)
    }

    /// The fixes from 99 and 100 s are delivered, and Pause is tapped at 100.4 s before their
    /// hop to the main actor runs.
    func testAPauseThatOvertakesFixesStillCountsThem() {
        let late = recorder()
        for fix in fixes[...98] { late.ingestForTesting(fix) }
        late.deliverForTesting(fixes[99])
        late.deliverForTesting(fixes[100])
        late.userEventForTesting(.pause, at: 100.4)
        // Paused at the tap, before the fixes come.
        XCTAssertEqual(late.metrics?.pauseState, .manuallyPaused)
        XCTAssertEqual(late.metrics?.movingTime, 98)

        late.deliveredFixesArriveForTesting()
        XCTAssertEqual(late.metrics?.movingTime, 100)
        XCTAssertEqual(late.trackPoints.count, 101)
        check(late, matches: detail(Array(fixes[...100]), [SessionEvent(t: 100.4, type: .pause)]))

        // Back to launch and its return speed too: as with the fixes on time.
        let onTime = recorder()
        for fix in fixes[...100] { onTime.ingestForTesting(fix) }
        onTime.userEventForTesting(.pause, at: 100.4)
        for recorder in [late, onTime] { recorder.tickForTesting(at: 101) }
        XCTAssertNotNil(onTime.backToLaunch?.timeHome)
        XCTAssertEqual(late.backToLaunch, onTime.backToLaunch)
    }

    /// The reverse: Resume overtakes fixes from the end of the pause, which stay paused.
    func testAResumeThatOvertakesFixesLeavesThemPaused() {
        let recorder = recorder()
        for fix in fixes[...100] { recorder.ingestForTesting(fix) }
        recorder.userEventForTesting(.pause, at: 100.4)
        for fix in fixes[101...108] { recorder.ingestForTesting(fix) }
        recorder.deliverForTesting(fixes[109])
        recorder.deliverForTesting(fixes[110])
        recorder.userEventForTesting(.resume, at: 110.4)
        XCTAssertEqual(recorder.metrics?.pauseState, .moving)
        recorder.deliveredFixesArriveForTesting()
        XCTAssertEqual(recorder.metrics?.movingTime, 100)
        for fix in fixes[111...] { recorder.ingestForTesting(fix) }
        // 0–100 s and, from the first fix after the resume, 111–130 s.
        XCTAssertEqual(recorder.metrics?.movingTime, 119)
        check(
            recorder,
            matches: detail(fixes, [SessionEvent(t: 100.4, type: .pause), SessionEvent(t: 110.4, type: .resume)]))
    }

    /// The Health route's pause starts at the tap, once, and takes in the fixes the engine
    /// counted: the late one from before it, and none from after it.
    func testTheHealthRouteAgreesWithTheEngine() {
        var engine = SessionEngine(sport: .sailing)
        var pause = WorkoutPause()
        var commands: [HKWorkoutEventType] = []
        var route: [RawFormat.GPSLine] = []
        // As `SessionRecorder.ingestNow` and `applyFix`.
        func ingest(_ sample: Sample) {
            let before = engine.snapshot.acceptedFixes
            engine.ingest(sample)
            pause.update(
                engine.snapshot.pauseState, at: sample.t, pause: { commands.append(.pause) },
                resume: { commands.append(.resume) })
            guard case .gps(let fix) = sample, engine.snapshot.acceptedFixes > before else { return }
            route.append(RawFormat.GPSLine(ts: fix.t, mono: fix.t, lat: fix.latitude, lon: fix.longitude, hacc: 5))
        }
        for fix in fixes[...99] { ingest(.gps(fix)) }
        ingest(.event(SessionEvent(t: 100.4, type: .pause)))
        XCTAssertEqual(commands, [.pause])
        for fix in fixes[100...109] { ingest(.gps(fix)) }
        ingest(.event(SessionEvent(t: 110.4, type: .resume)))
        for fix in fixes[110...] { ingest(.gps(fix)) }

        XCTAssertEqual(commands, [.pause, .resume])
        let excluded = pause.excludedIntervals(automatic: engine.autoPausedIntervals)
        XCTAssertEqual(excluded, [100.4..<110.4])
        let saved = WorkoutSource.routeLocations(route[...], startMono: 0, endMono: 130, excluding: excluded)
            .map(\.timestamp.timeIntervalSince1970)
        XCTAssertEqual(saved, (0...130).map(Double.init).filter { $0 <= 100 || $0 >= 111 })
    }
}
