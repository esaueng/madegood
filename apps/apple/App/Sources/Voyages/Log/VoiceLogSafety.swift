#if MADEGOOD_VOYAGES
    import Foundation
    import Observation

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

    /// The live safety state: `ManOverboard` and `AnchorWatch`, both `@Observable`. A watch
    /// observes the state, so it acts as soon as it changes, with no polling, and also
    /// hears every safety haptic (`HapticGate.safetyHapticPlayed`).
    @MainActor
    final class LiveVoiceLogSafety: VoiceLogSafetyMonitoring {
        private let state: @MainActor () -> Bool

        /// `state` reads the safety state; it must read `@Observable` properties so a watch
        /// sees it change.
        init(state: @escaping @MainActor () -> Bool = { ManOverboard.shared.isActive || AnchorWatch.shared.ownsAudio })
        {
            self.state = state
        }

        var isActive: Bool { state() }

        func watch(_ alert: @escaping @MainActor () -> Void) -> VoiceLogSafetyWatch {
            let tracker = Tracker(state: state, alert: alert)
            let observer = NotificationCenter.default.addObserver(
                forName: HapticGate.safetyHapticPlayed, object: nil, queue: nil
            ) { [weak tracker] _ in
                Task { @MainActor in tracker?.fire() }
            }
            tracker.track()
            return VoiceLogSafetyWatch {
                NotificationCenter.default.removeObserver(observer)
                tracker.stop()
            }
        }

        /// Observes the state until it turns active or the watch stops, then alerts once.
        @MainActor
        private final class Tracker {
            private let state: @MainActor () -> Bool
            private var alert: (@MainActor () -> Void)?

            init(state: @escaping @MainActor () -> Bool, alert: @escaping @MainActor () -> Void) {
                self.state = state
                self.alert = alert
            }

            /// Reads the state and observes it for the next change. `onChange` runs before
            /// the new value is stored, so the read happens on the next main-actor turn.
            func track() {
                guard alert != nil else { return }
                let active = withObservationTracking {
                    state()
                } onChange: { [weak self] in
                    Task { @MainActor in self?.track() }
                }
                if active { fire() }
            }

            func fire() {
                let alert = alert
                self.alert = nil
                alert?()
            }

            func stop() { alert = nil }
        }
    }
#endif
