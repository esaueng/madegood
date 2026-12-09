import AVFoundation
import Foundation
import WaterKit

#if os(watchOS)
    import WatchKit
#endif

/// Speaks short cues (docs/metrics.md, "Spoken cues") through headphones such as AirPods
/// when they are connected, otherwise the device's speaker. Anything with a sentence to
/// say calls `speak(_:)`; what to say and when is decided in WaterKit (`SpokenCue`,
/// `SpokenCueGate`). Nothing is spoken while a countdown, man-overboard or the anchor
/// alarm owns the audio, and a cue never waits for them: it is dropped.
@MainActor
final class CueSpeaker: NSObject {
    static let shared = CueSpeaker()

    /// App-specific owners of the audio, checked before each cue: the iPhone's anchor
    /// alarm (set at launch, since `AnchorWatch` is iPhone-only).
    var isAnchorAlarmSounding: () -> Bool = { false }

    private let synthesizer = AVSpeechSynthesizer()
    /// Cues spoken and not yet finished; the audio session is released at zero.
    private var speaking = 0

    override private init() {
        super.init()
        synthesizer.delegate = self
    }

    /// What else owns the audio right now.
    var blockers: SpokenCueBlockers {
        SpokenCueBlockers(
            countdown: SessionController.shared.countdown != nil,
            manOverboard: ManOverboard.shared.isActive,
            anchorAlarm: isAnchorAlarmSounding(),
            speakerUnavailable: speakerUnavailable)
    }

    /// Speaks `text`, cutting off any cue still being spoken. Returns whether it spoke.
    @discardableResult
    func speak(_ text: String) -> Bool {
        guard !text.isEmpty, !blockers.isBlocked else { return false }
        guard activateSession() else { return false }
        if synthesizer.isSpeaking { synthesizer.stopSpeaking(at: .immediate) }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = Self.voice
        speaking += 1
        synthesizer.speak(utterance)
        return true
    }

    /// Stops a cue mid-sentence, for something more important (a man-overboard press).
    func stop() {
        if synthesizer.isSpeaking { synthesizer.stopSpeaking(at: .immediate) }
    }

    // MARK: Audio session

    /// The watch speaker stays quiet under water lock (it is how the watch clears water);
    /// headphones, AirPods included, still get cues.
    private var speakerUnavailable: Bool {
        #if os(watchOS)
            guard WKInterfaceDevice.current().isWaterLockEnabled else { return false }
            let headphones: Set<AVAudioSession.Port> = [.bluetoothA2DP, .bluetoothLE, .bluetoothHFP, .headphones]
            return !AVAudioSession.sharedInstance().currentRoute.outputs.contains { headphones.contains($0.portType) }
        #else
            false
        #endif
    }

    /// Playback that ducks other audio (and pauses spoken audio such as a podcast), routed
    /// by the system to headphones when connected, otherwise the speaker. Playback, not
    /// ambient: ambient audio is silenced while the iPhone is locked, which is when cues
    /// matter. So the iPhone's Silent mode, which apps cannot read, does not mute cues;
    /// the per-sport setting does.
    private func activateSession() -> Bool {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(
                .playback, mode: .voicePrompt, options: [.duckOthers, .interruptSpokenAudioAndMixWithOthers])
            try session.setActive(true)
            return true
        } catch {
            return false
        }
    }

    private func finished() {
        speaking = max(0, speaking - 1)
        guard speaking == 0 else { return }
        // Others (music, a podcast) come back to full volume.
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// The cues are English with British spellings ("kilometres"); an English system voice
    /// reads them, otherwise a British English one.
    private static var voice: AVSpeechSynthesisVoice? {
        let current = AVSpeechSynthesisVoice.currentLanguageCode()
        return AVSpeechSynthesisVoice(language: current.hasPrefix("en") ? current : "en-GB")
    }
}

extension CueSpeaker: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in self.finished() }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in self.finished() }
    }
}

/// Spoken cues for one recording: turns laps, distance alerts and the timer into
/// sentences for `CueSpeaker` (docs/metrics.md, "Spoken cues"). Nil-able: a sport with
/// every trigger off makes none.
@MainActor
struct SessionCues {
    let sport: Sport
    let speedUnit: SpeedUnit
    let distanceUnit: DistanceUnit
    private var gate: SpokenCueGate
    private var timer: SpokenCueTimer?

    init?(sport: Sport, settings: SportSettings) {
        guard settings.spokenCues.isEnabled else { return nil }
        self.sport = sport
        speedUnit = settings.resolvedSpeedUnit(for: sport)
        distanceUnit = settings.resolvedDistanceUnit(for: sport)
        gate = SpokenCueGate(settings: settings.spokenCues)
        timer = SpokenCueTimer(interval: settings.spokenCues.intervalSeconds)
    }

    /// The user closed lap `index`.
    mutating func lap(index: Int, metrics: LiveMetrics?, strokes: StrokeDetector.Metrics?) {
        say(.lap(index: index), metrics: metrics, strokes: strokes)
    }

    /// The distance alert reached `milestone`, m.
    mutating func distanceAlert(_ milestone: Double, metrics: LiveMetrics?, strokes: StrokeDetector.Metrics?) {
        say(.distanceAlert(distance: milestone), metrics: metrics, strokes: strokes)
    }

    /// Each second of the recording: the timed cue.
    mutating func tick(metrics: LiveMetrics?, strokes: StrokeDetector.Metrics?) {
        guard let elapsed = metrics?.elapsed, let reached = timer?.update(elapsed: elapsed) else { return }
        say(.interval(elapsed: reached), metrics: metrics, strokes: strokes)
    }

    private mutating func say(_ trigger: SpokenCueTrigger, metrics: LiveMetrics?, strokes: StrokeDetector.Metrics?) {
        guard let metrics else { return }
        let speaker = CueSpeaker.shared
        guard
            gate.shouldSpeak(
                trigger, at: metrics.elapsed, paused: metrics.pauseState != .moving, blockers: speaker.blockers)
        else { return }
        let values = SpokenCueValues(
            distance: metrics.distance, speed: metrics.speed, strokeRate: strokes?.strokeRate,
            vmg: metrics.sailing?.vmg, best10s: metrics.maxSpeed10s)
        speaker.speak(
            SpokenCue.text(
                for: trigger, sport: sport, values: values, speedUnit: speedUnit, distanceUnit: distanceUnit))
    }
}
