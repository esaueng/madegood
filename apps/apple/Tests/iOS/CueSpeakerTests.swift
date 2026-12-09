import Foundation
import WaterKit
import XCTest

@testable import MadeGood

/// `CueSpeaker`'s hold on the audio session and its deference to alarms (docs/metrics.md,
/// "Spoken cues"), against a fake synthesizer and audio session.
@MainActor
final class CueSpeakerTests: XCTestCase {
    private final class FakeSynthesizer: CueSynthesizer {
        var queue: [String] = []
        var spoken: [String] = []
        var onEvent: ((CueSynthesizerEvent) -> Void)?
        var isSpeaking: Bool { !queue.isEmpty }

        func speak(_ text: String) {
            queue.append(text)
            spoken.append(text)
        }

        /// Like `AVSpeechSynthesizer`, a stop reports nothing synchronously, and nothing at
        /// all for an utterance that had not started.
        func stopNow() { queue.removeAll() }
    }

    private final class FakeSession: CueAudioSession {
        var activations = 0
        var deactivations = 0
        var isActive: Bool { activations > deactivations }
        func activate() -> Bool {
            activations += 1
            return true
        }
        func deactivate() { deactivations += 1 }
    }

    private let synthesizer = FakeSynthesizer()
    private let session = FakeSession()
    private var blockers = SpokenCueBlockers()

    private func makeSpeaker() -> CueSpeaker {
        CueSpeaker(synthesizer: synthesizer, session: session, blockers: { [unowned self] _ in blockers })
    }

    func testAStopBeforeTheCueStartsGivesTheAudioBack() {
        let speaker = makeSpeaker()
        XCTAssertTrue(speaker.speak("2 kilometres"))
        XCTAssertTrue(session.isActive)

        // Man-overboard clears the queued cue before it starts: no cancel is reported.
        speaker.stop()

        XCTAssertFalse(session.isActive, "other audio would stay ducked")
        XCTAssertFalse(speaker.holdsSession)
    }

    func testAnAlarmStartingMidCueCutsItOffAtTheNextWord() {
        let speaker = makeSpeaker()
        XCTAssertTrue(speaker.speak("Lap 2, 1.5 kilometres"))
        synthesizer.onEvent?(.word)
        XCTAssertTrue(synthesizer.isSpeaking)

        blockers.anchorAlarm = true
        synthesizer.onEvent?(.word)

        XCTAssertFalse(synthesizer.isSpeaking)
        XCTAssertFalse(session.isActive)
        XCTAssertFalse(speaker.speak("3 kilometres"))
    }

    func testNoCueStartsWhileCuesAreHeld() async {
        let speaker = makeSpeaker()
        XCTAssertTrue(speaker.speak("1 kilometre"))

        let spokeInside = speaker.holdingCues {
            // A held fix released by a man-overboard press passes a distance alert.
            XCTAssertTrue(speaker.isBlocked)
            return speaker.speak("2 kilometres")
        }

        XCTAssertFalse(spokeInside)
        XCTAssertEqual(synthesizer.spoken, ["1 kilometre"])
        XCTAssertFalse(speaker.isBlocked)
        await waitUntil { !self.session.isActive }
    }

    /// A man-overboard press during a cue: speech stops before the mark, and the audio
    /// session's teardown, which can be slow, waits until after it (#267 re-check).
    func testAHeldPressDoesNotWaitOnTheAudioSession() async {
        let speaker = makeSpeaker()
        XCTAssertTrue(speaker.speak("Lap 3, 2 kilometres"))
        synthesizer.onEvent?(.word)

        var deactivationsDuringPress: Int?
        speaker.holdingCues {
            XCTAssertFalse(synthesizer.isSpeaking, "the cue is silent before the mark")
            deactivationsDuringPress = session.deactivations
        }
        // The mark's haptic plays here, still before the session is given back.
        XCTAssertEqual(deactivationsDuringPress, 0)
        XCTAssertEqual(session.deactivations, 0)

        await waitUntil { self.session.deactivations == 1 }
        XCTAssertEqual(session.deactivations, 1)
        XCTAssertFalse(speaker.holdsSession)
    }

    /// Waits for the main-actor task the speaker queued to run.
    private func waitUntil(
        timeout: Duration = .seconds(2), _ condition: () -> Bool, file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(condition(), "timed out", file: file, line: line)
    }

    func testACancelledCueEndingAfterTheNextOneKeepsTheAudio() {
        let speaker = makeSpeaker()
        XCTAssertTrue(speaker.speak("first"))
        XCTAssertTrue(speaker.speak("second"))
        // The first cue's cancel arrives after the second was queued.
        synthesizer.onEvent?(.ended)
        XCTAssertTrue(session.isActive)
        XCTAssertEqual(session.activations, 1)

        synthesizer.queue.removeAll()
        synthesizer.onEvent?(.ended)
        XCTAssertFalse(session.isActive)
        XCTAssertEqual(session.deactivations, 1)
    }

