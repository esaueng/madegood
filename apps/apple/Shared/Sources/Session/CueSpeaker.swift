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
/// alarm owns the audio, and a cue never waits for them: it is dropped. One that starts
/// owning the audio mid-cue cuts the cue off at the next word.
///
/// While the microphone captures a spoken voyage log entry (`beginCapture()`), cues are held
/// the same way, as muted, and the audio session is left to the capture.
///
/// A safety cue (`CuePriority.safety`, such as the turnaround alert's "Turn back") is never
/// cut off by a routine one: a routine cue that arrives while a safety cue is speaking or
/// queued is dropped, and a safety cue cuts off a routine one. The blockers above still win
/// over both.
///
/// Observable for the live screens: `muteReason` says why cues cannot play right now, for the
/// cue status glyph. It only reports the blockers; it changes nothing about what they block.
@MainActor
@Observable
final class CueSpeaker {
    static let shared = CueSpeaker(
        synthesizer: SystemCueSynthesizer(), session: SystemCueAudioSession(),
        blockers: { speaker in
            SpokenCueBlockers(
                countdown: SessionController.shared.countdown != nil,
                manOverboard: ManOverboard.shared.isActive,
                anchorAlarm: speaker.isAnchorAlarmSounding(),
                speakerUnavailable: SystemCueAudioSession.speakerUnavailable)
        })

    /// App-specific owners of the audio, checked before each cue and at each word: the
    /// iPhone's anchor alarm (set at launch, since `AnchorWatch` is iPhone-only).
    var isAnchorAlarmSounding: () -> Bool = { false }

    private let synthesizer: any CueSynthesizer
    private let session: any CueAudioSession
    private let readBlockers: (CueSpeaker) -> SpokenCueBlockers
    /// The audio session is active for a cue; it is released once nothing is queued.
    private(set) var holdsSession = false
    /// `holdingCues` calls in progress.
    private var holds = 0
    /// Captures in progress (`beginCapture()`).
    private var captures = 0
    /// The priority of the cue last handed to the synthesizer; it matters only while that
    /// cue is still speaking or queued.
    private(set) var currentPriority = CuePriority.routine
    /// Why cues cannot play, as of the last check (each cue, and each second of a recording
    /// through `refreshMuteReason()`); nil when they can. For the live cue status.
    private(set) var muteReason: CueMuteReason?
    /// The cue last handed to the synthesizer is a new record's sentence.
    private var currentIsRecord = false
    /// The synthesizer has reported a word of the cue last handed to it.
    private var currentStarted = false
    /// The recording's safety latch has set (`silenceRecordCues`): no record sentence speaks
    /// until the next recording allows them again.
    private(set) var recordCuesSilenced = false

    init(
        synthesizer: any CueSynthesizer, session: any CueAudioSession,
        blockers: @escaping (CueSpeaker) -> SpokenCueBlockers
    ) {
        self.synthesizer = synthesizer
        self.session = session
        readBlockers = blockers
        synthesizer.onEvent = { [weak self] event in self?.handle(event) }
    }

    /// What else owns the audio right now.
    var blockers: SpokenCueBlockers { readBlockers(self) }

    /// Whether a cue may speak now.
    var isBlocked: Bool { holds > 0 || captures > 0 || blockers.isBlocked }

    /// A man-overboard press is holding cues (`holdingCues`).
    var isHoldingCues: Bool { holds > 0 }

    /// Reads the blockers into `muteReason` and returns it: nil exactly when `isBlocked` is
    /// false. A man-overboard press holding cues is man overboard, decided without reading
    /// the blockers, so the press never waits on the audio session (the watch's water lock
    /// check reads the audio route).
    @discardableResult
    func refreshMuteReason() -> CueMuteReason? {
        var reason = holds > 0 ? .manOverboard : CueMuteReason(blockers)
        // Safety owners first; a capture before a countdown or water lock.
        if captures > 0, reason != .manOverboard, reason != .anchorAlarm { reason = .voiceLog }
        if reason != muteReason { muteReason = reason }
        return reason
    }

