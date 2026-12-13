import Foundation
import WaterKit

/// Back to launch on the live screens (docs/metrics.md "Back to launch"),
/// from this device's recorder or the watch's mirror. SI units, degrees true. Present only
/// while the estimate's fix is fresh (`ReturnToLaunch.Config.freshFor`).
struct BackToLaunchReadings: Codable, Equatable, Sendable {
    /// Great-circle distance to launch, m.
    var distance: Double
    /// Within `ReturnToLaunch.Config.atLaunchRadius` of launch: no bearing or time home.
    var isAtLaunch: Bool
    /// Bearing to launch, degrees true.
    var bearing: Double?
    /// Arrow rotation: relative to the course when `isCourseRelative`, else from true north.
    var arrow: Double?
    var isCourseRelative: Bool
    /// Estimated time back to launch, s; nil when unknown.
    var timeHome: Double?
    /// `ReturnToLaunch.Basis` as its raw value, so a basis added later still decodes.
    var basis: String?
    /// How old the estimate's fix was when these readings were made, s. Nil from older
    /// watch apps (taken as 0).
    var fixAge: Double?
    /// The turnaround alert's margin, s (docs/metrics.md "Turnaround alert"): the budget less
    /// the elapsed time and its own, more cautious time home; never below -24 h, so it stays
    /// finite. Nil when the alert is off or its time home is not known yet, and from older
    /// watch apps.
    var turnaroundMargin: Double?
    /// Time to turn back: half the budget has passed, or the turnaround alert's estimate
    /// says so. Nil when the alert is off, and from older watch apps.
    var isTurnaroundDue: Bool?
    /// The user tapped "Heading back" on the turnaround alert. Nil when the alert is off, and
    /// from older watch apps.
    var isTurnaroundHeadedBack: Bool?

    /// `elapsed` is the session's elapsed time now, s, which dates the estimate's fix;
    /// `turnaround` the turnaround alert's status now, when it is on, and `headedBack`
    /// whether the user tapped "Heading back".
    init(
        _ estimate: ReturnToLaunch.Estimate, elapsed: Double, turnaround: TurnaroundAlert.Status? = nil,
        headedBack: Bool? = nil
    ) {
        distance = estimate.distance
        isAtLaunch = estimate.isAtLaunch
        bearing = estimate.bearing
        arrow = estimate.arrow
        isCourseRelative = estimate.isCourseRelative
        timeHome = estimate.timeHome
        basis = estimate.basis?.rawValue
        fixAge = max(0, elapsed - estimate.t)
        turnaroundMargin = turnaround?.margin.map { max(-86_400, $0) }
        isTurnaroundDue = turnaround?.isDue
        isTurnaroundHeadedBack = turnaround == nil ? nil : headedBack
    }

    /// The latest estimate's readings at session time `t`, s (the engine's clock), with the
    /// fix's age at `t` and the turnaround alert's status at `t`; nil before a fix or once
    /// it is older than `freshFor`.
    init?(_ tracker: ReturnToLaunch?, at t: Double, turnaround: TurnaroundAlert? = nil) {
        guard let estimate = tracker?.estimate(at: t) else { return nil }
        self.init(
            estimate, elapsed: t, turnaround: turnaround?.status(at: t),
            headedBack: turnaround.map { $0.headedBackAt != nil })
    }

    /// Whether the fix is still within `ReturnToLaunch.Config.freshFor` once the readings
    /// themselves are `age` s old (a mirrored snapshot's age; 0 for this device's own).
    func isFresh(readingsAge age: TimeInterval) -> Bool {
        (fixAge ?? 0) + max(0, age) <= ReturnToLaunch.Config().freshFor
    }
}

/// The words the watch and iPhone show and speak for back to launch and the turnaround alert. Copy follows the
/// design glossary: the bearing always says "true" (it is always degrees true; only the
/// arrow turns with the course), "Near launch" appears once, and a rough time home carries
/// "~" and a "Rough" tag on screen and "about" in speech.
enum BackToLaunchText {
    static let notForNavigation = "Not for navigation"
    static let atLaunch = "Near launch"
    /// The tag beside a rough time home.
    static let rough = "Rough"
    static let waiting = "Waiting for a current position"
    static let stale = "Position not current"
    /// Why a mirrored reading went stale, under "Position not current".
    static let staleReason =
        "The watch's last position is too old. Direction and time home are hidden until a new one arrives."
    /// Shown in Always On instead of the arrow, which could be a minute old.
    static let raiseWrist = "Raise wrist for direction"
    static let turnBack = "Turn back"
    /// The turnaround alert's button that ends it for the session, and what the screens say
    /// after it.
    static let headingBack = "Heading back"
    /// The turnaround alert's button that snoozes it.
    static let later = "Later"

