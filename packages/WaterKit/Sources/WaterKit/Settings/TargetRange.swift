/// A target band for a live metric (docs/metrics.md, "Paddling targets"): stroke rate in
/// strokes a minute, or Doppler speed in m/s. Values are SI; display units convert at the edge.
public struct TargetRange: Sendable, Hashable, Codable {
    public var lower: Double
    public var upper: Double

    public init(lower: Double, upper: Double) {
        self.lower = lower
        self.upper = upper
    }

    /// Finite, positive and with the lower bound below the upper one.
    public var isValid: Bool {
        lower.isFinite && upper.isFinite && lower > 0 && upper > lower
    }

    /// Where `value` sits, with the bounds counting as in range.
    public func zone(of value: Double) -> TargetZone {
        if value < lower { return .low }
        if value > upper { return .high }
        return .inRange
    }
}

extension TargetRange {
    public enum Bound: Sendable {
        case lower
        case upper
    }

    /// One choice in a bound's picker: the value stored when it is picked, and its text.
    public struct Option: Hashable, Sendable {
        public var stored: Double
        public var label: String

        public init(stored: Double, label: String) {
            self.stored = stored
            self.label = label
        }
    }

    /// The choices for one bound's picker. `grid` is the picker's steps in display units;
    /// `toStored` and `fromStored` convert between those and the stored unit, and `label`
    /// writes a display value.
    ///
    /// - The bound's own stored value is always a choice, exactly as stored, so the picker
    ///   keeps its selection after a unit change and viewing never changes it.
    /// - A step is offered only when picking it keeps the range valid, compared in the
    ///   stored unit with a tolerance: a step that converts to (about) the other bound, such
    ///   as 7.5 km/h against a stored 7.5 km/h, is left out.
    /// - A step whose text matches the current value's text is left out, so no two choices
    ///   read the same.
    public func pickerOptions(
        for bound: Bound, grid: [Double], toStored: (Double) -> Double, fromStored: (Double) -> Double,
        label: (Double) -> String
    ) -> [Option] {
        let current = bound == .lower ? lower : upper
        let currentLabel = label(fromStored(current))
        var options = [Option(stored: current, label: currentLabel)]
        for step in grid {
            let stored = toStored(step)
            let text = label(step)
            guard text != currentLabel, !Self.same(stored, current), moving(bound, to: stored) != nil else {
                continue
            }
            options.append(Option(stored: stored, label: text))
        }
        return options.sorted { $0.stored < $1.stored }
    }

    /// The range with one bound moved to `value`, or nil when that would not leave a valid
    /// range with room between the bounds; a picker change is then ignored, never saved as
    /// a deletion.
    public func moving(_ bound: Bound, to value: Double) -> TargetRange? {
        var moved = self
        switch bound {
        case .lower: moved.lower = value
        case .upper: moved.upper = value
        }
        guard moved.isValid, !Self.same(moved.lower, moved.upper) else { return nil }
        return moved
    }

    /// Equal but for rounding in unit conversion.
    private static func same(_ a: Double, _ b: Double) -> Bool {
        abs(a - b) <= 1e-9 * max(1, abs(a), abs(b))
    }
}

/// Where a live value sits against its target range.
public enum TargetZone: String, Sendable, Hashable, Codable {
    case low
    case inRange
    case high
}

/// What to play when a live value's confirmed zone changes.
public enum TargetCue: Sendable, Hashable {
    /// Below the range for the hold.
    case low
    /// Above the range for the hold.
    case high
    /// Back in the range (past the hysteresis margin) for the hold.
    case backInRange
}

/// Follows one live value against a target range and says when to cue. Pure and
/// clock-agnostic: times are any monotonic seconds (the recorder passes session time).
/// Reusable for any metric with a band, such as an interval's targets (#251).
///
/// Rules (docs/metrics.md, "Paddling targets"):
/// - **Active only:** while inactive (auto-paused, paused, counting down, not recording)
///   there is no zone and no cue, and the settle time starts again on return.
/// - **Settle:** the value must be present continuously for `settle` seconds after it first
///   appears, after a gap, or after the monitor becomes active, before it is judged. A
///   missing value (the stroke rate blanks when paddling stops; a stale speed) is a gap.
/// - **Hold:** a new zone must be seen on every update for `hold` seconds before it is
///   confirmed. Any update back in the confirmed zone cancels it.
/// - **Hysteresis:** once out of range, the value must come back past the bound by
///   `margin` (capped at a quarter of the range's width) to count as back in range; leaving
///   needs only to cross the bound.
/// - **Cues:** a confirmed change to low or high plays that cue; a confirmed return plays
///   `backInRange`. The first zone confirmed in a session cues only when it is out of
///   range. The last confirmed zone is remembered across gaps and pauses, so coming back
///   in the same zone stays silent.
public struct TargetRangeMonitor: Sendable {
    public struct Config: Sendable, Hashable {
        public var hold: Double
        public var settle: Double
        /// Hysteresis margin, in the value's unit.
        public var margin: Double

        public init(hold: Double = 5, settle: Double = 10, margin: Double) {
            self.hold = hold
            self.settle = settle
            self.margin = margin
        }

        /// Stroke rate: 1 spm of hysteresis.
        public static let strokeRate = Config(margin: 1)
        /// Doppler speed: 0.05 m/s (about 0.2 km/h) of hysteresis.
        public static let speed = Config(margin: 0.05)
    }

    public let range: TargetRange
    public let config: Config

    /// The confirmed zone, shown on the live metric; nil while inactive, unsettled or
    /// without a value.
    public private(set) var zone: TargetZone?
    /// The last zone confirmed in the session, kept across gaps and pauses.
    private var lastConfirmed: TargetZone?
    /// When the current run of present, active values began.
    private var presentSince: Double?
    /// A zone seen but not yet held long enough, and since when.
    private var pending: (zone: TargetZone, since: Double)?

    public init(range: TargetRange, config: Config) {
        self.range = range
        self.config = config
    }

    /// Takes the latest value at `t`. `active` is false while paused, counting down or not
    /// recording. Returns a cue when the confirmed zone changes.
    public mutating func update(value: Double?, at t: Double, active: Bool) -> TargetCue? {
        guard active, let value, value.isFinite, range.isValid else {
            reset()
            return nil
        }
        let since = presentSince ?? t
        presentSince = since
        guard t - since >= config.settle else { return nil }

        let seen = classify(value)
        let current = zone ?? lastConfirmed
        if seen == zone {
            pending = nil
            return nil
        }
        // Unsettled zone: the first one after a gap starts its hold too, so a brief
        // reading never sets the colour.
        if pending?.zone != seen { pending = (seen, t) }
        guard let pending, t - pending.since >= config.hold else { return nil }
        self.pending = nil
        zone = seen
        lastConfirmed = seen
        guard seen != current else { return nil }
        switch seen {
        case .low: return .low
        case .high: return .high
        case .inRange: return current == nil ? nil : .backInRange
        }
    }

    /// The zone a value is in, with hysteresis on the way back in.
    private func classify(_ value: Double) -> TargetZone {
        let raw = range.zone(of: value)
        guard raw == .inRange else { return raw }
        let margin = min(config.margin, (range.upper - range.lower) / 4)
        switch zone ?? lastConfirmed {
        case .low where value < range.lower + margin: return .low
        case .high where value > range.upper - margin: return .high
        default: return .inRange
        }
    }

    private mutating func reset() {
        zone = nil
        presentSince = nil
        pending = nil
    }
}