    /// Speaks `text`, cutting off any cue still being spoken, unless that is a safety cue and
    /// this a routine one: then this one is dropped. A new record's sentence (`isRecord`) is
    /// dropped once the recording's safety latch has set. Returns whether it spoke.
    @discardableResult
    func speak(_ text: String, priority: CuePriority = .routine, isRecord: Bool = false) -> Bool {
        guard !text.isEmpty, !(isRecord && recordCuesSilenced), refreshMuteReason() == nil else { return false }
        if synthesizer.isSpeaking, currentPriority > priority { return false }
        if !holdsSession {
            guard session.activate() else { return false }
            holdsSession = true
        }
        if synthesizer.isSpeaking { synthesizer.stopNow() }
        currentPriority = priority
        currentIsRecord = isRecord
        currentStarted = false
        synthesizer.speak(text)
        return true
    }

    /// The recording's safety latch set: no record sentence speaks until `allowRecordCues()`,
    /// one handed over but not started yet is removed now, and one already speaking stops at
    /// its next word. Any other cue goes on. Never touches the audio session, which can be
    /// slow to give back: a safety cue or mark that set the latch never waits on it, and
    /// the session is given back on the usual idle path once nothing is speaking.
    func silenceRecordCues() {
        recordCuesSilenced = true
        guard synthesizer.isSpeaking, currentIsRecord, !currentStarted else { return }
        synthesizer.stopNow()
        // A queued utterance stopped before it started reports no end.
        Task { @MainActor [weak self] in self?.releaseSessionIfIdle() }
    }

    /// A new recording: record sentences may speak again.
    func allowRecordCues() {
        recordCuesSilenced = false
    }

    /// Stops a cue mid-sentence, or one still queued, for something more important (a
    /// man-overboard press, the end of the recording), and gives the audio back.
    func stop() {
        synthesizer.stopNow()
        releaseSession()
    }

    /// Runs `body` with every cue silenced and none allowed to start, for work that must not
    /// wait on audio: a man-overboard press releases held fixes, which can pass a distance
    /// alert, before its mark is active. Speech stops at once; the audio session, whose
    /// teardown can be slow, is given back only after `body` and whatever follows it on
    /// the main actor (the mark's haptic).
    func holdingCues<T>(_ body: () throws -> T) rethrows -> T {
        synthesizer.stopNow()
        holds += 1
        defer {
            holds -= 1
            if holdsSession {
                Task { @MainActor [weak self] in self?.releaseSessionIfIdle() }
            }
        }
        return try body()
    }

    /// Holds every cue while the microphone captures a spoken log entry: a routine cue
    /// speaking now stops and gives the audio back first, so it is neither heard over the
    /// capture nor transcribed, and no cue touches the audio session until `endCapture()`.
    /// Returns false, holding nothing, while a safety cue is speaking: it isn't cut off.
    func beginCapture() -> Bool {
        if synthesizer.isSpeaking, currentPriority == .safety { return false }
        captures += 1
        synthesizer.stopNow()
        releaseSession()
        refreshMuteReason()
        return true
    }

    func endCapture() {
        guard captures > 0 else { return }
        captures -= 1
        refreshMuteReason()
    }

    private func handle(_ event: CueSynthesizerEvent) {
        switch event {
        case .word:
            currentStarted = true
            // An alarm or a man-overboard mark that began mid-cue owns the audio now.
            if isBlocked {
                stop()
            } else if currentIsRecord, recordCuesSilenced {
                // A safety latch set mid-sentence ends a record's; its end gives the audio
                // session back (`.ended`).
                synthesizer.stopNow()
            }
        case .ended:
            // A canceled utterance can end after the next one was queued; the session
            // stays while anything is queued. A queued utterance stopped before it started
            // reports no end at all, so `stop()` releases the session itself.
            releaseSessionIfIdle()
        }
    }

