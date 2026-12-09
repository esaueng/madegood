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

    private var strokeRate: TargetRangeMonitor?
    private var speed: TargetRangeMonitor?

    init(settings: SportSettings, sport: Sport) {
        guard sport.isPaddling else { return }
        strokeRate = settings.targetStrokeRate.map { TargetRangeMonitor(range: $0, config: .strokeRate) }
        speed = settings.targetSpeed.map { TargetRangeMonitor(range: $0, config: .speed) }
    }

    var isEmpty: Bool { strokeRate == nil && speed == nil }

    var zones: Zones {
        Zones(strokeRate: strokeRate?.zone, speed: speed?.zone)
    }

    /// Takes the latest stroke rate (spm) and Doppler speed (m/s) at session time `t`;
    /// `active` is false while paused. Returns the cue to play: a metric leaving its range
    /// wins over one coming back when both change on the same update.
    mutating func update(strokeRate rate: Double?, speed metresPerSecond: Double?, at t: Double, active: Bool)
        -> TargetCue?
    {
        let cues = [
            strokeRate?.update(value: rate, at: t, active: active),
            speed?.update(value: metresPerSecond, at: t, active: active),
        ].compactMap { $0 }
        return cues.first { $0 != .backInRange } ?? cues.first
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
