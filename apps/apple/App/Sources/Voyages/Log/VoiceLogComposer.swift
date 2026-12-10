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
        /// Starts listening. `partial` receives the transcript so far; `interrupted` is
        /// called if the audio is taken away (a call, an alarm, another app, a route change).
        func start(
            partial: @escaping @MainActor (String) -> Void, interrupted: @escaping @MainActor () -> Void
        ) async throws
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
    ///
    /// Safety comes first: listening can't start during man overboard or the anchor alarm,
    /// and either one, or any safety haptic, ends listening at once. Spoken cues are held
    /// while listening, so none plays over the capture or touches its audio session.
    ///
    /// Whatever ends listening early (an interruption, a route change, a safety event or a
    /// failure) keeps what was heard and hands it to the editor. Only leaving the screen
    /// drops it.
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
        private let safety: VoiceLogSafetyMonitoring
        private let cues: VoiceLogCueHolding
        /// The attempt holding cues and watching for safety events, if any.
        private var captureHolder: Int?
        private var safetyWatch: VoiceLogSafetyWatch?
        /// The transcript so far, kept if listening ends early.
        private var heard = ""
        private let now: () -> TimeInterval
        private let position: @MainActor () -> VoyagePosition?
        /// Whether the button is held, set as soon as the touch changes.
        private var pressed = false
        /// Counts attempts to listen. `cancel()` starts a new one, so an attempt still
        /// waiting for speech to get ready finds it is stale and never starts capture.
        private var attempt = 0
        private var startedAt: TimeInterval = 0
        private var limitTask: Task<Void, Never>?

        init(
            transcriber: VoiceLogTranscribing, extractor: VoiceLogExtracting, safety: VoiceLogSafetyMonitoring,
            cues: VoiceLogCueHolding, now: @escaping () -> TimeInterval = { Date.now.timeIntervalSince1970 },
            position: @escaping @MainActor () -> VoyagePosition? = { nil }
        ) {
            self.transcriber = transcriber
            self.extractor = extractor
            self.safety = safety
            self.cues = cues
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
            attempt += 1
            let attempt = attempt
            phase = .preparing
            message = nil
            startedAt = now()
            heard = ""
            guard !safety.isActive else {
                phase = .idle
                message = Self.safetyActive
                return
            }
            let readiness = await transcriber.readiness()
            guard isCurrent(attempt) else { return }
            switch readiness {
            case .ready:
                break
            case .needsMicrophone:
                let granted = await transcriber.requestMicrophone()
                guard isCurrent(attempt) else { return }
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
            guard !safety.isActive else {
                phase = .idle
                message = Self.safetyActive
                return
            }
            guard holdCapture(for: attempt) else {
                phase = .idle
                message = "A safety alert is being spoken. Hold the button again when it ends."
                return
            }
            do {
                try await transcriber.start { [weak self] text in
                    guard let self, self.isCurrent(attempt) else { return }
                    self.heard = text
                    if self.isListening { self.phase = .listening(text) }
                } interrupted: { [weak self] in
                    // The token is checked when the task runs, not when it is queued: a
                    // retry may have started in between.
                    Task { await self?.interrupted(attempt) }
                }
            } catch {
                guard isCurrent(attempt) else { return }
                // The capture checks safety right before it takes the audio.
                return await stopEarly(
                    safety.isActive ? .safety : .failure(heard: Self.transcribeFailed, nothing: Self.startFailed))
            }
            guard isCurrent(attempt) else {
                // Cancelled while capture was starting: stop it, unless a newer attempt is
                // already under way.
                if !isBusy { await transcriber.cancel() }
                return
            }
            phase = .listening(heard)
            limitTask = Task { [weak self] in
                try? await Task.sleep(for: Self.maximumListening)
                guard !Task.isCancelled, let self, self.isCurrent(attempt) else { return }
                await self.end()
            }
            if !pressed { await end() }
        }

        private func isCurrent(_ attempt: Int) -> Bool { attempt == self.attempt }

        /// Holds cues and starts watching for safety events, for `attempt`'s capture.
        private func holdCapture(for attempt: Int) -> Bool {
            releaseCapture(for: captureHolder)
            guard cues.beginCapture() else { return false }
            captureHolder = attempt
            safetyWatch = safety.watch { [weak self] in
                Task { await self?.stopForSafety(attempt) }
            }
            return true
        }

        /// Lets cues play again and stops watching, if `attempt` holds them.
        private func releaseCapture(for attempt: Int?) {
            guard let attempt, captureHolder == attempt else { return }
            captureHolder = nil
            safetyWatch?.stop()
            safetyWatch = nil
            cues.endCapture()
        }

        private func end() async {
            // While preparing, `begin` sees the release and ends listening once it starts.
            guard isListening else { return }
            let attempt = attempt
            limitTask?.cancel()
            limitTask = nil
            phase = .transcribing
            let transcript: String
            do {
                transcript = try await transcriber.finish().trimmingCharacters(in: .whitespacesAndNewlines)
            } catch {
                guard isCurrent(attempt) else { return }
                return await stopEarly(
                    .failure(heard: Self.transcribeFailed, nothing: Self.transcribeFailedNothingHeard))
            }
            guard isCurrent(attempt) else { return }
            releaseCapture(for: attempt)
            guard !transcript.isEmpty else {
                phase = .idle
                message = "Didn’t catch anything. Hold the button while you speak."
                return
            }
            await compose(transcript, attempt: attempt)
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

        /// Stops whatever is under way and forgets the hold: the screen went away, the app
        /// went to the background, or the audio was interrupted. A spoken entry not yet in
        /// review is dropped.
        func cancel() async {
            let capturing = stopAttempt()
            // Nothing else runs on the main actor until the transcriber has stopped the
            // microphone and given the session back, so no cue starts in between.
            if capturing { await transcriber.cancel() }
        }

        /// Ends the current attempt and lets cues play again. True if capture may be running.
        private func stopAttempt() -> Bool {
            attempt += 1
            pressed = false
            limitTask?.cancel()
            limitTask = nil
            let capturing = isListening || phase == .transcribing || phase == .preparing
            if phase != .idle { phase = .idle }
            releaseCapture(for: captureHolder)
            return capturing
        }

        /// The system took the audio away, or the route changed, while `attempt` listened.
        /// If man overboard or the anchor alarm took it, say so.
        private func interrupted(_ attempt: Int) async {
            guard isCurrent(attempt), isListening || phase == .preparing else { return }
            await stopEarly(safety.isActive ? .safety : .interruption)
        }

        /// Man overboard, the anchor alarm or another safety event during `attempt`: stop
        /// listening and give the audio back at once.
        private func stopForSafety(_ attempt: Int) async {
            guard isCurrent(attempt), isListening || phase == .preparing else { return }
            await stopEarly(.safety)
        }

        private enum EarlyStop {
            case interruption, safety
            /// What to say when something was heard, and when nothing was.
            case failure(heard: String, nothing: String)
        }

        /// Ends listening before the hold did and gives the audio back. What was heard goes to
        /// the editor as the entry's transcript; with nothing heard, a safety event or a
        /// failure opens an empty entry to type, and an interruption just says why.
        private func stopEarly(_ reason: EarlyStop) async {
            let heard = heard.trimmingCharacters(in: .whitespacesAndNewlines)
            let time = startedAt
            let capturing = stopAttempt()
            let (heardText, nothingText, typeIfNothingHeard) =
                switch reason {
                case .interruption: (Self.interruptedKeeping, Self.interruptedNothingHeard, false)
                case .safety: (Self.safetyStopped, Self.safetyStoppedNothingHeard, true)
                case .failure(let heard, let nothing): (heard, nothing, true)
                }
            // The editor opens before the audio is handed back, so a new hold meanwhile can't
            // be overwritten.
            if !heard.isEmpty {
                message = heardText
                review = VoyageLogExtraction.transcriptOnly(heard, time: time, position: position())
            } else if typeIfNothingHeard {
                typeEntry(reason: nothingText)
            } else {
                message = nothingText
            }
            if capturing { await transcriber.cancel() }
        }

        private func compose(_ transcript: String, attempt: Int) async {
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
                guard isCurrent(attempt) else { return }
                review = VoyageLogExtraction.draft(transcript: transcript, spans: spans, time: time, position: position)
                message = nil
            } catch {
                guard isCurrent(attempt) else { return }
                review = VoyageLogExtraction.transcriptOnly(transcript, time: time, position: position)
                message = "Couldn’t fill the readings. The transcript is saved, and you can add them by hand."
            }
            phase = .idle
        }

        private func fallBack(_ reason: String) {
            phase = .idle
            typeEntry(reason: reason)
        }

        static let interruptedNothingHeard =
            "Listening stopped because another sound took over the audio. Hold the button to try again."
        static let interruptedKeeping =
            "Listening stopped because another sound took over the audio. What was heard is kept: check it and type the readings."
        static let startFailed = "Couldn’t start listening. Type the entry instead."
        static let transcribeFailed =
            "Couldn’t transcribe all of that. What was heard is kept: check it and type the readings."
        static let transcribeFailedNothingHeard = "Couldn’t transcribe that. Type the entry instead."

        static let safetyActive =
            "Man overboard or the anchor alarm is active, so listening is off. Type the entry, or speak it once that’s over."
        static let safetyStopped =
            "Listening stopped for man overboard or the anchor alarm. What was heard is kept: check it and type the readings."
        static let safetyStoppedNothingHeard =
            "Listening stopped for man overboard or the anchor alarm. Type the entry instead."

        static let microphoneOff =
            "Microphone access is off for MadeGood. Type the entry, or allow the microphone in Settings."
    }
#endif
