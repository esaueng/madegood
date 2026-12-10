#if MADEGOOD_VOYAGES
    import AVFoundation
    import Foundation
    import Speech

    /// On-device transcription with Speech's `SpeechAnalyzer` and `SpeechTranscriber`
    /// (iOS 26). `SpeechTranscriber` only runs on the device, with assets the system
    /// downloads once per language, so no audio leaves the iPhone. The audio is not saved.
    @MainActor
    final class LiveVoiceLogTranscriber: VoiceLogTranscribing {
        private let capture = VoiceLogCapture(
            backend: LiveSpeechBackend(), session: SystemVoiceLogAudioSession(), safety: LiveVoiceLogSafety())

        fileprivate static func module() async -> SpeechTranscriber? {
            guard SpeechTranscriber.isAvailable,
                let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale.current)
            else { return nil }
            return SpeechTranscriber(
                locale: locale, transcriptionOptions: [], reportingOptions: [.volatileResults], attributeOptions: [])
        }

        func readiness() async -> SpeechReadiness {
            guard SpeechTranscriber.isAvailable else { return .unavailable }
            guard let module = await Self.module() else { return .unsupportedLocale }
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
            guard let module = await Self.module() else { throw TranscriberError.unavailable }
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
            try await capture.start(partial: partial, interrupted: interrupted)
        }

        func finish() async throws -> String {
            try await capture.finish()
        }

        func cancel() async {
            await capture.cancel()
        }

        enum TranscriberError: Error {
            case unavailable
        }
    }

    /// Speech's `SpeechAnalyzer` with `SpeechTranscriber`, fed from `AVAudioEngine`.
    @MainActor
    final class LiveSpeechBackend: VoiceLogSpeechBackend {
        final class Analyzer {
            let analyzer: SpeechAnalyzer
            let format: AVAudioFormat
            let continuation: AsyncStream<AnalyzerInput>.Continuation
            let results: Task<String, Error>

            init(
                analyzer: SpeechAnalyzer, format: AVAudioFormat,
                continuation: AsyncStream<AnalyzerInput>.Continuation, results: Task<String, Error>
            ) {
                self.analyzer = analyzer
                self.format = format
                self.continuation = continuation
                self.results = results
            }
        }

        final class Input {
            let engine: AVAudioEngine
            let feed: AnalyzerFeed
            let observers: [NSObjectProtocol]

            init(engine: AVAudioEngine, feed: AnalyzerFeed, observers: [NSObjectProtocol]) {
                self.engine = engine
                self.feed = feed
                self.observers = observers
            }
        }

        func prepare(partial: @escaping @MainActor (String) -> Void) async throws -> Analyzer {
            guard let module = await LiveVoiceLogTranscriber.module(),
                let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module])
            else { throw LiveVoiceLogTranscriber.TranscriberError.unavailable }
            let analyzer = SpeechAnalyzer(modules: [module])
            let (stream, continuation) = AsyncStream.makeStream(of: AnalyzerInput.self)
            let results = Task {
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
            let prepared = Analyzer(analyzer: analyzer, format: format, continuation: continuation, results: results)
            do {
                try await analyzer.prepareToAnalyze(in: format)
                try await analyzer.start(inputSequence: stream)
            } catch {
                await cancel(prepared)
                throw error
            }
            return prepared
        }

        func startInput(feeding analyzer: Analyzer, interrupted: @escaping @MainActor () -> Void) throws -> Input {
            let engine = AVAudioEngine()
            let node = engine.inputNode
            let inputFormat = node.outputFormat(forBus: 0)
            let feed = AnalyzerFeed(from: inputFormat, to: analyzer.format, continuation: analyzer.continuation)
            Self.installTap(on: node, format: inputFormat, feed: feed)
            let input = Input(
                engine: engine, feed: feed, observers: Self.observeInterruptions(engine: engine, interrupted))
            engine.prepare()
            do {
                try engine.start()
            } catch {
                stopInput(input)
                throw error
            }
            return input
        }

        func stopInput(_ input: Input) {
            for observer in input.observers { NotificationCenter.default.removeObserver(observer) }
            input.engine.stop()
            input.engine.inputNode.removeTap(onBus: 0)
            input.feed.finish()
        }

        func finish(_ analyzer: Analyzer) async throws -> String {
            try await analyzer.analyzer.finalizeAndFinishThroughEndOfInput()
            return try await analyzer.results.value
        }

        func cancel(_ analyzer: Analyzer) async {
            analyzer.continuation.finish()
            await analyzer.analyzer.cancelAndFinishNow()
            analyzer.results.cancel()
        }

        /// A call, an alarm or another app taking the audio, a route change (a headset
        /// plugged in or out, another category), or an engine configuration change ends
        /// listening.
        private static func observeInterruptions(
            engine: AVAudioEngine, _ interrupted: @escaping @MainActor () -> Void
        ) -> [NSObjectProtocol] {
            let center = NotificationCenter.default
            let session = AVAudioSession.sharedInstance()
            return [
                center.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: .main) {
                    note in
                    let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                    guard type == AVAudioSession.InterruptionType.began.rawValue else { return }
                    Task { @MainActor in interrupted() }
                },
                center.addObserver(forName: AVAudioSession.routeChangeNotification, object: session, queue: .main) {
                    note in
                    let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                    let reason = raw.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:)) ?? .unknown
                    Task { @MainActor in
                        if VoiceLogAudioSession.capture.routeChangeEndsCapture(reason, now: .current()) {
                            interrupted()
                        }
                    }
                },
                center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { _ in
                    Task { @MainActor in interrupted() }
                },
            ]
        }

        private nonisolated static func installTap(
            on input: AVAudioInputNode, format: AVAudioFormat, feed: AnalyzerFeed
        ) {
            input.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, _ in
                feed.yield(buffer)
            }
        }

    }

    /// Converts microphone buffers to the analyzer's format and passes them on. Called on
    /// the audio thread only, after setup.
    final class AnalyzerFeed: @unchecked Sendable {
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
