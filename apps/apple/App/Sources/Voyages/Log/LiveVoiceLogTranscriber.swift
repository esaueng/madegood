#if MADEGOOD_VOYAGES
    import AVFoundation
    import Foundation
    import Speech

    /// On-device transcription with Speech's `SpeechAnalyzer` and `SpeechTranscriber`
    /// (iOS 26). `SpeechTranscriber` only runs on the device, with assets the system
    /// downloads once per language, so no audio leaves the iPhone. The audio is not saved.
    @MainActor
    final class LiveVoiceLogTranscriber: VoiceLogTranscribing {
        private var engine: AVAudioEngine?
        private var analyzer: SpeechAnalyzer?
        private var feed: AnalyzerFeed?
        private var results: Task<String, Error>?
        private var observers: [NSObjectProtocol] = []
        private var sessionActive = false

        private func module() async -> SpeechTranscriber? {
            guard SpeechTranscriber.isAvailable,
                let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale.current)
            else { return nil }
            return SpeechTranscriber(
                locale: locale, transcriptionOptions: [], reportingOptions: [.volatileResults], attributeOptions: [])
        }

        func readiness() async -> SpeechReadiness {
            guard SpeechTranscriber.isAvailable else { return .unavailable }
            guard let module = await module() else { return .unsupportedLocale }
            switch await AssetInventory.status(forModules: [module]) {
            case .installed: break
            case .supported: return .needsDownload
            case .downloading: return .downloading
            case .unsupported: return .unsupportedLocale
            @unknown default: return .unavailable
            }
            switch AVAudioApplication.shared.recordPermission {
            case .granted: return .ready
            case .denied: return .microphoneDenied
            case .undetermined: return .needsMicrophone
            @unknown default: return .microphoneDenied
            }
        }

        func requestMicrophone() async -> Bool {
            await AVAudioApplication.requestRecordPermission()
        }

        func downloadAssets(progress: @escaping @MainActor (Double) -> Void) async throws {
            guard let module = await module() else { throw TranscriberError.unavailable }
            guard let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) else { return }
            let watcher = Task { @MainActor in
                while !Task.isCancelled {
                    progress(request.progress.fractionCompleted)
                    try? await Task.sleep(for: .milliseconds(250))
                }
            }
            defer { watcher.cancel() }
            try await request.downloadAndInstall()
            progress(1)
        }

        func start(
            partial: @escaping @MainActor (String) -> Void, interrupted: @escaping @MainActor () -> Void
        ) async throws {
            await cancel()
            guard let module = await module(),
                let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module])
            else { throw TranscriberError.unavailable }

            let session = AVAudioSession.sharedInstance()
            try VoiceLogAudioSession.capture.apply(to: session)
            try session.setActive(true)
            sessionActive = true

            let analyzer = SpeechAnalyzer(modules: [module])
            try await analyzer.prepareToAnalyze(in: format)
            let (stream, continuation) = AsyncStream.makeStream(of: AnalyzerInput.self)

            let engine = AVAudioEngine()
            let input = engine.inputNode
            let inputFormat = input.outputFormat(forBus: 0)
            let feed = AnalyzerFeed(from: inputFormat, to: format, continuation: continuation)
            Self.installTap(on: input, format: inputFormat, feed: feed)
            observers = Self.observeInterruptions(of: session, engine: engine, interrupted)

            results = Task {
                var finalized = ""
                for try await result in module.results {
                    let text = String(result.text.characters)
                    if result.isFinal {
                        finalized += text
                        partial(finalized)
                    } else {
                        partial(finalized + text)
                    }
                }
                return finalized
            }
            self.analyzer = analyzer
            self.engine = engine
            self.feed = feed
            do {
                try await analyzer.start(inputSequence: stream)
                engine.prepare()
                try engine.start()
            } catch {
                await cancel()
                throw error
            }
        }

        func finish() async throws -> String {
            stopAudio()
            defer { deactivate() }
            guard let analyzer, let results else { throw TranscriberError.notListening }
            try await analyzer.finalizeAndFinishThroughEndOfInput()
            let text = try await results.value
            self.analyzer = nil
            self.results = nil
            return text
        }

        func cancel() async {
            stopAudio()
            if let analyzer { await analyzer.cancelAndFinishNow() }
            deactivate()
            results?.cancel()
            analyzer = nil
            results = nil
        }

        private func stopAudio() {
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
            observers = []
            engine?.stop()
            engine?.inputNode.removeTap(onBus: 0)
            engine = nil
            feed?.finish()
            feed = nil
        }

        /// Gives the audio back, so other apps' audio returns to full volume.
        private func deactivate() {
            guard sessionActive else { return }
            sessionActive = false
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }

        /// A call, an alarm or another app taking the audio, or a route or format change that
        /// stops the engine, ends listening.
        private static func observeInterruptions(
            of session: AVAudioSession, engine: AVAudioEngine, _ interrupted: @escaping @MainActor () -> Void
        ) -> [NSObjectProtocol] {
            let center = NotificationCenter.default
            return [
                center.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: .main) {
                    note in
                    let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                    guard type == AVAudioSession.InterruptionType.began.rawValue else { return }
                    Task { @MainActor in interrupted() }
                },
                center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { _ in
                    Task { @MainActor in interrupted() }
                },
            ]
        }

        /// Nonisolated, so the tap's block is not tied to the main actor: Core Audio calls
        /// it on its own thread.
        private nonisolated static func installTap(
            on input: AVAudioInputNode, format: AVAudioFormat, feed: AnalyzerFeed
        ) {
            input.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, _ in
                feed.yield(buffer)
            }
        }

        enum TranscriberError: Error {
            case unavailable, notListening
        }
    }

    /// Converts microphone buffers to the analyzer's format and passes them on. Called on
    /// the audio thread only, after setup.
    private final class AnalyzerFeed: @unchecked Sendable {
        private let converter: AVAudioConverter?
        private let format: AVAudioFormat
        private let continuation: AsyncStream<AnalyzerInput>.Continuation

        init(from input: AVAudioFormat, to format: AVAudioFormat, continuation: AsyncStream<AnalyzerInput>.Continuation)
        {
            self.format = format
            self.continuation = continuation
            converter = input == format ? nil : AVAudioConverter(from: input, to: format)
        }

        func yield(_ buffer: AVAudioPCMBuffer) {
            guard let converter else {
                continuation.yield(AnalyzerInput(buffer: buffer))
                return
            }
            let ratio = format.sampleRate / buffer.format.sampleRate
            let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 1
            guard let converted = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return }
            var supplied = false
            var error: NSError?
            converter.convert(to: converted, error: &error) { _, status in
                if supplied {
                    status.pointee = .noDataNow
                    return nil
                }
                supplied = true
                status.pointee = .haveData
                return buffer
            }
            if error == nil, converted.frameLength > 0 { continuation.yield(AnalyzerInput(buffer: converted)) }
        }

        func finish() {
            continuation.finish()
        }
    }
#endif
