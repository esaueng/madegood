import Foundation
import HealthKit
import WaterKit
import XCTest

@testable import MadeGood

final class WorkoutSourceTests: XCTestCase {
    func testManualPauseCommandsAndRouteOmitTwentyMinuteShuttle() {
        var pause = WorkoutPause()
        var commands: [HKWorkoutEventType] = []
        pause.update(.manuallyPaused, at: 600, pause: { commands.append(.pause) }, resume: { commands.append(.resume) })
        pause.update(.manuallyPaused, at: 900, pause: { commands.append(.pause) }, resume: { commands.append(.resume) })
        pause.update(.moving, at: 1800, pause: { commands.append(.pause) }, resume: { commands.append(.resume) })
        XCTAssertEqual(commands, [.pause, .resume])
        // A fix from the pause can be delivered after resume. Its timestamp decides.
        let fixes = [-1.0, 1, 599, 600, 1799, 1800, 2399, 2401]
        XCTAssertEqual(routeTimes(fixes, excluding: pause.excludedIntervals(automatic: [])), [1, 599, 1800, 2399])
    }

    func testManualPauseDuringAutoPausePausesHealthAndStopDoesNotResume() {
        var pause = WorkoutPause()
        var pauseTimes: [Double] = []
        pause.update(.autoPaused, at: 30, pause: { pauseTimes.append(30) }, resume: { XCTFail("Unexpected resume") })
        pause.update(
            .manuallyPaused, at: 40, pause: { pauseTimes.append(40) }, resume: { XCTFail("Unexpected resume") })
        XCTAssertEqual(pauseTimes, [40])
        // The engine dates the auto-pause back to the first slow fix at 20.
        let excluded = pause.excludedIntervals(automatic: [20...40])
        XCTAssertEqual(routeTimes([19, 20, 29, 30, 39, 40, 41], excluding: excluded), [19])
    }

    func testAutoPauseOnlyFiltersRouteAndBackdatedResumeRestoresRoutePoints() {
        var pause = WorkoutPause()
        var commands: [HKWorkoutEventType] = []
        pause.update(.autoPaused, at: 30, pause: { commands.append(.pause) }, resume: { commands.append(.resume) })
        pause.update(.moving, at: 53, pause: { commands.append(.pause) }, resume: { commands.append(.resume) })
        XCTAssertTrue(commands.isEmpty)
        let excluded = pause.excludedIntervals(automatic: [20...50])
        XCTAssertEqual(routeTimes([19, 20, 29, 49, 50, 52, 53], excluding: excluded), [19, 50, 52, 53])
    }

    func testOnlyPrimaryFinishesSharedIDAndWritesSyncMetadataFirst() async throws {
        let id = UUID()
        var metadata: [String: Any] = [:]
        var finishCalls = 0
        for type: HKWorkoutSessionType in [.mirrored, .primary] {
            let saved = try await WorkoutSource.finishPrimaryWorkout(
                type: type, sessionID: id,
                addMetadata: { metadata = $0 },
                finish: {
                    XCTAssertEqual(metadata[HKMetadataKeySyncIdentifier] as? String, id.uuidString)
                    XCTAssertEqual(metadata[HKMetadataKeySyncVersion] as? Int, 1)
                    finishCalls += 1
                    return true
                })
            XCTAssertEqual(saved, type == .primary ? true : nil)
            if type == .mirrored { XCTAssertTrue(metadata.isEmpty) }
        }
        XCTAssertEqual(finishCalls, 1)
    }

    func testRouteFiltersPauseAndStopOnMonotonicClockAfterRollback() {
        let fixes = [
            RawFormat.GPSLine(ts: 119, mono: 119, lat: 0, lon: 0, hacc: 5),
            RawFormat.GPSLine(ts: 110, mono: 130, lat: 0, lon: 0, hacc: 5),
            RawFormat.GPSLine(ts: 120, mono: 140, lat: 0, lon: 0, hacc: 5),
            RawFormat.GPSLine(ts: 131, mono: 151, lat: 0, lon: 0, hacc: 5),
        ]
        let locations = WorkoutSource.routeLocations(fixes[...], startMono: 100, endMono: 150, excluding: [20..<40])
        XCTAssertEqual(locations.map { $0.timestamp.timeIntervalSince1970 }, [119, 120])
    }

    func testMetadataFailureDoesNotSaveAnUnidentifiedWorkout() async {
        struct Failure: Error {}
        do {
            _ = try await WorkoutSource.finishPrimaryWorkout(
                type: .primary, sessionID: UUID(),
                addMetadata: { _ in throw Failure() },
                finish: {
                    XCTFail("The builder must not finish without its sync identifier")
                    return true
                })
            XCTFail("Expected the metadata error")
        } catch {
            XCTAssertTrue(error is Failure)
        }
    }

    private func routeTimes(_ times: [Double], excluding pauses: [Range<Double>]) -> [Double] {
        let start = Date(timeIntervalSince1970: 100)
        let fixes = times.map {
            RawFormat.GPSLine(ts: start.timeIntervalSince1970 + $0, lat: 0, lon: 0, hacc: 5)
        }
        let startMono = start.timeIntervalSince1970
        return WorkoutSource.routeLocations(fixes[...], startMono: startMono, endMono: startMono + 2400, excluding: pauses)
            .map { $0.timestamp.timeIntervalSince(start) }
    }
}