    /// Re-check regression (#268): a held fix released by `tick()` fires the turnaround
    /// alert, and the timed cue in the same call used to replace "Turn back" (a new cue cut
    /// off the one speaking). In the recorder's order, the routine cue is dropped instead.
    func testARoutineCueNeverCutsOffASafetyCue() {
        let speaker = makeSpeaker()
        XCTAssertTrue(speaker.speak("Turn back", priority: .safety))
        XCTAssertFalse(speaker.speak("1 minute, 0.2 kilometres"))
        XCTAssertEqual(synthesizer.queue, ["Turn back"])
        synthesizer.onEvent?(.word)
        XCTAssertFalse(speaker.speak("Lap 2, 1.5 kilometres"))
        XCTAssertEqual(synthesizer.spoken, ["Turn back"])

        // Once it has been said, routine cues speak again.
        synthesizer.queue.removeAll()
        synthesizer.onEvent?(.ended)
        XCTAssertTrue(speaker.speak("2 minutes, 0.4 kilometres"))
        XCTAssertEqual(synthesizer.spoken, ["Turn back", "2 minutes, 0.4 kilometres"])
    }

    /// A safety cue cuts off a routine one that is speaking.
    func testASafetyCueCutsOffARoutineCue() {
        let speaker = makeSpeaker()
        XCTAssertTrue(speaker.speak("2 kilometres, 7.4 kilometres an hour"))
        synthesizer.onEvent?(.word)
        XCTAssertTrue(speaker.speak("Turn back", priority: .safety))
        XCTAssertEqual(synthesizer.queue, ["Turn back"])
        XCTAssertEqual(speaker.currentPriority, .safety)
    }

    /// The countdown, man-overboard and the anchor alarm still win over a safety cue.
    func testBlockersStillWinOverASafetyCue() {
        let speaker = makeSpeaker()
        blockers.countdown = true
        XCTAssertFalse(speaker.speak("Turn back", priority: .safety))
        blockers.countdown = false

        XCTAssertTrue(speaker.speak("Turn back", priority: .safety))
        blockers.manOverboard = true
        synthesizer.onEvent?(.word)
        XCTAssertFalse(synthesizer.isSpeaking, "man-overboard cuts it off at the next word")
        XCTAssertFalse(session.isActive)

        blockers.manOverboard = false
        let spokeInside = speaker.holdingCues { speaker.speak("Turn back", priority: .safety) }
        XCTAssertFalse(spokeInside)
    }

    /// Re-check 3 regression (#268): a lap cue dropped because "Turn back" was speaking used
    /// to start the 10 s gap anyway, so a lap 6 s later was silenced too. Only a cue the
    /// speaker actually spoke starts the gap.
    func testACueDroppedForASafetyCueDoesNotSilenceTheNextOne() throws {
        let speaker = makeSpeaker()
        var settings = SportSettings(sport: .kayak, reading: { _ in nil })
        settings.spokenCues = SpokenCueSettings(onLap: true)
        var cues = try XCTUnwrap(SessionCues(sport: .kayak, settings: settings, speaker: speaker))
        var engine = SessionEngine(sport: .kayak)
        engine.advance(to: 100)

        XCTAssertTrue(speaker.speak("Turn back", priority: .safety))
        cues.lap(index: 1, metrics: engine.snapshot, strokes: nil)
        XCTAssertEqual(synthesizer.spoken, ["Turn back"])

        synthesizer.queue.removeAll()
        synthesizer.onEvent?(.ended)
        engine.advance(to: 106)
        cues.lap(index: 2, metrics: engine.snapshot, strokes: nil)
        XCTAssertEqual(synthesizer.spoken.count, 2)
        XCTAssertTrue(synthesizer.spoken.last?.hasPrefix("Lap 2") == true, "\(synthesizer.spoken)")
        // A cue it did speak still starts the gap.
        synthesizer.queue.removeAll()
        synthesizer.onEvent?(.ended)
        engine.advance(to: 110)
        cues.lap(index: 3, metrics: engine.snapshot, strokes: nil)
        XCTAssertEqual(synthesizer.spoken.count, 2)
    }

    func testStopWithNothingSpokenLeavesTheSessionAlone() {
        let speaker = makeSpeaker()
        speaker.stop()
        XCTAssertEqual(session.activations, 0)
        XCTAssertEqual(session.deactivations, 0)
    }
}
