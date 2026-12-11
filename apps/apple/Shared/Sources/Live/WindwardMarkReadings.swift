import Foundation
import WaterKit

/// The windward mark on the live screens (docs/metrics.md "Windward mark and laylines"),
/// from the watch's recorder or its mirror. SI units, degrees true. Present only while the
/// reading's fix is fresh (`WindwardMarkTracker.Config.freshFor`).
///
/// Every field but the distance is optional and the layline is carried as strings, so a
/// phone decodes a snapshot from an older or newer watch app: an unknown state reads as no
/// layline, never as a wrong one. The laylines are the watch's alone: the mirror and the
/// iPhone's card drop them (`withoutLaylines`), since the iPhone cannot tell by its own clock
/// when the watch's hold on the user's wind ends.
struct WindwardMarkReadings: Codable, Equatable, Sendable {
    /// Great-circle distance to the mark, m.
    var distance: Double
    /// Within `atMarkRadius`: no bearing, arrow or layline.
    var isAtMark: Bool?
    /// Bearing to the mark, degrees true.
    var bearing: Double?
    /// Arrow rotation: relative to the course when `isCourseRelative`, else from true north.
    var arrow: Double?
    var isCourseRelative: Bool?
    /// VMG toward the mark, m/s (negative: going away).
    var vmc: Double?
    /// Time to the mark at that VMG, s.
    var timeToMark: Double?
    /// `inside`, `reached` or `unavailable`.
    var layline: String?
    /// `LaylineSide` raw value while `reached`.
    var laylineSide: String?
    /// Degrees past the layline while `reached`.
    var laylineBeyond: Double?
    /// `LaylineGate` raw value while `unavailable`.
    var laylineGate: String?
    /// The wind and tacking angle the laylines use, degrees.
    var windFrom: Double?
    var tackAngle: Double?
    var tackAngleMeasured: Bool?
    /// How old the reading's fix was when these readings were made, s.
    var fixAge: Double?
    /// `WindHoldEnd` raw value once the hold on the user's wind has ended, whatever the
    /// layline shows (at the mark, say): a layline banner then goes at once (Sol re-check of
    /// #306, aefd334, 3). Watch only, like the laylines.
    var windHoldEnded: String?

    init(_ reading: WindwardMarkReading, elapsed: Double) {
        distance = reading.distance
        isAtMark = reading.isAtMark
        bearing = reading.bearing
        arrow = reading.arrow
        isCourseRelative = reading.isCourseRelative
        vmc = reading.vmc
        timeToMark = reading.timeToMark
        switch reading.layline {
        case .inside:
            layline = "inside"
        case .reached(let side, let beyond):
            layline = "reached"
            laylineSide = side.rawValue
            laylineBeyond = beyond
        case .unavailable(let gate):
            layline = "unavailable"
            laylineGate = gate.rawValue
        }
        windFrom = reading.windFrom
        tackAngle = reading.tackAngle
        tackAngleMeasured = reading.tackAngle == nil ? nil : reading.tackAngleIsMeasured
        fixAge = max(0, elapsed - reading.t)
    }

    /// The tracker's latest reading at session time `t` (the engine's clock), with the fix's
    /// age at `t`; nil without a mark, before a fix or once the fix is older than `freshFor`.
    /// The laylines are held by `continuous` (`HoldClock`; `t` if nil), checked now
    /// (`WindwardMarkTracker.reading(at:continuous:)`).
    init?(_ tracker: WindwardMarkTracker?, at t: Double, continuous: Double? = nil) {
        guard let tracker, tracker.mark != nil, let reading = tracker.reading(at: t, continuous: continuous) else {
            return nil
        }
        self.init(reading, elapsed: t)
        windHoldEnded = tracker.holdEnded?.rawValue
    }

    /// Whether the fix is still within `freshFor` once the readings themselves are `age` s
    /// old (a mirrored snapshot's age; 0 for this device's own).
    func isFresh(readingsAge age: TimeInterval) -> Bool {
        (fixAge ?? 0) + max(0, age) <= WindwardMarkTracker.Config().freshFor
    }

