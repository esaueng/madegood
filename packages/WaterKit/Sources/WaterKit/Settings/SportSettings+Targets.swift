/// Paddling target ranges (docs/metrics.md, "Paddling targets"): a stroke rate band and a
/// speed band per paddling sport, both off by default. Each bound is its own scalar key, so
/// settings sync compares and stamps them like any other number; a range is read only when
/// both of its bounds are present and valid.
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

    /// The choice nearest a stored speed in m/s, in `unit`, so a target keeps a selection
    /// after the unit changes.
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
    public static func targetStrokeRateLow(_ sport: Sport) -> String {
        "settings.targetStrokeRateLow.\(sport.rawValue)"
    }
    public static func targetStrokeRateHigh(_ sport: Sport) -> String {
        "settings.targetStrokeRateHigh.\(sport.rawValue)"
    }
    public static func targetSpeedLow(_ sport: Sport) -> String { "settings.targetSpeedLow.\(sport.rawValue)" }
    public static func targetSpeedHigh(_ sport: Sport) -> String { "settings.targetSpeedHigh.\(sport.rawValue)" }

    /// The target keys of one sport: paddling sports only.
    static func targets(_ sport: Sport) -> [String] {
        guard sport.isPaddling else { return [] }
        return [targetStrokeRateLow(sport), targetStrokeRateHigh(sport), targetSpeedLow(sport), targetSpeedHigh(sport)]
    }
}

extension SportSettings {
    mutating func readTargets(sport: Sport, reading value: (String) -> Any?) {
        guard sport.isPaddling else { return }
        typealias K = Key
        targetStrokeRate = Self.range(
            value(K.targetStrokeRateLow(sport)), value(K.targetStrokeRateHigh(sport)),
            within: Self.targetStrokeRateLimits)
        targetSpeed = Self.range(
            value(K.targetSpeedLow(sport)), value(K.targetSpeedHigh(sport)), within: Self.targetSpeedLimits)
    }

    func writeTargets(sport: Sport, to set: (String, Any?) -> Void) {
        guard sport.isPaddling else { return }
        let strokeRate = targetStrokeRate.flatMap { Self.valid($0, within: Self.targetStrokeRateLimits) }
        let speed = targetSpeed.flatMap { Self.valid($0, within: Self.targetSpeedLimits) }
        set(Key.targetStrokeRateLow(sport), strokeRate?.lower)
        set(Key.targetStrokeRateHigh(sport), strokeRate?.upper)
        set(Key.targetSpeedLow(sport), speed?.lower)
        set(Key.targetSpeedHigh(sport), speed?.upper)
    }

    private static func range(_ low: Any?, _ high: Any?, within limits: ClosedRange<Double>) -> TargetRange? {
        guard let lower = number(low), let upper = number(high) else { return nil }
        return valid(TargetRange(lower: lower, upper: upper), within: limits)
    }

    private static func valid(_ range: TargetRange, within limits: ClosedRange<Double>) -> TargetRange? {
        range.isValid && limits.contains(range.lower) && limits.contains(range.upper) ? range : nil
    }
}
