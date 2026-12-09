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

    private final class HapticLog {
        var events: [Haptics.Event] = []
    }

    /// Review regression (#270): a stop that confirms a pending turn also ends the run after
    /// it, so two runs end on one fix. The newer one was dropped by the gate's 10 s gap; now
    /// one haptic (the best one, as either run set a best) and one sentence naming both.
    func testTwoRunsEndingOnOneFixAreOneSentenceAndTheLatestIsSaid() throws {
        let speaker = makeSpeaker()
        let haptics = HapticLog()
        var settings = SportSettings.standard(for: .windsurfing)
        settings.spokenCues.runCallouts = true
        var cues = try XCTUnwrap(
            SessionCues(
                sport: .windsurfing, settings: settings, speaker: speaker, haptic: { haptics.events.append($0) }))

        // 1 Hz along the equator; positions follow the Doppler speed.
        let metresPerDegree = Geo.earthRadius * .pi / 180
        var fixes: [GPSFix] = []
        var x = 0.0
        func add(_ speed: Double, course: Double, reportsCourse: Bool = true) {
            if let previous = fixes.last?.speed { x += (course == 90 ? 1 : -1) * (previous + speed) / 2 }
            fixes.append(
                GPSFix(
                    t: Double(fixes.count), latitude: 0, longitude: x / metresPerDegree, horizontalAccuracy: 5,
                    speed: speed, course: reportsCourse ? course : nil))
        }
        for i in 0..<20 { add(min(8, 2 + 2 * Double(i)), course: 90) }  // run 1: east at 8 m/s
        add(8, course: 270)  // 20 s: turning west, which the next reliable course would confirm
        for _ in 0..<13 { add(9, course: 270, reportsCourse: false) }  // run 2: 9 m/s, no course
        add(4, course: 270, reportsCourse: false)
        add(0.5, course: 270)  // 35 s: the stop confirms the turn and ends run 2 too

        var engine = SessionEngine(sport: .windsurfing)
        for fix in fixes {
            engine.ingest(.gps(fix))
            cues.update(metrics: engine.snapshot)
        }

        XCTAssertEqual(haptics.events, [.runBest])
        XCTAssertEqual(synthesizer.spoken, ["New best. Runs 1 and 2, best 17.5 knots. Ten second best 17.5."])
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

    func testStopWithNothingSpokenLeavesTheSessionAlone() {
        let speaker = makeSpeaker()
        speaker.stop()
        XCTAssertEqual(session.activations, 0)
        XCTAssertEqual(session.deactivations, 0)
    }
}