    /// These readings without the laylines or the wind they use: what the watch mirrors and
    /// the iPhone shows. A snapshot's age on the iPhone rests on the two devices' clocks, so
    /// the iPhone could show a layline after the watch's hold on the wind has ended; the watch
    /// alone shows them.
    func withoutLaylines() -> WindwardMarkReadings {
        var readings = self
        (readings.layline, readings.laylineSide, readings.laylineBeyond, readings.laylineGate) = (nil, nil, nil, nil)
        (readings.windFrom, readings.tackAngle, readings.tackAngleMeasured) = (nil, nil, nil)
        readings.windHoldEnded = nil
        return readings
    }

    /// Whether these readings show laylines or the wind they use.
    var showsLaylines: Bool { windFrom != nil || layline == "inside" || layline == "reached" }

    /// These readings as they stand at `now` on the continuous clock: once `holdUntil` (the
    /// hold on the user's wind, `HoldClock`) has passed, or without one, the laylines and the
    /// wind they use go, with the expiry's reason, however recently they were cached. The
    /// watch page decides by the clock when it draws, not by the recorder's next refresh (Sol
    /// re-check of #306, ccdc976, 2). Past the deadline the expiry's reason also replaces a
    /// cached estimate gate (no estimate, light air, low confidence, mark downwind), which it
    /// comes before (re-check of aefd334, 4); at the mark, with no wind set, or with the hold
    /// already ended, the readings stand.
    func asOf(_ now: ContinuousClock.Instant, holdUntil: ContinuousClock.Instant?) -> WindwardMarkReadings {
        // With a deadline still ahead, the readings stand; without one, only laylines go.
        guard holdUntil.map({ now >= $0 }) ?? showsLaylines, layline != nil else { return self }
        let kept: [LaylineGate] = [.atMark, .windNotSet, .windShifted, .windExpired]
        if !showsLaylines, case .unavailable(let gate)? = laylineStatus, kept.contains(gate) { return self }
        var readings = self
        (readings.layline, readings.laylineSide, readings.laylineBeyond) = ("unavailable", nil, nil)
        readings.laylineGate = LaylineGate.windExpired.rawValue
        (readings.windFrom, readings.tackAngle, readings.tackAngleMeasured) = (nil, nil, nil)
        readings.windHoldEnded = readings.windHoldEnded ?? WindHoldEnd.expired.rawValue
        return readings
    }

    /// The layline status, or nil for a state this app does not know.
    var laylineStatus: LaylineStatus? {
        switch layline {
        case "inside": return .inside
        case "reached":
            guard let side = laylineSide.flatMap(LaylineSide.init(rawValue:)) else { return nil }
            return .reached(side, beyond: max(0, laylineBeyond ?? 0))
        case "unavailable":
            return laylineGate.flatMap(LaylineGate.init(rawValue:)).map { .unavailable($0) }
        default: return nil
        }
    }

    var atMark: Bool { isAtMark ?? false }
    var courseRelative: Bool { isCourseRelative ?? false }
}

/// What the watch shows about the mark besides the readings: whether there is one, a ping
/// in progress or just failed, and where the user says the wind is from.
struct WindwardMarkStatus: Equatable, Sendable {
    var hasMark = false
    var isPinging = false
    var pingFailed = false
    /// Degrees true; nil until the user sets it.
    var windSetting: Double?
}

/// A question for the user: where is the wind from? `suggested` is preselected (degrees
/// true); nil preselects nothing.
struct WindPrompt: Identifiable, Equatable, Sendable {
    let id: Int
    let suggested: Double?
}

