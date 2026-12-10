import WaterKit

/// The paddling target ranges of a live session (docs/metrics.md, "Paddling targets"): the
/// stroke rate and Doppler speed against the sport's bands, with WaterKit's
/// `TargetRangeMonitor` deciding the zone and when to cue.
struct LiveTargets {
    /// The confirmed zone of each metric with a target, for the live display; nil when it
    /// has no target or is not being judged (paused, settling, no value).
    struct Zones: Codable, Equatable, Sendable {
        var strokeRate: TargetZone?
        var speed: TargetZone?
    }

    /// A metric with a target.
    enum Metric: Equatable, Sendable {
        case strokeRate
        case speed
    }

    private var strokeRate: TargetRangeMonitor?
    private var speed: TargetRangeMonitor?
    /// A pause began or ended since the last update, possibly between two updates (a
    /// pause and resume within one second), so the next update restarts the settle time.
    private var interrupted = false
    /// The engine's auto-pauses and vehicle legs at the last update. They are dated back,
    /// so a new one may appear only after it ended.
    private var pauseIntervals = 0
    /// Which metric the last cue returned was for, for the live screens' banner.
    private(set) var lastCueMetric: Metric?

    init(settings: SportSettings, sport: Sport) {
        guard sport.isPaddling else { return }
        strokeRate = settings.targetStrokeRate.map { TargetRangeMonitor(range: $0, config: .strokeRate) }
        speed = settings.targetSpeed.map { TargetRangeMonitor(range: $0, config: .speed) }
    }

    var isEmpty: Bool { strokeRate == nil && speed == nil }

    var zones: Zones {
        Zones(strokeRate: strokeRate?.zone, speed: speed?.zone)
    }

    /// Records the session's pause state as the engine reports it on every sample; any
    /// pause, however short, interrupts the targets.
    mutating func observe(_ state: LiveMetrics.PauseState) {
        if state != .moving { interrupted = true }
    }

    /// The user's Pause or Resume, as it is pressed. The engine may only see it later (held
    /// behind a fix waiting for motion), when the published state shows `.moving` again, so
    /// the press itself interrupts the targets.
    mutating func userEvent(_ type: EventType) {
        if type == .pause || type == .resume { interrupted = true }
    }

    /// Records the engine's count of auto-paused intervals; a new one interrupts the targets.
    mutating func observe(pauseIntervals count: Int) {
        if count != pauseIntervals { interrupted = true }
        pauseIntervals = count
    }

    /// The recorder's once-a-second check: the published metrics (with any pause held
    /// behind fixes), the live stroke rate, and the engine's auto-paused intervals. Returns
    /// the cue to play.
    mutating func tick(metrics: LiveMetrics, strokeRate rate: Double?, pauseIntervals: Int, isRecording: Bool)
        -> TargetCue?
    {
        observe(metrics.pauseState)
        observe(pauseIntervals: pauseIntervals)
        return update(
            strokeRate: rate, speed: metrics.speed, at: metrics.elapsed,
            active: isRecording && metrics.pauseState == .moving)
    }

    /// Takes the latest stroke rate (spm) and Doppler speed (m/s) at session time `t`;
    /// `active` is false while paused, and an update after any pause seen since the last one
    /// (`observe`) counts as inactive, so the settle time starts again. Returns the cue to
    /// play: a metric leaving its range wins over one coming back when both change on the
    /// same update.
    mutating func update(strokeRate rate: Double?, speed metresPerSecond: Double?, at t: Double, active: Bool)
        -> TargetCue?
    {
        let active = active && !interrupted
        interrupted = false
        let cues: [(metric: Metric, cue: TargetCue)] = [
            strokeRate?.update(value: rate, at: t, active: active).map { (.strokeRate, $0) },
            speed?.update(value: metresPerSecond, at: t, active: active).map { (.speed, $0) },
        ].compactMap { $0 }
        let played = cues.first { $0.cue != .backInRange } ?? cues.first
        if let played { lastCueMetric = played.metric }
        return played?.cue
    }
}

extension Haptics {
    @MainActor
    static func play(_ cue: TargetCue) {
        switch cue {
        case .low: play(.targetLow)
        case .high: play(.targetHigh)
        case .backInRange: play(.targetBack)
        }
    }
}