    private func releaseSessionIfIdle() {
        if !synthesizer.isSpeaking { releaseSession() }
    }

    private func releaseSession() {
        guard holdsSession else { return }
        holdsSession = false
        // Others (music, a podcast) come back to full volume.
        session.deactivate()
    }
}

/// Why spoken cues cannot play right now, for the live screens (docs/metrics.md, "Spoken
/// cues", "On screen").
enum CueMuteReason: Equatable, Sendable {
    case manOverboard
    case anchorAlarm
    case countdown
    /// The microphone is capturing a spoken voyage log entry.
    case voiceLog
    /// The watch speaker under water lock, with no headphones.
    case waterLock

    /// The one to show when several apply, safety first; nil when nothing blocks cues.
    init?(_ blockers: SpokenCueBlockers) {
        if blockers.manOverboard {
            self = .manOverboard
        } else if blockers.anchorAlarm {
            self = .anchorAlarm
        } else if blockers.countdown {
            self = .countdown
        } else if blockers.speakerUnavailable {
            self = .waterLock
        } else {
            return nil
        }
    }

    /// What is muting cues, lower case: "water lock".
    var title: String {
        switch self {
        case .manOverboard: "man overboard"
        case .anchorAlarm: "anchor alarm"
        case .countdown: "countdown"
        case .voiceLog: "voice log entry"
        case .waterLock: "water lock"
        }
    }

    /// The short note when a cue was held back: "Cue muted: water lock".
    var note: String { "Cue muted: \(title)" }
}

/// What became of a cue, for the live screens.
enum CueOutcome: Equatable, Sendable {
    case spoken
    /// Held back because something else owns the audio, or the watch speaker is under water
    /// lock without headphones.
    case muted(CueMuteReason)
    /// Not spoken for another reason: the trigger is off, the 10 s gap, a timed cue while
    /// paused, or a safety cue still speaking.
    case notSpoken
}

/// How much a cue matters when another is still speaking.
enum CuePriority: Int, Comparable {
    /// A scheduled cue: a lap, a distance alert, the timer.
    case routine
    /// A safety alert, such as "Turn back": never cut off by a routine cue.
    case safety

    static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

/// What a speech synthesizer reports to `CueSpeaker`.
enum CueSynthesizerEvent: Equatable {
    /// About to speak a word.
    case word
    /// An utterance finished or was canceled while speaking.
    case ended
}

/// The speech engine behind `CueSpeaker`, a seam for tests.
@MainActor
protocol CueSynthesizer: AnyObject {
    /// Speaking, or with an utterance queued.
    var isSpeaking: Bool { get }
    var onEvent: ((CueSynthesizerEvent) -> Void)? { get set }
    func speak(_ text: String)
    /// Stops the utterance being spoken and drops any queued.
    func stopNow()
}

/// The audio session behind `CueSpeaker`, a seam for tests.
@MainActor
protocol CueAudioSession: AnyObject {
    func activate() -> Bool
    func deactivate()
}

/// `AVSpeechSynthesizer` with the cue voice.
@MainActor
final class SystemCueSynthesizer: NSObject, CueSynthesizer, AVSpeechSynthesizerDelegate {
    /// Made at the first cue, not with the speaker: the live screens read the speaker's mute
    /// state from the start of a recording, and setting up speech can stall the main thread.
    private var engine: AVSpeechSynthesizer?
    var onEvent: ((CueSynthesizerEvent) -> Void)?

    private var synthesizer: AVSpeechSynthesizer {
        if let engine { return engine }
        let made = AVSpeechSynthesizer()
        made.delegate = self
        engine = made
        return made
    }

    var isSpeaking: Bool { engine?.isSpeaking ?? false }

    func speak(_ text: String) {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = Self.voice
        synthesizer.speak(utterance)
    }

