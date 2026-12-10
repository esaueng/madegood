#if MADEGOOD_VOYAGES
    import AVFAudio

    /// The audio session category, mode and options for capturing a spoken log entry.
    ///
    /// Play and record, not record: record silences the app's own audio, and its options
    /// cannot duck other apps. Other apps' audio is lowered while listening. Sounds the app
    /// plays meanwhile, such as a spoken cue, go to the speaker rather than the earpiece.
    /// The anchor and man-overboard alarms are system alarms; they interrupt the session,
    /// which ends listening.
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
        }
    }
#endif
