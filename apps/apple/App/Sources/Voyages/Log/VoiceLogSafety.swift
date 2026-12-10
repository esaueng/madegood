#if MADEGOOD_VOYAGES
    import Foundation

    /// Man overboard and the anchor alarm, as they matter to a spoken log entry: listening
    /// can't start while either is active, and either one ends listening at once. A seam for
    /// tests.
    @MainActor protocol VoiceLogSafetyMonitoring: AnyObject {
        /// A man-overboard mark is set or waits for a fix, or the anchor alarm is alarming.
        var isActive: Bool { get }
        /// Calls `alert` on any safety event (a safety haptic: man overboard, the anchor
        /// alarm) or when `isActive` becomes true, until the watch is stopped.
        func watch(_ alert: @escaping @MainActor () -> Void) -> VoiceLogSafetyWatch
    }

    @MainActor
    final class VoiceLogSafetyWatch {
        private var onStop: (() -> Void)?

        init(onStop: @escaping () -> Void) {
            self.onStop = onStop
        }

        func stop() {
            onStop?()
            onStop = nil
        }
    }

    /// Spoken cues, as a capture holds them: a seam for tests. The live one is
    /// `CueSpeaker.shared`.
    @MainActor protocol VoiceLogCueHolding: AnyObject {
        /// Stops a routine cue and gives its audio back, then holds cues until `endCapture()`.
        /// False, holding nothing, while a safety cue is speaking.
        func beginCapture() -> Bool
        func endCapture()
    }

    extension CueSpeaker: VoiceLogCueHolding {}

    @MainActor
    final class LiveVoiceLogSafety: VoiceLogSafetyMonitoring {
        /// How often `watch` also checks `isActive`, for an alarm that starts without a haptic.
        static let pollInterval: Duration = .milliseconds(100)

        var isActive: Bool {
            ManOverboard.shared.isActive || AnchorWatch.shared.ownsAudio
        }

        func watch(_ alert: @escaping @MainActor () -> Void) -> VoiceLogSafetyWatch {
            let observer = NotificationCenter.default.addObserver(
                forName: HapticGate.safetyHapticPlayed, object: nil, queue: nil
            ) { _ in
                Task { @MainActor in alert() }
            }
            let poll = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    if self?.isActive == true {
                        alert()
                        return
                    }
                    try? await Task.sleep(for: Self.pollInterval)
                }
            }
            return VoiceLogSafetyWatch {
                NotificationCenter.default.removeObserver(observer)
                poll.cancel()
            }
        }
    }
#endif