    func stopNow() {
        engine?.stopSpeaking(at: .immediate)
    }

    /// The cues are English with American spellings ("kilometers"); an English system voice
    /// reads them, otherwise a British English one.
    private static var voice: AVSpeechSynthesisVoice? {
        let current = AVSpeechSynthesisVoice.currentLanguageCode()
        return AVSpeechSynthesisVoice(language: current.hasPrefix("en") ? current : "en-GB")
    }

    nonisolated func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer, willSpeakRangeOfSpeechString characterRange: NSRange,
        utterance: AVSpeechUtterance
    ) {
        Task { @MainActor in self.onEvent?(.word) }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in self.onEvent?(.ended) }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in self.onEvent?(.ended) }
    }
}

/// The shared `AVAudioSession`, set up for cues.
@MainActor
final class SystemCueAudioSession: CueAudioSession {
    /// The watch speaker stays quiet under water lock (it is how the watch clears water);
    /// headphones, AirPods included, still get cues.
    static var speakerUnavailable: Bool {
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
    func activate() -> Bool {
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

    func deactivate() {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

/// Spoken cues for one recording: turns laps, distance alerts, the timer and windsurfing
/// run ends into sentences for `CueSpeaker` (docs/metrics.md, "Spoken cues" and "Run
/// callouts"). Nil-able: a sport with every trigger off makes none.
@MainActor
struct SessionCues {
    let sport: Sport
    let speedUnit: SpeedUnit
    let distanceUnit: DistanceUnit
    private var gate: SpokenCueGate
    private var timer: SpokenCueTimer?
    /// Windsurfing run callouts, when on.
    private var runs: RunCallouts?
    /// Where cues are spoken and haptics played: the shared speaker and `Haptics`, or fakes
    /// in tests.
    private let speaker: CueSpeaker?
    private let playHaptic: @MainActor (Haptics.Event) -> Void

    init?(
        sport: Sport, settings: SportSettings, speaker: CueSpeaker? = nil,
        haptic: @escaping @MainActor (Haptics.Event) -> Void = { Haptics.play($0) }
    ) {
        guard settings.spokenCues.isEnabled else { return nil }
        self.sport = sport
        self.speaker = speaker
        playHaptic = haptic
        speedUnit = settings.resolvedSpeedUnit(for: sport)
        distanceUnit = settings.resolvedDistanceUnit(for: sport)
        gate = SpokenCueGate(settings: settings.spokenCues)
        timer = SpokenCueTimer(interval: settings.spokenCues.intervalSeconds)
        if sport == .windsurfing, settings.spokenCues.runCallouts {
            runs = RunCallouts(minimumTop: settings.planingSpeedThreshold)
        }
    }

    /// Each new engine snapshot: runs that ended get one haptic (the distinct one when any
    /// of them set a best) and one sentence, which names them all, so two runs ending on
    /// one fix (a stop confirming a turn) never lose the latest to the gate's gap. The
    /// haptic plays like a lap's, whatever the speech does; the sentence goes through the
    /// gate like any cue.
    /// Returns the runs called out, with what became of their sentence, for the live
    /// screens' banner (nil when none ended).
    @discardableResult
    mutating func update(metrics: LiveMetrics) -> (callouts: [RunCallout], cue: CueOutcome)? {
        guard var runs else { return nil }
        let callouts = runs.update(metrics)
        self.runs = runs
        guard !callouts.isEmpty else { return nil }
        playHaptic(callouts.contains(where: \.isNewBest) ? .runBest : .runEnd)
        return (callouts, say(.runs(callouts), metrics: metrics, strokes: nil))
    }

    /// The recording's safety latch set: a record sentence in flight stops, and no more speak
    /// (`CueSpeaker.silenceRecordCues`).
    func silenceRecordCues() { (speaker ?? CueSpeaker.shared).silenceRecordCues() }

    /// A new recording: record sentences may speak again.
    func allowRecordCues() { (speaker ?? CueSpeaker.shared).allowRecordCues() }

    /// Live bests beat personal records: speech only, through the gate like any cue (the
    /// alert's tap and banner are the recorder's, and play whether cues are on or not).
    @discardableResult
    mutating func personalRecord(_ alert: PersonalRecordAlert, metrics: LiveMetrics?) -> CueOutcome {
        say(.personalRecord(alert), metrics: metrics, strokes: nil)
    }

    /// The user closed lap `index`.
    @discardableResult
    mutating func lap(index: Int, metrics: LiveMetrics?, strokes: StrokeDetector.Metrics?) -> CueOutcome {
        say(.lap(index: index), metrics: metrics, strokes: strokes)
    }

    /// The distance alert reached `milestone`, m.
    @discardableResult
    mutating func distanceAlert(_ milestone: Double, metrics: LiveMetrics?, strokes: StrokeDetector.Metrics?)
        -> CueOutcome
    {
        say(.distanceAlert(distance: milestone), metrics: metrics, strokes: strokes)
    }

    /// Each second of the recording: the timed cue, when one is due.
    @discardableResult
    mutating func tick(metrics: LiveMetrics?, strokes: StrokeDetector.Metrics?) -> CueOutcome {
        guard let elapsed = metrics?.elapsed, let reached = timer?.update(elapsed: elapsed) else { return .notSpoken }
        return say(.interval(elapsed: reached), metrics: metrics, strokes: strokes)
    }

    private mutating func say(_ trigger: SpokenCueTrigger, metrics: LiveMetrics?, strokes: StrokeDetector.Metrics?)
        -> CueOutcome
    {
        guard let metrics else { return .notSpoken }
        let speaker = speaker ?? CueSpeaker.shared
        let paused = metrics.pauseState != .moving
        // A man-overboard press holding cues (it can release a fix that passes a distance
        // alert or ends a run) decides the cue at once: nothing is spoken, and no blocker or
        // audio route is read before the mark and its haptic. The gate records nothing, as
        // when the blockers dropped it.
        if speaker.isHoldingCues {
            speaker.refreshMuteReason()
            let due = gate.maySpeak(trigger, at: metrics.elapsed, paused: paused, blockers: .none)
            return due ? .muted(.manOverboard) : .notSpoken
        }
        var blockers = speaker.blockers
        // A man-overboard press holding cues counts as man-overboard owning the audio.
        if speaker.isBlocked { blockers.manOverboard = true }
        guard gate.maySpeak(trigger, at: metrics.elapsed, paused: paused, blockers: blockers) else {
            // Muted only when the blockers alone held it back: with them clear the gate would
            // have let it speak. Asking the gate again records nothing. The reason comes from
            // the speaker: `blockers` above marks any blocker as man overboard.
            if blockers.isBlocked, let reason = speaker.refreshMuteReason(),
                gate.maySpeak(trigger, at: metrics.elapsed, paused: paused, blockers: .none)
            {
                return .muted(reason)
            }
            return .notSpoken
        }
        let values = SpokenCueValues(
            distance: metrics.distance, speed: metrics.speed, strokeRate: strokes?.strokeRate,
            vmg: metrics.sailing?.vmg, best10s: metrics.maxSpeed10s)
        var isRecord = false
        if case .personalRecord = trigger { isRecord = true }
        let spoke = speaker.speak(
            SpokenCue.text(
                for: trigger, sport: sport, values: values, speedUnit: speedUnit, distanceUnit: distanceUnit),
            isRecord: isRecord)
        // Only a cue actually spoken starts the gap: one dropped for a safety cue speaking
        // must not silence a lap a few seconds later.
        if spoke { gate.recordSpoken(at: metrics.elapsed) }
        // One `speak` refused is muted only when a blocker began since the gate asked.
        return spoke ? .spoken : speaker.muteReason.map(CueOutcome.muted) ?? .notSpoken
    }
}