    /// "Heading back" once the user said so, else "Turn back now", "Turn back in 12 min", or
    /// nil: with the alert off, at launch (there is nowhere to turn back to), or before its
    /// time home is known.
    static func turnaround(_ readings: BackToLaunchReadings) -> String? {
        guard !readings.isAtLaunch else { return nil }
        if readings.isTurnaroundHeadedBack == true { return headingBack }
        if readings.isTurnaroundDue == true { return "Turn back now" }
        guard let margin = readings.turnaroundMargin, margin > 0 else { return nil }
        return "Turn back in \(Formatting.duration(margin))"
    }

    /// Budget choices in the settings: "Off", "30 min", "1 h 30 min".
    static func budget(minutes: Int?) -> String {
        guard let minutes else { return "Off" }
        return Formatting.duration(Double(minutes) * 60)
    }

    private static let nbsp = "\u{00A0}"

    /// The bearing as shown: "270°\u{00A0}true", whichever way the arrow points.
    static func bearingValue(_ readings: BackToLaunchReadings) -> String? {
        readings.bearing.map { "\(Int($0.rounded()) % 360)°\(nbsp)true" }
    }

    /// The watch's bearing line: "Launch · 270° true", or "Near launch".
    static func bearing(_ readings: BackToLaunchReadings) -> String {
        guard let value = bearingValue(readings) else { return atLaunch }
        return "Launch · \(value)"
    }

    /// What the arrow is drawn against, in the man-overboard screen's words; nil at launch
    /// (no arrow). `short` is the watch's one-line form.
    static func arrowMode(_ readings: BackToLaunchReadings, short: Bool = false) -> String? {
        guard readings.arrow != nil else { return nil }
        if short { return readings.isCourseRelative ? "Arrow: your course" : "Arrow: north up" }
        return readings.isCourseRelative ? "Arrow relative to your course" : "Arrow points from north"
    }

    /// Whether the time home is the conservative guess, marked as rough.
    static func isRough(_ readings: BackToLaunchReadings) -> Bool {
        readings.basis.flatMap(ReturnToLaunch.Basis.init(rawValue:)) == .conservative
    }

    /// The time home as a value, "25\u{00A0}min" or "~33\u{00A0}h", with non-breaking spaces so
    /// it never wraps inside; nil at launch or when unknown. A rough time is rounded up
    /// (`roughTimeHome`).
    static func timeHomeValue(_ readings: BackToLaunchReadings) -> String? {
        guard !readings.isAtLaunch, let timeHome = readings.timeHome else { return nil }
        let rough = isRough(readings)
        let text = Formatting.duration(rough ? roughTimeHome(timeHome) : timeHome)
        return (rough ? "~" : "") + text.replacingOccurrences(of: " ", with: nbsp)
    }

    /// The watch's time line, "Home in 25 min"; nil at launch, where "Near launch" says it.
    static func timeHome(_ readings: BackToLaunchReadings) -> String? {
        if readings.isAtLaunch { return nil }
        guard let value = timeHomeValue(readings) else { return unknownTimeHome }
        return "Home in \(value)"
    }

    static let unknownTimeHome = "Time home not known yet"

    /// A rough time home for display, s: rounded up, never down, so a guess reads as one and
    /// doubt only makes it longer (docs/metrics.md "Back to launch"). To 5 min under 1 h, to
    /// 15 min under 10 h, to the hour from there.
    static func roughTimeHome(_ seconds: Double) -> Double {
        guard seconds.isFinite, seconds > 0 else { return seconds }
        let step: Double = seconds < 3600 ? 300 : seconds < 36000 ? 900 : 3600
        return (seconds / step).rounded(.up) * step
    }

    /// Where the time home came from; nil at launch or with no basis.
    static func basis(_ readings: BackToLaunchReadings) -> String? {
        if readings.isAtLaunch { return nil }
        return switch readings.basis.flatMap(ReturnToLaunch.Basis.init(rawValue:)) {
        case .returnTravel: "From your speed toward launch"
        case .outbound: "Estimate: \(outboundPercent)% of your speed out"
        case .conservative: "Assumes a slow pace"
        case nil: nil
        }
    }

    private static var outboundPercent: Int { Int((ReturnToLaunch.Config().outboundFactor * 100).rounded()) }

    // MARK: VoiceOver

