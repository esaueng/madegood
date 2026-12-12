import Foundation
import WaterKit
import XCTest

@testable import MadeGood

/// `CueSpeaker`'s hold on the audio session and its deference to alarms (docs/metrics.md,
/// "Spoken cues"), against a fake synthesizer and audio session.
@MainActor
final class CueSpeakerTests: XCTestCase {
    #if DEBUG && targetEnvironment(simulator)
        func testSilentDemoFinishesCuesAndHonorsBlockers() {
            let audio = DemoCueAudio()
            let speaker = CueSpeaker(synthesizer: audio, session: audio) { [unowned self] _ in blockers }
            XCTAssertTrue(speaker.speak("Run one"))
            XCTAssertFalse(speaker.holdsSession)
            XCTAssertTrue(speaker.speak("Turn back", priority: .safety))
            XCTAssertFalse(speaker.holdsSession)
            blockers.manOverboard = true
            XCTAssertFalse(speaker.speak("Run two"))
        }
    #endif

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
        /// Every use of the session, reads included, in order.
        var onUse: ((String) -> Void)?
        var isActive: Bool {
            onUse?("session.isActive")
            return activations > deactivations
        }
        func activate() -> Bool {
            onUse?("session.activate")
            activations += 1
            return true
        }
        func deactivate() {
            onUse?("session.deactivate")
            deactivations += 1
        }
    }

    private let synthesizer = FakeSynthesizer()
    private let session = FakeSession()
    private var blockers = SpokenCueBlockers()
    /// Each read of the blockers (on the watch one reads the audio route, for water lock)
    /// and each use of the audio session, in order.
    private var audioLog: [String] = []

    private func makeSpeaker() -> CueSpeaker {
        session.onUse = { [unowned self] in audioLog.append($0) }
        return CueSpeaker(
            synthesizer: synthesizer, session: session,
            blockers: { [unowned self] _ in
                audioLog.append("blockers")
                return blockers
            })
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

        var engine = SessionEngine(sport: .windsurfing)
        var called: [(callouts: [RunCallout], cue: CueOutcome)] = []
        for fix in Self.twoRunsEndingOnOneFix() {
            engine.ingest(.gps(fix))
            if let runs = cues.update(metrics: engine.snapshot) { called.append(runs) }
        }

        XCTAssertEqual(haptics.events, [.runBest])
        XCTAssertEqual(
            synthesizer.spoken,
            [
                "New top speed and ten second best. Runs 1 and 2, fastest 17.5 knots. Ten second 17.5."
            ])
        // The live banner gets both runs, and knows the sentence was spoken.
        XCTAssertEqual(called.map { $0.callouts.map(\.number) }, [[1, 2]])
        XCTAssertEqual(called.map(\.cue), [.spoken])
    }

    /// Design review CUE-1 and CUE-7: under water lock without headphones the sentence is
    /// held back, the haptic still plays, and the live banner is told why.
    func testRunsUnderWaterLockStillPlayTheHapticAndReportTheMutedCue() throws {
        let speaker = makeSpeaker()
        let haptics = HapticLog()
        var settings = SportSettings.standard(for: .windsurfing)
        settings.spokenCues.runCallouts = true
        var cues = try XCTUnwrap(
            SessionCues(
                sport: .windsurfing, settings: settings, speaker: speaker, haptic: { haptics.events.append($0) }))
        blockers.speakerUnavailable = true

        var engine = SessionEngine(sport: .windsurfing)
        var called: [(callouts: [RunCallout], cue: CueOutcome)] = []
        for fix in Self.twoRunsEndingOnOneFix() {
            engine.ingest(.gps(fix))
            if let runs = cues.update(metrics: engine.snapshot) { called.append(runs) }
        }

        XCTAssertEqual(haptics.events, [.runBest])
        XCTAssertEqual(synthesizer.spoken, [])
        XCTAssertEqual(called.map(\.cue), [.muted(.waterLock)])
    }

    /// Two runs ending on one fix, at 1 Hz along the equator; positions follow the Doppler
    /// speed. Run 1 heads east, run 2 west, and a stop confirms the turn and ends both.
    private static func twoRunsEndingOnOneFix() -> [GPSFix] {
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
        return fixes
    }

    // MARK: Mute state for the live screens (design review CUE-1)

    /// Each blocker sets the observable mute reason, the most urgent wins, and it clears once
    /// the blocker ends.
    func testEachBlockerSetsTheMuteReasonAndItClears() {
        let speaker = makeSpeaker()
        XCTAssertNil(speaker.refreshMuteReason())
        let cases: [(WritableKeyPath<SpokenCueBlockers, Bool>, CueMuteReason)] = [
            (\.countdown, .countdown), (\.manOverboard, .manOverboard), (\.anchorAlarm, .anchorAlarm),
            (\.speakerUnavailable, .waterLock),
        ]
        for (blocker, reason) in cases {
            blockers[keyPath: blocker] = true
            XCTAssertEqual(speaker.refreshMuteReason(), reason)
            XCTAssertEqual(speaker.muteReason, reason)
            blockers[keyPath: blocker] = false
            XCTAssertNil(speaker.refreshMuteReason())
            XCTAssertNil(speaker.muteReason, "\(reason) did not clear")
        }
        // Safety first when several apply.
        blockers = SpokenCueBlockers(countdown: true, manOverboard: true, speakerUnavailable: true)
        XCTAssertEqual(speaker.refreshMuteReason(), .manOverboard)
        blockers.manOverboard = false
        XCTAssertEqual(speaker.refreshMuteReason(), .countdown)
    }

    /// A cue refused by a blocker updates the mute reason; the next cue once it ends clears it
    /// and speaks. What is blocked is unchanged.
    func testSpeakingUpdatesTheMuteReason() {
        let speaker = makeSpeaker()
        blockers.speakerUnavailable = true
        XCTAssertFalse(speaker.speak("Lap 1"))
        XCTAssertEqual(speaker.muteReason, .waterLock)
        XCTAssertEqual(synthesizer.spoken, [])

        blockers.speakerUnavailable = false
        XCTAssertTrue(speaker.speak("Lap 2"))
        XCTAssertNil(speaker.muteReason)
        XCTAssertEqual(synthesizer.spoken, ["Lap 2"])
    }

    func testAPressHoldingCuesCountsAsManOverboard() {
        let speaker = makeSpeaker()
        let inside = speaker.holdingCues { speaker.refreshMuteReason() }
        XCTAssertEqual(inside, .manOverboard)
        XCTAssertNil(speaker.refreshMuteReason())
    }

    /// A lap, distance alert or timed cue reports what became of it: spoken, muted by a
    /// blocker, or not spoken for another reason (the 10 s gap), which is not "muted".
    func testCueOutcomesTellMutedFromOtherDrops() throws {
        let speaker = makeSpeaker()
        var settings = SportSettings(sport: .kayak, reading: { _ in nil })
        settings.spokenCues = SpokenCueSettings(onLap: true, onDistanceAlert: true, everyMinutes: 1)
        var cues = try XCTUnwrap(SessionCues(sport: .kayak, settings: settings, speaker: speaker))
        var engine = SessionEngine(sport: .kayak)
        // The first minute's timed cue, before any blocker, over 10 s before the lap below.
        engine.advance(to: 85)
        XCTAssertEqual(cues.tick(metrics: moving(engine.snapshot), strokes: nil), .spoken)
        synthesizer.queue.removeAll()
        engine.advance(to: 100)

        blockers.speakerUnavailable = true
        XCTAssertEqual(cues.lap(index: 1, metrics: engine.snapshot, strokes: nil), .muted(.waterLock))
        XCTAssertEqual(cues.distanceAlert(1_000, metrics: engine.snapshot, strokes: nil), .muted(.waterLock))
        blockers.speakerUnavailable = false
        XCTAssertEqual(cues.lap(index: 2, metrics: engine.snapshot, strokes: nil), .spoken)
        // Within the 10 s gap, a blocker is not what held it back.
        blockers.anchorAlarm = true
        engine.advance(to: 104)
        XCTAssertEqual(cues.lap(index: 3, metrics: engine.snapshot, strokes: nil), .notSpoken)
        // Past the gap, it is.
        engine.advance(to: 115)
        XCTAssertEqual(cues.lap(index: 4, metrics: engine.snapshot, strokes: nil), .muted(.anchorAlarm))
        // A timed cue with none due says nothing.
        XCTAssertEqual(cues.tick(metrics: moving(engine.snapshot), strokes: nil), .notSpoken)
        // A timed cue due while paused is skipped, as it would be with no blocker: not muted
        // (Sol review finding 3).
        engine.advance(to: 185)
        var paused = engine.snapshot
        paused.pauseState = .manuallyPaused
        XCTAssertEqual(cues.tick(metrics: paused, strokes: nil), .notSpoken)
        // One due while moving is muted.
        engine.advance(to: 245)
        XCTAssertEqual(cues.tick(metrics: moving(engine.snapshot), strokes: nil), .muted(.anchorAlarm))
    }

    private func moving(_ metrics: LiveMetrics) -> LiveMetrics {
        var metrics = metrics
        metrics.pauseState = .moving
        return metrics
    }

    /// Sol review finding 2: a man-overboard press releasing a held fix that passes a distance
    /// alert decided the cue by reading the blockers, which on the watch reads the audio route,
    /// before the mark and its haptic. Inside the hold the cue is now muted at once: no blocker
    /// or route read, no audio session, nothing spoken.
    func testAPressHoldingCuesReadsNoBlockersAndTouchesNoAudio() throws {
        let speaker = makeSpeaker()
        var settings = SportSettings(sport: .kayak, reading: { _ in nil })
        settings.spokenCues = SpokenCueSettings(onLap: true, onDistanceAlert: true)
        var cues = try XCTUnwrap(SessionCues(sport: .kayak, settings: settings, speaker: speaker))
        var engine = SessionEngine(sport: .kayak)
        engine.advance(to: 100)
        let metrics = moving(engine.snapshot)
        blockers.speakerUnavailable = true  // the watch speaker under water lock
        audioLog = []

        // As `SessionController.markManOverboard`: inside the hold the released fixes pass a
        // distance alert (and a lap), then the press marks; the haptic follows the hold.
        var outcomes: [CueOutcome?] = []
        speaker.holdingCues {
            outcomes.append(cues.distanceAlert(1_000, metrics: metrics, strokes: nil))
            outcomes.append(cues.lap(index: 1, metrics: metrics, strokes: nil))
            outcomes.append(speaker.refreshMuteReason().map(CueOutcome.muted))
            audioLog.append("mark")
        }
        audioLog.append("haptic")

        XCTAssertEqual(outcomes, [.muted(.manOverboard), .muted(.manOverboard), .muted(.manOverboard)])
        // No blocker, route or session read before the mark and its haptic.
        XCTAssertEqual(audioLog, ["mark", "haptic"])
        XCTAssertEqual(session.activations, 0)
        XCTAssertEqual(synthesizer.spoken, [])
        // After the press the blockers decide again; the gate recorded nothing, so a lap speaks.
        blockers.speakerUnavailable = false
        XCTAssertEqual(cues.lap(index: 2, metrics: metrics, strokes: nil), .spoken)
    }

    func testAStopBeforeTheCueStartsGivesTheAudioBack() {
        let speaker = makeSpeaker()
        XCTAssertTrue(speaker.speak("2 kilometers"))
        XCTAssertTrue(session.isActive)

        // Man-overboard clears the queued cue before it starts: no cancel is reported.
        speaker.stop()

        XCTAssertFalse(session.isActive, "other audio would stay ducked")
        XCTAssertFalse(speaker.holdsSession)
    }

    func testAnAlarmStartingMidCueCutsItOffAtTheNextWord() {
        let speaker = makeSpeaker()
        XCTAssertTrue(speaker.speak("Lap 2, 1.5 kilometers"))
        synthesizer.onEvent?(.word)
        XCTAssertTrue(synthesizer.isSpeaking)

        blockers.anchorAlarm = true
        synthesizer.onEvent?(.word)

        XCTAssertFalse(synthesizer.isSpeaking)
        XCTAssertFalse(session.isActive)
        XCTAssertFalse(speaker.speak("3 kilometers"))
    }

    func testNoCueStartsWhileCuesAreHeld() async {
        let speaker = makeSpeaker()
        XCTAssertTrue(speaker.speak("1 kilometer"))

        let spokeInside = speaker.holdingCues {
            // A held fix released by a man-overboard press passes a distance alert.
            XCTAssertTrue(speaker.isBlocked)
            return speaker.speak("2 kilometers")
        }

        XCTAssertFalse(spokeInside)
        XCTAssertEqual(synthesizer.spoken, ["1 kilometer"])
        XCTAssertFalse(speaker.isBlocked)
        await waitUntil { !self.session.isActive }
    }

    /// A man-overboard press during a cue: speech stops before the mark, and the audio
    /// session's teardown, which can be slow, waits until after it (#267 re-check).
    func testAHeldPressDoesNotWaitOnTheAudioSession() async {
        let speaker = makeSpeaker()
        XCTAssertTrue(speaker.speak("Lap 3, 2 kilometers"))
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

    /// Review regression (#284): the man-overboard path must never read the audio route.
    /// The turnaround alert asks `isHoldingCues` during a press, which reads no blockers.
    func testHoldingCuesIsKnownWithoutReadingTheAudioRoute() {
        var reads = 0
        let speaker = CueSpeaker(synthesizer: synthesizer, session: session) { [unowned self] _ in
            reads += 1
            return blockers
        }
        XCTAssertFalse(speaker.isHoldingCues)
        speaker.holdingCues {
            XCTAssertTrue(speaker.isHoldingCues)
            // A turnaround alert due inside the press is held back, and a "Turn back" spoken
            // there is dropped before the blockers are read.
            XCTAssertFalse(speaker.speak("Turn back", priority: .safety))
        }
        XCTAssertEqual(reads, 0)
        XCTAssertFalse(speaker.isHoldingCues)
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

    /// Re-check regression (#268): a safety cue followed in the same tick by a timed cue
    /// used to be replaced by it (a new cue cut off the one speaking). The routine cue is
    /// dropped instead.
    func testARoutineCueNeverCutsOffASafetyCue() {
        let speaker = makeSpeaker()
        XCTAssertTrue(speaker.speak("Turn back", priority: .safety))
        XCTAssertFalse(speaker.speak("1 minute, 0.2 kilometers"))
        XCTAssertEqual(synthesizer.queue, ["Turn back"])
        synthesizer.onEvent?(.word)
        XCTAssertFalse(speaker.speak("Lap 2, 1.5 kilometers"))
        XCTAssertEqual(synthesizer.spoken, ["Turn back"])

        // Once it has been said, routine cues speak again.
        synthesizer.queue.removeAll()
        synthesizer.onEvent?(.ended)
        XCTAssertTrue(speaker.speak("2 minutes, 0.4 kilometers"))
        XCTAssertEqual(synthesizer.spoken, ["Turn back", "2 minutes, 0.4 kilometers"])
    }

    /// A safety cue cuts off a routine one that is speaking.
    func testASafetyCueCutsOffARoutineCue() {
        let speaker = makeSpeaker()
        XCTAssertTrue(speaker.speak("2 kilometers, 7.4 kilometers an hour"))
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

    /// Review finding (#286): "Play a sample cue" is off while this device records or counts
    /// down, so a made-up lap never cuts off a live cue.
    func testSampleCueOnlyWhenNotRecording() {
        XCTAssertTrue(SpokenCuesSection.canPlaySample(recorder: .idle, countingDown: false))
        XCTAssertFalse(SpokenCuesSection.canPlaySample(recorder: .idle, countingDown: true))
        XCTAssertFalse(SpokenCuesSection.canPlaySample(recorder: .starting, countingDown: false))
        XCTAssertFalse(
            SpokenCuesSection.canPlaySample(
                recorder: .recording(sessionId: UUID(), startedAt: Date(), sport: .kayak), countingDown: false))
        XCTAssertFalse(SpokenCuesSection.canPlaySample(recorder: .stopping, countingDown: false))
    }
}