/// The wind picker's 16 compass points, 22.5° apart. The laylines use the chosen point as the
/// wind, so they can be up to 11.25° off from the rounding alone.
enum WindDirection {
    static let names = [
        "N", "NNE", "NE", "ENE", "E", "ESE", "SE", "SSE", "S", "SSW", "SW", "WSW", "W", "WNW", "NW", "NNW",
    ]
    static let spokenNames = [
        "north", "north-northeast", "northeast", "east-northeast", "east", "east-southeast", "southeast",
        "south-southeast", "south", "south-southwest", "southwest", "west-southwest", "west", "west-northwest",
        "northwest", "north-northwest",
    ]
    static let step = 360.0 / Double(names.count)

    /// The nearest point to `degrees`.
    static func index(of degrees: Double) -> Int {
        guard degrees.isFinite else { return 0 }
        let normalized = (degrees.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360)
        return Int((normalized / step).rounded()) % names.count
    }

    static func degrees(at index: Int) -> Double {
        Double(((index % names.count) + names.count) % names.count) * step
    }

    /// "NE".
    static func name(of degrees: Double) -> String { names[index(of: degrees)] }

    /// "Wind NE", the Mark page's button.
    static func label(of degrees: Double?) -> String {
        degrees.map { "Wind \(name(of: $0))" } ?? "Set Wind"
    }

    /// "northeast, 45 degrees true".
    static func spoken(at index: Int) -> String {
        let i = ((index % names.count) + names.count) % names.count
        return "\(spokenNames[i]), \(Int(degrees(at: i).rounded())) degrees true"
    }
}

/// The words the watch and iPhone show and speak for the windward mark. As back to launch:
/// the bearing always says "true", the arrow turns with the course, and spoken directions
/// are relative to the course, never the bow.
enum WindwardMarkText {
    static let title = "Windward mark"
    static let notForNavigation = BackToLaunchText.notForNavigation
    static let empty = "Ping the mark as you pass it."
    static let ping = "Ping mark"
    static let pinging = "Pinging…"
    static let pingFailed = "No GPS fix for the mark. Ping again."
    static let atMark = "At the mark"
    static let waiting = BackToLaunchText.waiting
    static let stale = BackToLaunchText.stale
    static let staleReason = "The watch's last position is too old. Mark readings are hidden until a new one arrives."
    static let raiseWrist = BackToLaunchText.raiseWrist
    /// The iPhone card's note in place of the laylines.
    static let laylinesOnWatch = "Laylines on watch"
    static let beyondTolerance = 5.0

    private static let nbsp = "\u{00A0}"

    /// "045°\u{00A0}true".
    static func bearingValue(_ readings: WindwardMarkReadings) -> String? {
        readings.bearing.map { "\(Int($0.rounded()) % 360)°\(nbsp)true" }
    }

    /// The watch's bearing line: "Mark · 045° true", or "At the mark".
    static func bearing(_ readings: WindwardMarkReadings) -> String {
        guard let value = bearingValue(readings) else { return atMark }
        return "Mark · \(value)"
    }

    static func arrowMode(_ readings: WindwardMarkReadings, short: Bool = false) -> String? {
        guard readings.arrow != nil else { return nil }
        if short { return readings.courseRelative ? "Arrow: your course" : "Arrow: north up" }
        return readings.courseRelative ? "Arrow relative to your course" : "Arrow points from north"
    }

    /// The time to the mark, "4\u{00A0}min"; nil when not closing.
    static func timeValue(_ readings: WindwardMarkReadings) -> String? {
        guard !readings.atMark, let time = readings.timeToMark, time.isFinite else { return nil }
        return Formatting.duration(time).replacingOccurrences(of: " ", with: nbsp)
    }

    /// VMG to the mark with its sign: "4.2 kn", "−1.1 kn".
    static func vmcValue(_ readings: WindwardMarkReadings, display: LiveDisplay) -> String? {
        guard let vmc = readings.vmc, vmc.isFinite else { return nil }
        let text = display.speed(abs(vmc))
        return vmc < -0.05 ? "−\(text)" : text
    }

