#if MADEGOOD_VOYAGES
    import AVFAudio

    /// The audio session category, mode and options for capturing a spoken log entry.
    ///
    /// Play and record, not record: record's options cannot duck other apps. Other apps'
    /// audio is lowered while listening. Haptics and system sounds stay on while recording
    /// (iOS mutes them by default), so a man-overboard or anchor alarm buzz is never lost.
    /// Spoken cues are held while listening (`CueSpeaker.beginCapture()`), and a safety
    /// event ends listening (`VoiceLogComposer`).
    /// The shared audio session as a capture uses it, a seam for tests.
    @MainActor protocol VoiceLogAudioSessionControlling: AnyObject {
        /// Sets up `configuration` and activates the session.
        func begin(_ configuration: VoiceLogAudioSession) throws
        /// Deactivates the session, so other apps' audio comes back to full volume.
        func end()
    }

    @MainActor
    final class SystemVoiceLogAudioSession: VoiceLogAudioSessionControlling {
        func begin(_ configuration: VoiceLogAudioSession) throws {
            let session = AVAudioSession.sharedInstance()
            try configuration.apply(to: session)
            try session.setActive(true)
        }

        func end() {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    struct VoiceLogAudioSession: Equatable {
        let category: AVAudioSession.Category
        let mode: AVAudioSession.Mode
        let options: AVAudioSession.CategoryOptions

        static let capture = VoiceLogAudioSession(
            category: .playAndRecord, mode: .measurement, options: [.duckOthers, .defaultToSpeaker])

        /// Whether the category records and AVAudioSession's documentation allows the mode
        /// and every option with the category. Options not listed here count as unsupported.
        var isSupported: Bool {
            guard [.record, .playAndRecord].contains(category) else { return false }
            let modes: [AVAudioSession.Mode: Set<AVAudioSession.Category>] = [
                .default: [.record, .playAndRecord],
                .measurement: [.record, .playAndRecord],
            ]
            guard modes[mode]?.contains(category) == true else { return false }
            let rules: [(AVAudioSession.CategoryOptions, Set<AVAudioSession.Category>)] = [
                (.mixWithOthers, [.playAndRecord, .playback, .multiRoute]),
                (.duckOthers, [.playAndRecord, .playback, .multiRoute]),
                (.interruptSpokenAudioAndMixWithOthers, [.playAndRecord, .playback, .multiRoute]),
                (.allowBluetoothA2DP, [.playAndRecord]),
                (.allowAirPlay, [.playAndRecord]),
                (.defaultToSpeaker, [.playAndRecord]),
            ]
            var remaining = options
            for (option, categories) in rules where options.contains(option) {
                guard categories.contains(category) else { return false }
                remaining.remove(option)
            }
            return remaining.isEmpty
        }

        func apply(to session: AVAudioSession = .sharedInstance()) throws {
            try session.setCategory(category, mode: mode, options: options)
            try session.setAllowHapticsAndSystemSoundsDuringRecording(true)
        }

        /// Whether a route change ends listening. A device coming or going, or no route,
        /// always does. A category change, override or configuration change does unless the
        /// session still keeps `self`'s setup: activating the capture session can report
        /// those itself.
        func routeChangeEndsCapture(_ reason: AVAudioSession.RouteChangeReason, now: VoiceLogAudioSession) -> Bool {
            switch reason {
            case .newDeviceAvailable, .oldDeviceUnavailable, .noSuitableRouteForCategory:
                true
            case .categoryChange, .override, .routeConfigurationChange, .wakeFromSleep, .unknown:
                !now.keeps(self)
            @unknown default:
                true
            }
        }

        /// Whether this setup still has `configuration`'s category, mode and options. The
        /// system can report options they imply (ducking implies mixing), so more is fine.
        func keeps(_ configuration: VoiceLogAudioSession) -> Bool {
            category == configuration.category && mode == configuration.mode
                && options.isSuperset(of: configuration.options)
        }

        /// How the shared session is set up now.
        static func current(_ session: AVAudioSession = .sharedInstance()) -> VoiceLogAudioSession {
            VoiceLogAudioSession(category: session.category, mode: session.mode, options: session.categoryOptions)
        }
    }
#endif
