#if MADEGOOD_VOYAGES
    import Foundation
    import Observation
    import WaterKit

    /// Whether on-device speech can transcribe a log entry right now.
    enum SpeechReadiness: Equatable, Sendable {
        case ready
        /// The language is supported, but its on-device speech assets are not installed.
        case needsDownload
        /// The system is already installing the assets.
        case downloading
        /// The microphone permission has not been asked for yet.
        case needsMicrophone
        case microphoneDenied
        /// On-device speech does not support the iPhone's language.
        case unsupportedLocale
        /// This iPhone or iOS cannot transcribe on the device.
        case unavailable
    }

    /// On-device speech to text. The live one is `LiveVoiceLogTranscriber` (Speech's
    /// `SpeechTranscriber`, which never uses server recognition).
    @MainActor protocol VoiceLogTranscribing: AnyObject {
        func readiness() async -> SpeechReadiness
        /// Asks for the microphone. True when granted.
        func requestMicrophone() async -> Bool
        func downloadAssets(progress: @escaping @MainActor (Double) -> Void) async throws
        /// Starts listening. `partial` receives the transcript so far.
        func start(partial: @escaping @MainActor (String) -> Void) async throws
        /// Stops listening and returns the whole transcript.
        func finish() async throws -> String
        func cancel() async
    }

    /// Finds the words for each log field in a transcript. The live one uses the on-device
    /// Foundation Models language model.
    @MainActor protocol VoiceLogExtracting: AnyObject {
        /// False without Apple Intelligence, or when the model is not ready or does not
        /// support the language.
        var isAvailable: Bool { get }
        func spans(in transcript: String) async throws -> VoyageLogSpans
    }

    /// Hold to speak, then review: listens on the device, asks the model for the words of
    /// each field, and hands back an entry for the user to check before it is saved.
    @MainActor @Observable
    final class VoiceLogComposer {
        enum Phase: Equatable {
            case idle
            case preparing
            /// The speech assets are not installed: offer the download.
            case offerDownload
            case downloading(Double)
            case listening(String)
            case transcribing
            /// The on-device model is filling the fields.
            case filling
        }

        /// Listening stops on its own after this long, in case the hold never ends.
        static let maximumListening: Duration = .seconds(60)

        private(set) var phase: Phase = .idle
        /// A short status or reason for a fallback, shown under the button.
        private(set) var message: String?
        /// An entry ready for review: spoken, or empty for typing when voice is unavailable.
        var review: VoyageLogEntry?

        private let transcriber: VoiceLogTranscribing
        private let extractor: VoiceLogExtracting
        private let now: () -> TimeInterval
        private let position: @MainActor () -> VoyagePosition?
        /// Whether the button is held, set as soon as the touch changes.
        private var pressed = false
        private var startedAt: TimeInterval = 0
        private var limitTask: Task<Void, Never>?

        init(
            transcriber: VoiceLogTranscribing, extractor: VoiceLogExtracting,
            now: @escaping () -> TimeInterval = { Date.now.timeIntervalSince1970 },
            position: @escaping @MainActor () -> VoyagePosition? = { nil }
        ) {
            self.transcriber = transcriber
            self.extractor = extractor
            self.now = now
            self.position = position
        }

        var isListening: Bool {
            if case .listening = phase { true } else { false }
        }

        var isBusy: Bool {
            switch phase {
            case .idle, .offerDownload: false
            default: true
            }
        }

        /// The review closed, saved or not.
        func endReview() {
            review = nil
            message = nil
        }

        /// Opens an empty entry to type.
        func typeEntry(reason: String? = nil) {
            message = reason
            review = VoyageLogEntry(time: now(), position: position())
        }

        /// The button's touch went down or up. The flag is set at once, so a release that
        /// arrives while speech is still getting ready ends listening as soon as it starts.
        func press(_ down: Bool) {
            pressed = down
            Task {
                if down { await begin() } else { await end() }
            }
        }

        func holdBegan() async {
            pressed = true
            await begin()
        }

        func holdEnded() async {
            pressed = false
            await end()
        }

        private func begin() async {
            guard pressed, phase == .idle || phase == .offerDownload else { return }
            phase = .preparing
            message = nil
            startedAt = now()
            switch await transcriber.readiness() {
            case .ready:
                break
            case .needsMicrophone:
                let granted = await transcriber.requestMicrophone()
                phase = .idle
                if granted {
                    message = "Microphone allowed. Hold the button and speak."
                } else {
                    fallBack(Self.microphoneOff)
                }
                return
            case .microphoneDenied:
                return fallBack(Self.microphoneOff)
            case .needsDownload:
                phase = .offerDownload
                return
            case .downloading:
                phase = .idle
                message = "On-device speech is still downloading. Try again in a moment, or type the entry."
                return
            case .unsupportedLocale:
                return fallBack("On-device speech doesn’t support this iPhone’s language yet. Type the entry instead.")
            case .unavailable:
                return fallBack("On-device speech isn’t available on this iPhone. Type the entry instead.")
            }
            do {
                try await transcriber.start { [weak self] text in
                    guard let self, self.isListening else { return }
                    self.phase = .listening(text)
                }
            } catch {
                return fallBack("Couldn’t start listening. Type the entry instead.")
            }
            phase = .listening("")
            limitTask = Task { [weak self] in
                try? await Task.sleep(for: Self.maximumListening)
                guard !Task.isCancelled else { return }
                await self?.end()
            }
            if !pressed { await end() }
        }

        private func end() async {
            // While preparing, `begin` sees the release and ends listening once it starts.
            guard isListening else { return }
            limitTask?.cancel()
            limitTask = nil
            phase = .transcribing
            let transcript: String
            do {
                transcript = try await transcriber.finish().trimmingCharacters(in: .whitespacesAndNewlines)
            } catch {
                return fallBack("Couldn’t transcribe that. Type the entry instead.")
            }
            guard !transcript.isEmpty else {
                phase = .idle
                message = "Didn’t catch anything. Hold the button while you speak."
                return
            }
            await compose(transcript)
        }

        func downloadSpeech() async {
            guard phase == .offerDownload else { return }
            phase = .downloading(0)
            do {
                try await transcriber.downloadAssets { [weak self] fraction in
                    guard let self, case .downloading = self.phase else { return }
                    self.phase = .downloading(fraction)
                }
                phase = .idle
                message = "On-device speech is ready. Hold the button and speak."
            } catch {
                fallBack("Couldn’t download on-device speech. Type the entry instead.")
            }
        }

        func cancel() async {
            limitTask?.cancel()
            limitTask = nil
            if isListening || phase == .transcribing || phase == .preparing { await transcriber.cancel() }
            if phase != .idle { phase = .idle }
        }

        private func compose(_ transcript: String) async {
            let time = startedAt
            let position = position()
            guard extractor.isAvailable else {
                phase = .idle
                message =
                    "Apple Intelligence is off or unavailable, so the transcript is saved without readings. Add them by hand if you like."
                review = VoyageLogExtraction.transcriptOnly(transcript, time: time, position: position)
                return
            }
            phase = .filling
            do {
                let spans = try await extractor.spans(in: transcript)
                review = VoyageLogExtraction.draft(transcript: transcript, spans: spans, time: time, position: position)
                message = nil
            } catch {
                review = VoyageLogExtraction.transcriptOnly(transcript, time: time, position: position)
                message = "Couldn’t fill the readings. The transcript is saved, and you can add them by hand."
            }
            phase = .idle
        }

        private func fallBack(_ reason: String) {
            phase = .idle
            typeEntry(reason: reason)
        }

        static let microphoneOff =
            "Microphone access is off for MadeGood. Type the entry, or allow the microphone in Settings."
    }
#endif
