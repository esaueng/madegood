#if DEBUG && MADEGOOD_VOYAGES  // uses Debug-only demo fixtures
    import AVFAudio
    import Observation
    import WaterKit
    import XCTest

    @testable import MadeGood

    /// The capture's audio session, microphone and analyzer handling, and how it shares the
    /// audio with spoken cues (#292, #310 review).
    @MainActor
    final class VoiceLogCaptureTests: XCTestCase {
        private struct Failure: Error {}

        private final class FakeSession: VoiceLogAudioSessionControlling {
            var beginError: Error?
            /// Runs as the session activates.
            var onBegin: (() -> Void)?
            private(set) var begins = 0
            private(set) var ends = 0
            var isActive: Bool { begins > ends }

            func begin(_ configuration: VoiceLogAudioSession) throws {
                begins += 1
                onBegin?()
                if let beginError { throw beginError }
            }

            func end() { ends += 1 }
        }

        private final class FakeBackend: VoiceLogSpeechBackend {
            final class Analyzer {
                let id: Int
                init(id: Int) { self.id = id }
            }

            final class Input {
                let analyzer: Int
                init(analyzer: Int) { self.analyzer = analyzer }
            }

            var suspendPrepare = false
            var prepareError: Error?
            var startInputError: Error?
            private var gates: [Int: CheckedContinuation<Void, Never>] = [:]
            private(set) var made = 0
            private(set) var cancelled: [Int] = []
            private(set) var running: [Int] = []

            func prepare(partial: @escaping @MainActor (String) -> Void) async throws -> Analyzer {
                made += 1
                let analyzer = Analyzer(id: made)
                if suspendPrepare { await withCheckedContinuation { gates[analyzer.id] = $0 } }
                if let prepareError { throw prepareError }
                return analyzer
            }

            func isWaiting(_ id: Int) -> Bool { gates[id] != nil }

            func resume(_ id: Int) {
                gates.removeValue(forKey: id)?.resume()
            }

            func startInput(feeding analyzer: Analyzer, interrupted: @escaping @MainActor () -> Void) throws -> Input {
                if let startInputError { throw startInputError }
                running.append(analyzer.id)
                return Input(analyzer: analyzer.id)
            }

            func stopInput(_ input: Input) { running.removeAll { $0 == input.analyzer } }

            func finish(_ analyzer: Analyzer) async throws -> String { "analyzer \(analyzer.id)" }

            func cancel(_ analyzer: Analyzer) async { cancelled.append(analyzer.id) }
        }

        private var backend = FakeBackend()
        private var session = FakeSession()
        private var safety = FakeVoiceLogSafety()

        private func capture() -> VoiceLogCapture<FakeBackend> {
            backend = FakeBackend()
            session = FakeSession()
            safety = FakeVoiceLogSafety()
            return VoiceLogCapture(backend: backend, session: session, safety: safety)
        }

        private func start(_ capture: VoiceLogCapture<FakeBackend>) async throws {
            try await capture.start(partial: { _ in }, interrupted: {})
        }

        private func waitUntil(
            _ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line
        ) async {
            for _ in 0..<2_000 {
                if condition() { return }
                await Task.yield()
            }
            XCTFail("Timed out", file: file, line: line)
        }

        // MARK: Stale starts

        /// Leaving while the analyzer gets ready: the session is never activated and the
        /// microphone never starts.
        func testLeavingWhileTheAnalyzerGetsReadyNeverTakesTheAudio() async {
            let capture = capture()
            backend.suspendPrepare = true
            let starting = Task { try await start(capture) }
            await waitUntil { backend.isWaiting(1) }
            await capture.cancel()
            backend.resume(1)
            await assertThrowsAsync(try await starting.value)
            XCTAssertEqual(session.begins, 0)
            XCTAssertTrue(backend.running.isEmpty)
            XCTAssertEqual(backend.cancelled, [1])
            XCTAssertFalse(capture.isCapturing)
        }

        /// An older start that finishes getting ready after a retry has started cleans up only
        /// its own analyzer and never touches the retry's session or microphone.
        func testAStaleStartLeavesARetryAlone() async throws {
            let capture = capture()
            backend.suspendPrepare = true
            let first = Task { try await start(capture) }
            await waitUntil { backend.isWaiting(1) }
            await capture.cancel()
            let retry = Task { try await start(capture) }
            await waitUntil { backend.isWaiting(2) }
            backend.resume(2)
            try await retry.value
            XCTAssertEqual(backend.running, [2])
            XCTAssertEqual(session.begins, 1)

            backend.resume(1)
            await assertThrowsAsync(try await first.value)
            XCTAssertEqual(backend.cancelled, [1])
            XCTAssertEqual(backend.running, [2])
            XCTAssertTrue(session.isActive)
            let transcript = try await capture.finish()
            XCTAssertEqual(transcript, "analyzer 2")
            XCTAssertFalse(session.isActive)
        }

        // MARK: Safety

        /// The anchor alarm starts while the analyzer gets ready, and the analyzer is ready
        /// before anything has told the composer: the capture reads the safety state itself
        /// and never takes the audio (#310 re-check).
        func testAnAlarmThatStartsWhileTheAnalyzerGetsReadyNeverTakesTheAudio() async {
            let capture = capture()
            backend.suspendPrepare = true
            let starting = Task { try await start(capture) }
            await waitUntil { backend.isWaiting(1) }
            safety.isActive = true  // no alert yet
            backend.resume(1)
            do {
                try await starting.value
                XCTFail("Capture started during the anchor alarm")
            } catch {
                XCTAssertEqual(error as? VoiceLogCapture<FakeBackend>.CaptureError, .safety)
            }
            XCTAssertEqual(session.begins, 0)
            XCTAssertTrue(backend.running.isEmpty)
            XCTAssertEqual(backend.cancelled, [1])
            XCTAssertFalse(capture.isCapturing)
        }

        /// An alarm that starts as the session activates stops the capture before the
        /// microphone, and the session is given back.
        func testAnAlarmThatStartsAsTheSessionActivatesStopsBeforeTheMicrophone() async {
            let capture = capture()
            session.onBegin = { [safety] in safety.isActive = true }
            await assertThrowsAsync(try await start(capture))
            XCTAssertEqual(session.begins, 1)
            XCTAssertFalse(session.isActive)
            XCTAssertTrue(backend.running.isEmpty)
            XCTAssertEqual(backend.cancelled, [1])
        }

        @Observable
        final class Flag {
            var on = false
        }

        /// The live watch observes the safety state: it alerts as soon as the state changes,
        /// well before any polling interval, and only once (#310 re-check).
        func testTheLiveSafetyWatchAlertsAsSoonAsTheStateChanges() async {
            let flag = Flag()
            let safety = LiveVoiceLogSafety { flag.on }
            var alerts = 0
            let watch = safety.watch { alerts += 1 }
            for _ in 0..<20 { await Task.yield() }
            XCTAssertEqual(alerts, 0)
            flag.on = true
            XCTAssertTrue(safety.isActive)
            for _ in 0..<20 { await Task.yield() }
            XCTAssertEqual(alerts, 1)
            flag.on = false
            flag.on = true
            for _ in 0..<20 { await Task.yield() }
            XCTAssertEqual(alerts, 1)
            watch.stop()
        }

        func testTheLiveSafetyWatchAlertsAtOnceWhenAlreadyActiveAndStopsWhenStopped() async {
            let flag = Flag()
            flag.on = true
            var alerts = 0
            let active = LiveVoiceLogSafety { flag.on }.watch { alerts += 1 }
            XCTAssertEqual(alerts, 1)
            active.stop()

            let quiet = Flag()
            var stopped = 0
            let watch = LiveVoiceLogSafety { quiet.on }.watch { stopped += 1 }
            watch.stop()
            quiet.on = true
            NotificationCenter.default.post(name: HapticGate.safetyHapticPlayed, object: nil)
            for _ in 0..<20 { await Task.yield() }
            XCTAssertEqual(stopped, 0)
        }

        func testTheLiveSafetyWatchHearsASafetyHaptic() async {
            let flag = Flag()
            var alerts = 0
            let watch = LiveVoiceLogSafety { flag.on }.watch { alerts += 1 }
            NotificationCenter.default.post(name: HapticGate.safetyHapticPlayed, object: nil)
            await waitUntil { alerts == 1 }
            watch.stop()
        }

        // MARK: Failures give the audio back

        func testAnAnalyzerThatFailsToPrepareNeverTakesTheAudio() async {
            let capture = capture()
            backend.prepareError = Failure()
            await assertThrowsAsync(try await start(capture))
            XCTAssertEqual(session.begins, 0)
            XCTAssertFalse(session.isActive)
        }

        /// Any failure after the session is activated deactivates it, so other apps' audio
        /// comes back to full volume.
        func testAFailureAfterActivationGivesTheAudioBack() async {
            let capture = capture()
            backend.startInputError = Failure()
            await assertThrowsAsync(try await start(capture))
            XCTAssertEqual(session.begins, 1)
            XCTAssertFalse(session.isActive)
            XCTAssertEqual(backend.cancelled, [1])

            let failing = self.capture()
            session.beginError = Failure()
            await assertThrowsAsync(try await start(failing))
            XCTAssertEqual(session.ends, 1)
            XCTAssertEqual(backend.cancelled, [1])
            XCTAssertTrue(backend.running.isEmpty)
        }

        func testFinishingAndCancellingGiveTheAudioBack() async throws {
            let capture = capture()
            try await start(capture)
            XCTAssertTrue(session.isActive)
            let transcript = try await capture.finish()
            XCTAssertEqual(transcript, "analyzer 1")
            XCTAssertFalse(session.isActive)
            XCTAssertTrue(backend.running.isEmpty)

            try await start(capture)
            await capture.cancel()
            XCTAssertFalse(session.isActive)
            XCTAssertEqual(backend.cancelled, [2])
        }

        // MARK: Audio session

        /// iOS mutes haptics while recording unless allowed: a man-overboard buzz from the
        /// watch must still play while the iPhone listens.
        func testCaptureKeepsHapticsOnWhileRecording() throws {
            let session = AVAudioSession.sharedInstance()
            try session.setAllowHapticsAndSystemSoundsDuringRecording(false)
            try VoiceLogAudioSession.capture.apply(to: session)
            XCTAssertTrue(session.allowHapticsAndSystemSoundsDuringRecording)
        }

        func testRouteChangesEndCaptureUnlessTheSessionIsStillTheCaptures() {
            let capture = VoiceLogAudioSession.capture
            let cue = VoiceLogAudioSession(
                category: .playback, mode: .voicePrompt, options: [.duckOthers, .interruptSpokenAudioAndMixWithOthers])
            let reported = VoiceLogAudioSession(
                category: .playAndRecord, mode: .measurement, options: [.duckOthers, .defaultToSpeaker, .mixWithOthers])
            XCTAssertTrue(capture.routeChangeEndsCapture(.newDeviceAvailable, now: capture))
            XCTAssertTrue(capture.routeChangeEndsCapture(.oldDeviceUnavailable, now: capture))
            XCTAssertTrue(capture.routeChangeEndsCapture(.noSuitableRouteForCategory, now: capture))
            XCTAssertTrue(capture.routeChangeEndsCapture(.categoryChange, now: cue))
            XCTAssertTrue(capture.routeChangeEndsCapture(.override, now: cue))
            // Activating the capture session can report these itself.
            XCTAssertFalse(capture.routeChangeEndsCapture(.categoryChange, now: reported))
            XCTAssertFalse(capture.routeChangeEndsCapture(.override, now: capture))
            XCTAssertFalse(capture.routeChangeEndsCapture(.routeConfigurationChange, now: capture))
        }

        // MARK: Spoken cues

        private final class FakeSynthesizer: CueSynthesizer {
            var isSpeaking = false
            var onEvent: ((CueSynthesizerEvent) -> Void)?
            private(set) var spoken: [String] = []
            private(set) var stops = 0

            func speak(_ text: String) {
                spoken.append(text)
                isSpeaking = true
            }

            func stopNow() {
                stops += 1
                isSpeaking = false
            }
        }

        private final class FakeCueSession: CueAudioSession {
            private(set) var activations = 0
            private(set) var deactivations = 0
            func activate() -> Bool {
                activations += 1
                return true
            }
            func deactivate() { deactivations += 1 }
        }

        private func speaker(manOverboard: Bool = false) -> (CueSpeaker, FakeSynthesizer, FakeCueSession) {
            let synthesizer = FakeSynthesizer()
            let session = FakeCueSession()
            let speaker = CueSpeaker(
                synthesizer: synthesizer, session: session,
                blockers: { _ in SpokenCueBlockers(manOverboard: manOverboard) })
            return (speaker, synthesizer, session)
        }

        /// Starting to listen while a cue speaks stops it and gives its audio back first, so
        /// it is neither heard over the capture nor transcribed.
        func testStartingCaptureStopsARoutineCueAndGivesBackItsAudio() {
            let (speaker, synthesizer, session) = speaker()
            XCTAssertTrue(speaker.speak("Lap 1"))
            XCTAssertTrue(speaker.beginCapture())
            XCTAssertFalse(synthesizer.isSpeaking)
            XCTAssertEqual(session.deactivations, 1)
            XCTAssertFalse(speaker.holdsSession)
        }

        /// A cue while listening is muted, shown on screen instead, and leaves the session
        /// alone; cues speak again once listening ends.
        func testACueWhileListeningIsMutedAndLeavesTheAudioAlone() {
            let (speaker, synthesizer, session) = speaker()
            XCTAssertTrue(speaker.beginCapture())
            XCTAssertFalse(speaker.speak("Lap 2"))
            XCTAssertEqual(speaker.muteReason, .voiceLog)
            XCTAssertEqual(session.activations, 0)
            XCTAssertTrue(synthesizer.spoken.isEmpty)
            speaker.endCapture()
            XCTAssertNil(speaker.refreshMuteReason())
            XCTAssertTrue(speaker.speak("Lap 3"))
            XCTAssertEqual(session.activations, 1)
        }

        func testASafetyCueIsNotCutOffByListening() {
            let (speaker, synthesizer, _) = speaker()
            XCTAssertTrue(speaker.speak("Turn back", priority: .safety))
            XCTAssertFalse(speaker.beginCapture())
            XCTAssertTrue(synthesizer.isSpeaking)
            XCTAssertNil(speaker.refreshMuteReason())
        }

        func testManOverboardStillShowsAsTheMuteReasonWhileListening() {
            let (speaker, _, _) = speaker(manOverboard: true)
            XCTAssertTrue(speaker.beginCapture())
            XCTAssertEqual(speaker.refreshMuteReason(), .manOverboard)
        }

        /// Any safety haptic tells a listening capture to stop.
        func testASafetyHapticIsAnnounced() {
            let gate = HapticGate(clock: { 0 }, isSafetyActive: { false }, player: { _ in })
            let posted = expectation(forNotification: HapticGate.safetyHapticPlayed, object: nil)
            gate.play(.manOverboard)
            wait(for: [posted], timeout: 1)

            let routine = expectation(forNotification: HapticGate.safetyHapticPlayed, object: nil)
            routine.isInverted = true
            gate.play(.lap)
            wait(for: [routine], timeout: 0.2)
        }
    }

    @MainActor
    private func assertThrowsAsync<T>(
        _ expression: @autoclosure () async throws -> T, file: StaticString = #filePath, line: UInt = #line
    ) async {
        do {
            _ = try await expression()
            XCTFail("Expected an error", file: file, line: line)
        } catch {}
    }
#endif