    /// The layline's headline: "Inside the laylines", "Port layline", "Past the port layline",
    /// or "No layline".
    static func laylineTitle(_ readings: WindwardMarkReadings) -> String {
        switch readings.laylineStatus {
        case .inside: return "Inside the laylines"
        case .reached(let side, let beyond):
            let name = side == .port ? "port" : "starboard"
            return beyond < beyondTolerance
                ? "\(name.prefix(1).uppercased() + name.dropFirst()) layline" : "Past the \(name) layline"
        case .unavailable(.atMark): return atMark
        case .unavailable, nil: return "No layline"
        }
    }

    /// The line under it: what the state means, or why there is no layline.
    static func laylineDetail(_ readings: WindwardMarkReadings) -> String? {
        switch readings.laylineStatus {
        case .inside: return "Tack to reach the mark"
        case .reached(let side, let beyond):
            let name = side == .port ? "port" : "starboard"
            return beyond < beyondTolerance
                ? "Lays the mark on \(name) tack" : "Overstood by \(Int(beyond.rounded()))°"
        case .unavailable(let gate): return reason(gate)
        case nil: return "This watch app is newer than this phone app."
        }
    }

    /// Why there is no layline.
    static func reason(_ gate: LaylineGate) -> String? {
        switch gate {
        case .windNotSet: "Set the wind to show laylines."
        case .noWind: "The wind appears after a few tacks."
        case .lightAir: "Light air: the wind estimate is too rough."
        case .lowConfidence: "The wind estimate is not sure enough yet."
        case .windShifted: "Wind has shifted. Set wind again."
        case .windExpired:
            "Laylines last \(Int((WindwardMarkTracker.Config().windHoldTime / 60).rounded())) min. Set wind again."
        case .markDownwind: "The mark is downwind of you."
        case .atMark: nil
        }
    }

    /// The tacking angle the laylines use: "Tacks 92°, yours" or "Tacks 100°, assumed".
    static func tackAngle(_ readings: WindwardMarkReadings) -> String? {
        guard let angle = readings.tackAngle, readings.windFrom != nil else { return nil }
        return "Tacks \(Int(angle.rounded()))°, \(readings.tackAngleMeasured == true ? "yours" : "assumed")"
    }

    // MARK: VoiceOver

    static func showsDirection(_ readings: WindwardMarkReadings, isLuminanceReduced: Bool) -> Bool {
        !isLuminanceReduced || readings.atMark
    }

    /// "420 meters, mark 40 degrees right of your course" (the direction only while the arrow
    /// is relative to the course and shown), or "25 meters, at the mark".
    static func spokenDistance(
        _ readings: WindwardMarkReadings, display: LiveDisplay, showsDirection: Bool
    ) -> String {
        let distance = BackToLaunchText.spokenQuantity(display.distance(readings.distance))
        if readings.atMark { return "\(distance), at the mark" }
        guard showsDirection, readings.courseRelative, let arrow = readings.arrow else { return distance }
        return "\(distance), mark \(BackToLaunchText.relativeDirection(arrow: arrow))"
    }

    /// "45 degrees true, arrow relative to your course".
    static func spokenBearing(_ readings: WindwardMarkReadings) -> String? {
        guard let bearing = readings.bearing else { return nil }
        let value = "\(Int(bearing.rounded()) % 360) degrees true"
        guard let mode = arrowMode(readings) else { return value }
        return "\(value), \(mode.prefix(1).lowercased() + mode.dropFirst())"
    }

    /// "4 minutes", or "not closing on the mark".
    static func spokenTime(_ readings: WindwardMarkReadings) -> String {
        guard let time = readings.timeToMark, !readings.atMark else { return "not closing on the mark" }
        return BackToLaunchText.spokenDuration(time)
    }

    /// "Port layline, lays the mark on port tack" / "No layline, light air: …".
    static func spokenLayline(_ readings: WindwardMarkReadings) -> String {
        [laylineTitle(readings), laylineDetail(readings), tackAngle(readings)].compactMap { $0 }.joined(
            separator: ", ")
    }
}
