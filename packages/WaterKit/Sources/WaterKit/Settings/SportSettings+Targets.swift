/// Paddling target ranges (docs/metrics.md, "Paddling targets"): a stroke rate band and a
/// speed band per paddling sport, both off by default. Each range is one string setting
/// holding both bounds, so settings sync stamps and takes it whole (the newer edit wins the
/// pair); a stored range is read only when it parses and is valid.
extension SportSettings {
    /// Stroke rates offered for a target bound, strokes a minute.
    public static let targetStrokeRateChoices: [Double] = (20...140).map(Double.init)
    /// The stroke rate range a new target starts at.
    public static let defaultTargetStrokeRate = TargetRange(lower: 55, upper: 65)
    /// Stored stroke rate bounds outside this are ignored, strokes a minute.
    static let targetStrokeRateLimits = 10.0...200.0
    /// Stored speed bounds outside this are ignored, m/s.
    static let targetSpeedLimits = 0.1...15.0
    /// The speed range a new target starts at, m/s (7.2 to 9 km/h), before rounding to a
    /// choice in the display unit.
    static let defaultTargetSpeedSI = TargetRange(lower: 2, upper: 2.5)

    /// Speeds offered for a target bound, in `unit` (display values; store `unit.toSI`).
    public static func targetSpeedChoices(in unit: SpeedUnit) -> [Double] {
        switch unit {
        case .metresPerSecond: (5...60).map { Double($0) / 10 }
        case .kilometresPerHour: (2...40).map { Double($0) / 2 }
        case .knots, .milesPerHour: (2...24).map { Double($0) / 2 }
        }
    }

    /// The choice nearest a speed in m/s, in `unit`, for a new target's bounds.
    public static func nearestTargetSpeedChoice(_ metresPerSecond: Double, in unit: SpeedUnit) -> Double {
        let value = unit.fromSI(metresPerSecond)
        let choices = targetSpeedChoices(in: unit)
        return choices.min { abs($0 - value) < abs($1 - value) } ?? value
    }

    /// A new speed target in m/s whose bounds are choices in `unit`.
    public static func defaultTargetSpeed(in unit: SpeedUnit) -> TargetRange {
        let lower = nearestTargetSpeedChoice(defaultTargetSpeedSI.lower, in: unit)
        var upper = nearestTargetSpeedChoice(defaultTargetSpeedSI.upper, in: unit)
        if upper <= lower, let next = targetSpeedChoices(in: unit).first(where: { $0 > lower }) { upper = next }
        return TargetRange(lower: unit.toSI(lower), upper: unit.toSI(upper))
    }
}

extension SportSettings.Key {
    /// One key per range, holding both bounds ("58.0,64.0"), so sync takes a whole range
    /// from one device and two devices' edits can never mix into a reversed one.
    public static func targetStrokeRate(_ sport: Sport) -> String { "settings.targetStrokeRate.\(sport.rawValue)" }
    public static func targetSpeed(_ sport: Sport) -> String { "settings.targetSpeed.\(sport.rawValue)" }

    /// The target keys of one sport: paddling sports only.
    static func targets(_ sport: Sport) -> [String] {
        guard sport.isPaddling else { return [] }
        return [targetStrokeRate(sport), targetSpeed(sport)]
    }
}

extension SportSettings {
    mutating func readTargets(sport: Sport, reading value: (String) -> Any?) {
        guard sport.isPaddling else { return }
        targetStrokeRate = Self.range(value(Key.targetStrokeRate(sport)), within: Self.targetStrokeRateLimits)
        targetSpeed = Self.range(value(Key.targetSpeed(sport)), within: Self.targetSpeedLimits)
    }

    func writeTargets(sport: Sport, to set: (String, Any?) -> Void) {
        guard sport.isPaddling else { return }
        let strokeRate = targetStrokeRate.flatMap { Self.valid($0, within: Self.targetStrokeRateLimits) }
        let speed = targetSpeed.flatMap { Self.valid($0, within: Self.targetSpeedLimits) }
        set(Key.targetStrokeRate(sport), strokeRate.map(Self.encode))
        set(Key.targetSpeed(sport), speed.map(Self.encode))
    }

    /// "lower,upper", each in Swift's shortest round-trip form, so a value reads back exactly.
    static func encode(_ range: TargetRange) -> String {
        "\(range.lower),\(range.upper)"
    }

    private static func range(_ stored: Any?, within limits: ClosedRange<Double>) -> TargetRange? {
        guard let text = stored as? String else { return nil }
        let parts = text.split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count == 2, let lower = Double(String(parts[0])), let upper = Double(String(parts[1]))
        else { return nil }
        return valid(TargetRange(lower: lower, upper: upper), within: limits)
    }

    /// Whether a stroke rate range would be stored (a range outside the limits reads as off).
    public static func acceptsTargetStrokeRate(_ range: TargetRange) -> Bool {
        valid(range, within: targetStrokeRateLimits) != nil
    }

    /// Whether a speed range in m/s would be stored.
    public static func acceptsTargetSpeed(_ range: TargetRange) -> Bool {
        valid(range, within: targetSpeedLimits) != nil
    }

    private static func valid(_ range: TargetRange, within limits: ClosedRange<Double>) -> TargetRange? {
        range.isValid && limits.contains(range.lower) && limits.contains(range.upper) ? range : nil
    }
}