    /// Where the arrow points, for an arrow relative to the course over ground: "ahead,
    /// along your course", "behind you, relative to your course", "40 degrees left of your
    /// course". Never in bow terms (port, starboard, astern): the app knows the course,
    /// not the heading, and a boat drifting sideways points elsewhere. Shared with man
    /// overboard.
    static func relativeDirection(arrow: Double) -> String {
        let relative = (arrow.truncatingRemainder(dividingBy: 360) + 540).truncatingRemainder(dividingBy: 360) - 180
        let degrees = Int(abs(relative).rounded())
        if degrees == 0 { return "ahead, along your course" }
        if degrees == 180 { return "behind you, relative to your course" }
        return "\(degrees) degrees \(relative < 0 ? "left" : "right") of your course"
    }

    /// The distance element's spoken value: "2.35 kilometers, launch 40 degrees left of your
    /// course" (the direction only while the arrow is relative to the course and shown; the
    /// bearing element says the rest), or "32 meters from launch" at launch.
    /// Whether the arrow and bearing show: not in Always On (a dimmed screen can be a
    /// minute old), except at launch, which has no direction.
    static func showsDirection(_ readings: BackToLaunchReadings, isLuminanceReduced: Bool) -> Bool {
        !isLuminanceReduced || readings.isAtLaunch
    }

    /// `showsDirection` false (Always On, `showsDirection(_:isLuminanceReduced:)`) speaks no
    /// direction, as the screen shows none. It has no default, so every view must decide.
    static func spokenDistance(
        _ readings: BackToLaunchReadings, display: LiveDisplay, showsDirection: Bool
    ) -> String {
        let distance = spokenQuantity(display.distance(readings.distance))
        if readings.isAtLaunch { return "\(distance) from launch" }
        guard showsDirection, readings.isCourseRelative, let arrow = readings.arrow else { return distance }
        return "\(distance), launch \(relativeDirection(arrow: arrow))"
    }

    /// The time element's spoken value: "about 25 minutes, rough guess, assumes a slow
    /// pace". "~" is never left to the speech engine.
    static func spokenTimeHome(_ readings: BackToLaunchReadings) -> String? {
        if readings.isAtLaunch { return nil }
        guard let timeHome = readings.timeHome else { return unknownTimeHome.lowercased() }
        let rough = isRough(readings)
        var words = (rough ? "about " : "") + spokenDuration(rough ? roughTimeHome(timeHome) : timeHome)
        if rough { words += ", rough guess" }
        if let basis = basis(readings) { words += ", " + basis.lowercased() }
        return words
    }

    /// The bearing element's spoken value: "270 degrees true, arrow relative to your course".
    static func spokenBearing(_ readings: BackToLaunchReadings) -> String? {
        guard let bearing = readings.bearing else { return nil }
        let value = "\(Int(bearing.rounded()) % 360) degrees true"
        guard let mode = arrowMode(readings) else { return value }
        return "\(value), \(mode.prefix(1).lowercased() + mode.dropFirst())"
    }

    /// "1 h 47 min" as "1 hour 47 minutes".
    static func spokenDuration(_ seconds: Double) -> String {
        Formatting.duration(seconds).split(separator: " ").unitPairs().map { number, unit in
            let one = number == "1"
            let word =
                switch unit {
                case "h": one ? "hour" : "hours"
                case "min": one ? "minute" : "minutes"
                case "s": one ? "second" : "seconds"
                default: String(unit)
                }
            return "\(number) \(word)"
        }.joined(separator: " ")
    }

    /// A displayed distance with its unit in words: "1.27 nm" as "1.27 nautical miles".
    static func spokenQuantity(_ text: String) -> String {
        let parts = text.split(whereSeparator: { $0 == " " || $0 == "\u{00A0}" }).map(String.init)
        guard parts.count == 2 else { return text }
        let unit =
            switch parts[1] {
            case "m": "meters"
            case "km": "kilometers"
            case "nm": "nautical miles"
            case "mi": "miles"
            case "ft": "feet"
            default: parts[1]
            }
        return "\(parts[0]) \(unit)"
    }
}

extension Array where Element == Substring {
    /// Number and unit pairs from "1 h 47 min".
    fileprivate func unitPairs() -> [(Substring, Substring)] {
        stride(from: 0, to: count - 1, by: 2).map { (self[$0], self[$0 + 1]) }
    }
}

/// A Watch alert automatically moves to Launch. Let the page transition and a tap
/// meant for the previous page finish before accepting a session-long dismissal.
struct HeadingBackGuard: Equatable {
    let readyAt: ContinuousClock.Instant

    init(presentedAt: ContinuousClock.Instant) {
        readyAt = presentedAt.advanced(by: .milliseconds(1500))
    }

    func acceptsTap(at time: ContinuousClock.Instant) -> Bool { time >= readyAt }
}
