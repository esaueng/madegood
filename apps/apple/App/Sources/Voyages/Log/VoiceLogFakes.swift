#if DEBUG && MADEGOOD_VOYAGES
    import Foundation
    import WaterKit

    /// Speech that returns a set transcript, for UI and unit tests (Debug only). UI tests
    /// turn it on with `MADEGOOD_TEST_VOICE`: `ready`, `needsDownload`, `microphoneDenied`
    /// or `unavailable`, and set the words with `MADEGOOD_TEST_VOICE_TRANSCRIPT`.
    @MainActor
    final class FakeVoiceLogTranscriber: VoiceLogTranscribing {
        var state: SpeechReadiness
        var transcript: String
        var microphoneGranted = true
        /// `start` fails, after any suspension: as live capture does when man overboard or
        /// the anchor alarm starts while it gets ready.
        var failToStart = false
        var failToFinish = false
        private(set) var cancelCount = 0
        /// Hold `readiness()` or `start` until `resume()`, as live speech does while it
        /// gets ready, to test what happens meanwhile.
        var suspendReadiness = false
        var suspendStart = false
        var suspendFinish = false
        private var gate: CheckedContinuation<Void, Never>?
        /// Whether the fake microphone is capturing.
        private(set) var isCapturing = false
        /// Takes the audio away, as a call or an alarm would.
        private(set) var interrupt: (@MainActor () -> Void)?

        init(state: SpeechReadiness = .ready, transcript: String) {
            self.state = state
            self.transcript = transcript
        }

        func readiness() async -> SpeechReadiness {
            if suspendReadiness { await withCheckedContinuation { gate = $0 } }
            return state
        }

        var isSuspended: Bool { gate != nil }

        func resume() {
            gate?.resume()
            gate = nil
        }

        func requestMicrophone() async -> Bool {
            state = microphoneGranted ? .ready : .microphoneDenied
            return microphoneGranted
        }

        func downloadAssets(progress: @escaping @MainActor (Double) -> Void) async throws {
            progress(0.5)
            state = .ready
            progress(1)
        }

        func start(
            partial: @escaping @MainActor (String) -> Void, interrupted: @escaping @MainActor () -> Void
        ) async throws {
            if suspendStart { await withCheckedContinuation { gate = $0 } }
            if failToStart { throw CancellationError() }
            isCapturing = true
            interrupt = interrupted
            partial(transcript)
        }

        func finish() async throws -> String {
            isCapturing = false
            if suspendFinish { await withCheckedContinuation { gate = $0 } }
            if failToFinish { throw CancellationError() }
            return transcript
        }

        func cancel() async {
            cancelCount += 1
            isCapturing = false
        }
    }

    /// A deterministic stand-in for the language model: each comma-separated part of the
    /// transcript goes to the field its keyword names, the rest to the note.
    @MainActor
    final class FakeVoiceLogExtractor: VoiceLogExtracting {
        var isAvailable: Bool
        var fail = false

        init(isAvailable: Bool = true) {
            self.isAvailable = isAvailable
        }

        func spans(in transcript: String) async throws -> VoyageLogSpans {
            if fail { throw CancellationError() }
            var spans = VoyageLogSpans()
            var rest: [String] = []
            for part in transcript.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) {
                let lower = part.lowercased()
                if lower.hasPrefix("wind") {
                    spans.windSpeed = part
                    spans.windDirection = part
                } else if lower.hasPrefix("barometer") {
                    spans.barometer = part
                } else if lower.contains("reef") || lower.contains("main") || lower.contains("jib") {
                    spans.sails = part
                } else if lower.hasPrefix("engine") || lower.hasPrefix("motoring") {
                    spans.engine = part
                } else if lower.hasPrefix("course") {
                    spans.course = part
                } else if lower.hasPrefix("sea") {
                    spans.seaState = part
                } else if !part.isEmpty {
                    rest.append(part)
                }
            }
            spans.note = rest.isEmpty ? nil : rest.joined(separator: ", ")
            return spans
        }
    }

    /// Man overboard and the anchor alarm, set by the test.
    @MainActor
    final class FakeVoiceLogSafety: VoiceLogSafetyMonitoring {
        var isActive = false
        private(set) var alert: (@MainActor () -> Void)?
        var isWatching: Bool { alert != nil }

        func watch(_ alert: @escaping @MainActor () -> Void) -> VoiceLogSafetyWatch {
            self.alert = alert
            return VoiceLogSafetyWatch { [weak self] in self?.alert = nil }
        }

        /// A safety event: a man-overboard mark or the anchor alarm.
        func trigger() {
            isActive = true
            alert?()
        }
    }

    /// Spoken cues as a capture sees them.
    @MainActor
    final class FakeVoiceLogCues: VoiceLogCueHolding {
        /// A safety cue is speaking: a capture must wait.
        var speakingSafetyCue = false
        private(set) var holds = 0
        private(set) var begun = 0

        func beginCapture() -> Bool {
            if speakingSafetyCue { return false }
            holds += 1
            begun += 1
            return true
        }

        func endCapture() { holds -= 1 }
    }

    extension VoiceLogComposer {
        /// The UI-test composer when `MADEGOOD_TEST_VOICE` is set (simulator only).
        static func uiTestComposer(position: @escaping @MainActor () -> VoyagePosition?) -> VoiceLogComposer? {
            #if targetEnvironment(simulator)
                let environment = ProcessInfo.processInfo.environment
                guard let mode = environment["MADEGOOD_TEST_VOICE"] else { return nil }
                let state: SpeechReadiness =
                    switch mode {
                    case "needsDownload": .needsDownload
                    case "microphoneDenied": .microphoneDenied
                    case "unavailable": .unavailable
                    default: .ready
                    }
                let transcript = environment["MADEGOOD_TEST_VOICE_TRANSCRIPT"] ?? ""
                let model = environment["MADEGOOD_TEST_VOICE_MODEL"] != "off"
                return VoiceLogComposer(
                    transcriber: FakeVoiceLogTranscriber(state: state, transcript: transcript),
                    extractor: FakeVoiceLogExtractor(isAvailable: model), safety: FakeVoiceLogSafety(),
                    cues: FakeVoiceLogCues(), position: position)
            #else
                return nil
            #endif
        }
    }
#endif
