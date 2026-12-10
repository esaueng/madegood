#if MADEGOOD_VOYAGES
    import Foundation

    /// The speech side of one capture, a seam for tests. The live one is
    /// `LiveSpeechBackend` (Speech and AVAudioEngine).
    @MainActor protocol VoiceLogSpeechBackend: AnyObject {
        associatedtype Analyzer
        associatedtype Input

        /// An analyzer ready for audio: the on-device module, its audio format and the
        /// model, prepared and started. It may suspend, and must not touch the audio session
        /// or the microphone. `partial` gets the transcript so far.
        func prepare(partial: @escaping @MainActor (String) -> Void) async throws -> Analyzer
        /// Starts the microphone feeding `analyzer`, once the session is active. It doesn't
        /// suspend. `interrupted` is called when the audio is taken away or the route changes.
        /// If it throws, it leaves nothing running.
        func startInput(feeding analyzer: Analyzer, interrupted: @escaping @MainActor () -> Void) throws -> Input
        func stopInput(_ input: Input)
        /// The whole transcript, once the input has stopped.
        func finish(_ analyzer: Analyzer) async throws -> String
        func cancel(_ analyzer: Analyzer) async
    }

    /// One spoken entry's capture: prepares the analyzer, then takes the audio session and
    /// the microphone, then gives them back.
    ///
    /// Each `start` gets a generation. Everything it awaits only makes local objects; after
    /// the last await it checks it is still the newest call and only then, without
    /// suspending, activates the session and starts the microphone. So a start that was
    /// cancelled or overtaken while it waited never touches the session, the engine or a
    /// newer start's handles, and cleans up only what it made. Any failure after the
    /// session is activated deactivates it.
    ///
    /// Man overboard and the anchor alarm are read synchronously right before the session is
    /// activated and again right before the microphone starts, so an alarm that started
    /// while the analyzer got ready never has its audio taken, however soon it was noticed.
    @MainActor
    final class VoiceLogCapture<Backend: VoiceLogSpeechBackend> {
        enum CaptureError: Error {
            /// A newer `start` or a `cancel` came while this one was getting ready.
            case superseded
            case notListening
            /// Man overboard or the anchor alarm is active.
            case safety
        }

        private let backend: Backend
        private let session: any VoiceLogAudioSessionControlling
        private let safety: any VoiceLogSafetyMonitoring
        private var generation = 0
        private var analyzer: Backend.Analyzer?
        private var input: Backend.Input?
        private var sessionActive = false

        init(backend: Backend, session: any VoiceLogAudioSessionControlling, safety: any VoiceLogSafetyMonitoring) {
            self.backend = backend
            self.session = session
            self.safety = safety
        }

        var isCapturing: Bool { input != nil }

        func start(
            partial: @escaping @MainActor (String) -> Void, interrupted: @escaping @MainActor () -> Void
        ) async throws {
            generation += 1
            let mine = generation
            await teardown()
            guard mine == generation else { throw CaptureError.superseded }
            let analyzer = try await backend.prepare(partial: partial)
            guard mine == generation else {
                await backend.cancel(analyzer)
                throw CaptureError.superseded
            }
            // No await from here until the microphone runs: no other call can interleave.
            do {
                guard !safety.isActive else { throw CaptureError.safety }
                sessionActive = true
                try session.begin(.capture)
                guard !safety.isActive else { throw CaptureError.safety }
                input = try backend.startInput(feeding: analyzer, interrupted: interrupted)
                self.analyzer = analyzer
            } catch {
                endSession()
                await backend.cancel(analyzer)
                throw error
            }
        }

        /// Stops the microphone, gives the audio back, and returns the transcript.
        func finish() async throws -> String {
            generation += 1
            guard let analyzer else { throw CaptureError.notListening }
            self.analyzer = nil
            if let input {
                self.input = nil
                backend.stopInput(input)
            }
            endSession()
            return try await backend.finish(analyzer)
        }

        /// Stops at once: a start still getting ready finds it is stale and never starts.
        func cancel() async {
            generation += 1
            await teardown()
        }

        private func teardown() async {
            let analyzer = analyzer
            self.analyzer = nil
            if let input {
                self.input = nil
                backend.stopInput(input)
            }
            endSession()
            if let analyzer { await backend.cancel(analyzer) }
        }

        private func endSession() {
            guard sessionActive else { return }
            sessionActive = false
            session.end()
        }
    }
#endif
