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
        // The live screens' `.onChange(of: recorder.distanceAlert)`, on their next update
        // (`testTheLiveScreensPlayTheDistanceAlertThroughTheSharedHandler` checks the wiring).
        now += 0.1
        SessionRecorder.DistanceAlertEvent.changed(to: alert, haptics: gate)
        XCTAssertEqual(played, [.manOverboard])
        // Without a press, the same handler plays the alert.
        now += HapticGate.guardWindow
        manOverboard.clear()
        XCTAssertFalse(manOverboard.isActive)
        SessionRecorder.DistanceAlertEvent.changed(to: alert, haptics: gate)
        SessionRecorder.DistanceAlertEvent.changed(to: nil, haptics: gate)
        XCTAssertEqual(played, [.manOverboard, .distanceAlert])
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

    /// The turnaround alert's "Turn back" is a safety haptic (#273): inside the guard window
    /// after another safety haptic it still plays at once, never dropped as routine, and it
    /// starts a guard window of its own.
    func testTurnBackPlaysInsideTheGuardWindowAfterAnotherSafetyHaptic() {
        let gate = makeGate()
        gate.play(.anchorAlarm)
        now += 1
        XCTAssertTrue(gate.isHoldingRoutine)
        XCTAssertTrue(gate.play(.turnBack))
        // While man overboard is active too (the recorder holds the alert back then, but the
        // gate never drops it).
        safetyActive = true
        now += 0.5
        XCTAssertTrue(gate.play(.turnBack))
        safetyActive = false
        now += HapticGate.guardWindow - 0.1
        XCTAssertFalse(gate.play(.distanceAlert))
        now += 0.1
        XCTAssertTrue(gate.play(.distanceAlert))
        XCTAssertEqual(played, [.anchorAlarm, .turnBack, .turnBack, .distanceAlert])
    }

    func testAPressWithoutAMarkOrSafetyHapticLeavesRoutineHapticsAlone() {
        let gate = makeGate()
        gate.holdingRoutine {}
        XCTAssertTrue(gate.play(.distanceAlert))
    }

    func testOnlyManOverboardTheAnchorAlarmAndTheTurnaroundAlertAreSafety() {
        let safety: [Haptics.Event] = [.manOverboard, .manOverboardRefused, .anchorAlarm, .turnBack, .headingBack]
        let routine: [Haptics.Event] = [
            .countdownStarted, .countdownMinute, .countdownSecond, .sync, .recordingStarted, .paused, .resumed, .lap,
            .distanceAlert, .mark, .overTheLine, .runEnd, .runBest, .personalRecord, .failure, .targetLow, .targetHigh,
            .targetBack, .layline, .routeWarning, .routeArrival,
        ]
        XCTAssertTrue(safety.allSatisfy { $0.priority == .safety })
        XCTAssertTrue(routine.allSatisfy { $0.priority == .routine })
    }

    /// Review of #304: the record alert played a second tap 350 ms after the first, from a
    /// task that only asked the gate again. A man-overboard haptic 100 ms after the first tap,
    /// cleared by the time the task resumed after the guard window, let it play. The record
    /// alert is one routine haptic now: nothing plays after the one the gate allowed.
    func testAPersonalRecordPlaysOnceAndNothingFollowsAManOverboardHaptic() async throws {
        let gate = makeGate()
        XCTAssertTrue(gate.play(.personalRecord))
        now += 0.1
        XCTAssertTrue(gate.play(.manOverboard))
        // The mark is cleared and the guard window is over.
        now += HapticGate.guardWindow + 1
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(played, [.personalRecord, .manOverboard])
    }

    // MARK: Every haptic goes through the gate

    /// The app's sources, from this file's path: Tests/iOS/ → apps/apple.
    private static let appleRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private static func sources() throws -> [(path: String, text: String)] {
        let fileManager = FileManager.default
        var found: [(String, String)] = []
        for folder in ["App", "Shared", "Watch", "Widgets", "WatchWidgets", "Integrations"] {
            let url = appleRoot.appendingPathComponent(folder)
            guard let walker = fileManager.enumerator(at: url, includingPropertiesForKeys: nil) else { continue }
            for case let file as URL in walker where file.pathExtension == "swift" {
                let path = String(file.path.dropFirst(appleRoot.path.count + 1))
                found.append((path, try String(contentsOf: file, encoding: .utf8)))
            }
        }
        return found
    }

    /// Review of #308: the watch's Pause/Resume and Mark buttons and the Action + Side pause
    /// intent called `WKInterfaceDevice.play` themselves, so a pause could cut off the
    /// man-overboard haptic. Only `Haptics.perform` may touch the Taptic Engine.
    func testNoHapticBypassesTheGate() throws {
        let sources = try Self.sources()
        XCTAssertTrue(sources.contains { $0.path == "Watch/Sources/WatchContentView.swift" }, "sources not found")
        let raw = [
            #"WKInterfaceDevice\s*(\.current\(\))?\s*\.play\s*\("#, #"\.current\(\)\s*\.play\s*\("#,
            "FeedbackGenerator", #"\.sensoryFeedback\s*\("#, "AudioServicesPlay", "kSystemSoundID_Vibrate",
            "CHHapticEngine",
        ].map { try! Regex($0) }
        let bypasses = sources.filter { $0.path != "Shared/Sources/Session/Haptics.swift" }.flatMap { file in
            file.text.split(separator: "\n", omittingEmptySubsequences: false).enumerated().compactMap {
                index, line -> String? in
                let code = line.split(separator: "//", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
                return raw.contains { code.contains($0) } ? "\(file.path):\(index + 1): \(line)" : nil
            }
        }
        XCTAssertEqual(bypasses, [], "play haptics with Haptics.play so HapticGate can drop them")
    }

    /// The Digital Crown's detents are system haptics too, on by default: every
    /// `digitalCrownRotation` turns them off (Sol re-check of #306, the wind picker).
    func testNoDigitalCrownDetentBypassesTheGate() throws {
        let sources = try Self.sources()
        XCTAssertTrue(sources.contains { $0.path == "Watch/Sources/WindwardMarkPage.swift" }, "sources not found")
        var calls = 0
        var bypasses: [String] = []
        for file in sources {
            let text = file.text
            var search = text.startIndex
            while let start = text.range(of: "digitalCrownRotation(", range: search..<text.endIndex) {
                // The call's arguments, up to its closing parenthesis.
                var depth = 1
                var end = start.upperBound
                while end < text.endIndex, depth > 0 {
                    if text[end] == "(" { depth += 1 } else if text[end] == ")" { depth -= 1 }
                    end = text.index(after: end)
                }
                let arguments = text[start.upperBound..<end]
                calls += 1
                if arguments.firstMatch(of: try Regex(#"isHapticFeedbackEnabled:\s*false"#)) == nil {
                    let line = text[..<start.lowerBound].count { $0 == "\n" } + 1
                    bypasses.append("\(file.path):\(line)")
                }
                search = end
            }
        }
        XCTAssertGreaterThan(calls, 0, "the wind picker's crown")
        XCTAssertEqual(bypasses, [], "pass isHapticFeedbackEnabled: false, or play detents through Haptics.play")
    }

    /// Both live screens play a distance alert's haptic through the shared handler the
    /// regression test drives, not by themselves.
    func testTheLiveScreensPlayTheDistanceAlertThroughTheSharedHandler() throws {
        let sources = Dictionary(uniqueKeysWithValues: try Self.sources().map { ($0.path, $0.text) })
        let handler = try Regex(
            #"\.onChange\(of: recorder\??\.distanceAlert\) \{ _, alert in\s*SessionRecorder\.DistanceAlertEvent\.changed\(to: alert\)\s*\}"#
        )
        for path in ["Watch/Sources/WatchContentView.swift", "App/Sources/ContentView.swift"] {
            let text = try XCTUnwrap(sources[path], path)
            XCTAssertEqual(text.matches(of: try Regex(#"\.distanceAlert\)"#)).count, 1, path)
            XCTAssertNotNil(text.firstMatch(of: handler), path)
        }
        let played = sources.values.map { $0.matches(of: try! Regex(#"play\(\.distanceAlert\)"#)).count }
        XCTAssertEqual(played.reduce(0, +), 1, "only DistanceAlertEvent.changed plays the distance alert")
    }
}
