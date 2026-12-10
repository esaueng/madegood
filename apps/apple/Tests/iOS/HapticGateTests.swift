import Foundation
import WaterKit
import XCTest

@testable import MadeGood

/// `HapticGate` (docs/metrics.md, "Haptic priority"): a routine haptic never cuts off a
/// safety one, against a fake clock and Taptic Engine.
@MainActor
final class HapticGateTests: XCTestCase {
    private var now = 100.0
    private var played: [Haptics.Event] = []
    private var safetyActive = false
    private var defaults: UserDefaults!
    private var suiteName = ""

    override func setUp() async throws {
        suiteName = "HapticGateTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    private func makeGate(isSafetyActive: (@MainActor () -> Bool)? = nil) -> HapticGate {
        HapticGate(
            clock: { [unowned self] in now },
            isSafetyActive: isSafetyActive ?? { [unowned self] in safetyActive },
            player: { [unowned self] in played.append($0) })
    }

    private final class SilentSynthesizer: CueSynthesizer {
        var isSpeaking: Bool { false }
        var onEvent: ((CueSynthesizerEvent) -> Void)?
        func speak(_ text: String) {}
        func stopNow() {}
    }

    private final class NoAudioSession: CueAudioSession {
        func activate() -> Bool { true }
        func deactivate() {}
    }

    // MARK: Regression

    /// Issue #296: a man-overboard press releases a held fix that passes a distance alert.
    /// The watch (and iPhone) live screen plays the distance alert's haptic on its next
    /// update, after the man-overboard haptic, and on the watch a second haptic can cut off
    /// one still playing. Only the man-overboard haptic may play.
    func testAManOverboardPressReleasingADistanceMilestonePlaysOnlyItsHaptic() throws {
        let manOverboard = ManOverboard(defaults: defaults)
        manOverboard.lastKnownPosition = { nil }
        let gate = makeGate(isSafetyActive: { manOverboard.isActive })
        let speaker = CueSpeaker(
            synthesizer: SilentSynthesizer(), session: NoAudioSession(), blockers: { _ in SpokenCueBlockers() })
        // A distance alert every kilometre; the session has 990 m, and the fix held for the
        // motion analysis (`FixHold`) takes it to 1,010 m.
        var tracker = try XCTUnwrap(DistanceAlert(interval: 1_000))
        XCTAssertNil(tracker.update(distance: 990))
        var alert: SessionRecorder.DistanceAlertEvent?

        let result = SessionController.pressManOverboard(
            manOverboard, cues: speaker, haptics: gate,
            releaseHeldFixes: {
                // As `SessionRecorder.applyFix` and `checkDistanceAlert` for the released fix.
                manOverboard.update(ManOverboard.Position(latitude: 10, longitude: -30, at: Date()))
                if let reached = tracker.update(distance: 1_010) {
                    alert = .init(id: tracker.count, distance: reached)
                }
            },
            record: { _ in })

        guard case .marked = result else { return XCTFail("the press should mark the released fix: \(result)") }
        XCTAssertEqual(alert?.distance, 1_000, "the released fix should pass the milestone")
        // As the live screen's `.onChange(of: recorder.distanceAlert)`, on its next update.
        now += 0.1
        if alert != nil { gate.play(.distanceAlert) }
        XCTAssertEqual(played, [.manOverboard])
    }

    // MARK: The gate

    func testASafetyHapticPlaysAtOnceEvenOverARoutineOne() {
        let gate = makeGate()
        XCTAssertTrue(gate.play(.distanceAlert))
        now += 0.05
        XCTAssertTrue(gate.play(.manOverboard))
        now += 0.05
        XCTAssertTrue(gate.play(.anchorAlarm))
        XCTAssertEqual(played, [.distanceAlert, .manOverboard, .anchorAlarm])
    }

    func testRoutineHapticsAreDroppedForTheGuardWindowAndResumeAfter() {
        let gate = makeGate()
        gate.play(.anchorAlarm)
        for offset in [0, 0.5, 1, HapticGate.guardWindow - 0.01] {
            now = 100 + offset
            XCTAssertFalse(gate.play(.lap), "at \(offset) s")
            XCTAssertTrue(gate.isHoldingRoutine)
        }
        now = 100 + HapticGate.guardWindow
        XCTAssertFalse(gate.isHoldingRoutine)
        XCTAssertTrue(gate.play(.targetLow))
        // Dropped, not queued: nothing held back plays late.
        XCTAssertEqual(played, [.anchorAlarm, .targetLow])
    }

    func testEachSafetyHapticRestartsTheGuardWindow() {
        let gate = makeGate()
        gate.play(.manOverboard)
        now += HapticGate.guardWindow - 1
        gate.play(.manOverboardRefused)
        now += 2
        XCTAssertFalse(gate.play(.runEnd))
        now += 1
        XCTAssertTrue(gate.play(.runEnd))
    }

    func testRoutineHapticsAreDroppedWhileManOverboardIsActive() {
        let gate = makeGate()
        safetyActive = true
        now += 3_600
        XCTAssertFalse(gate.play(.distanceAlert))
        XCTAssertFalse(gate.play(.countdownSecond))
        XCTAssertTrue(gate.play(.manOverboard))
        // Cleared: routine haptics resume once the guard after the last safety one is over.
        safetyActive = false
        XCTAssertFalse(gate.play(.lap))
        now += HapticGate.guardWindow
        XCTAssertTrue(gate.play(.lap))
        XCTAssertEqual(played, [.manOverboard, .lap])
    }

    func testRoutineHapticsAreDroppedDuringAPressButSafetyOnesPlay() {
        let gate = makeGate()
        let (routine, safety) = gate.holdingRoutine {
            (gate.play(.runBest), gate.play(.manOverboardRefused))
        }
        XCTAssertFalse(routine)
        XCTAssertTrue(safety)
        XCTAssertEqual(played, [.manOverboardRefused])
    }

    func testAPressWithoutAMarkOrSafetyHapticLeavesRoutineHapticsAlone() {
        let gate = makeGate()
        gate.holdingRoutine {}
        XCTAssertTrue(gate.play(.distanceAlert))
    }

    func testOnlyManOverboardAndTheAnchorAlarmAreSafety() {
        let safety: [Haptics.Event] = [.manOverboard, .manOverboardRefused, .anchorAlarm]
        let routine: [Haptics.Event] = [
            .countdownStarted, .countdownMinute, .countdownSecond, .sync, .recordingStarted, .lap, .distanceAlert,
            .mark, .overTheLine, .runEnd, .runBest, .failure, .targetLow, .targetHigh, .targetBack,
        ]
        XCTAssertTrue(safety.allSatisfy { $0.priority == .safety })
        XCTAssertTrue(routine.allSatisfy { $0.priority == .routine })
    }
}
