import Foundation
import WaterKit

/// Back to launch on the live screens (docs/metrics.md "Back to launch and turnaround"),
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
    /// The turnaround budget and the time left before turning back, s; nil when the alert is
    /// off. The margin is negative once past it.
    var budget: Double?
    var margin: Double?
    /// How old the estimate's fix was when these readings were made, s. Nil from older
    /// watch apps (taken as 0).
    var fixAge: Double?

    init(_ estimate: ReturnToLaunch.Estimate, elapsed: Double, alert: TurnaroundAlert?) {
        distance = estimate.distance
        isAtLaunch = estimate.isAtLaunch
        bearing = estimate.bearing
        arrow = estimate.arrow
        isCourseRelative = estimate.isCourseRelative
        timeHome = estimate.timeHome
        basis = estimate.basis?.rawValue
        budget = alert?.budget
        margin = alert?.margin(elapsed: elapsed, estimate: estimate)
        fixAge = max(0, elapsed - estimate.t)
    }

    /// Whether the fix is still within `ReturnToLaunch.Config.freshFor` once the readings
    /// themselves are `age` s old (a mirrored snapshot's age; 0 for this device's own).
    func isFresh(readingsAge age: TimeInterval) -> Bool {
        (fixAge ?? 0) + max(0, age) <= ReturnToLaunch.Config().freshFor
    }
}

/// Which sessions' turnaround alerts this device has already announced (haptic and banner),
/// so each is announced once: also when the first state seen is already "turned back" (a
/// mirror reconnecting after the watch fired), and never again when a view is recreated or
/// the app relaunches during the same workout. Stored in UserDefaults, keeping only the
/// latest `limit` sessions, so the list prunes itself as sessions end and new ones start.
@MainActor
final class TurnaroundDelivery {
    static let key = "turnaround.announcedSessions"
    static let limit = 20
    static let shared = TurnaroundDelivery(defaults: .standard)

    private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    /// Announced session IDs, oldest first.
    var announced: [UUID] {
        (defaults.stringArray(forKey: Self.key) ?? []).compactMap(UUID.init(uuidString:))
    }

    /// True the first time `session` is seen turned back; false otherwise.
    func claim(session: UUID?, turnedBack: Bool) -> Bool {
        guard turnedBack, let session else { return false }
        var ids = announced
        guard !ids.contains(session) else { return false }
        ids.append(session)
        defaults.set(ids.suffix(Self.limit).map(\.uuidString), forKey: Self.key)
        return true
    }
}

/// The words the watch and iPhone show for back to launch and the turnaround alert.
enum BackToLaunchText {
    static let notForNavigation = "Not for navigation"
    static let turnBack = "Turn back"

    /// "Launch · 270° true" (or relative to the course, which needs no "true").
    static func bearing(_ readings: BackToLaunchReadings) -> String {
        guard let bearing = readings.bearing else { return "At launch" }
        return "Launch · \(Int(bearing.rounded()) % 360)°\(readings.isCourseRelative ? "" : " true")"
    }

    /// "Home in 25 min", or what is missing.
    static func timeHome(_ readings: BackToLaunchReadings) -> String {
        if readings.isAtLaunch { return "At launch" }
        guard let timeHome = readings.timeHome else { return "Home time not known yet" }
        // The conservative guess is rough: marked as approximate.
        let approximate = readings.basis.flatMap(ReturnToLaunch.Basis.init(rawValue:)) == .conservative
        return "Home in \(approximate ? "~" : "")\(Formatting.duration(timeHome))"
    }

    /// Where the time home came from.
    static func basis(_ readings: BackToLaunchReadings) -> String? {
        switch readings.basis.flatMap(ReturnToLaunch.Basis.init(rawValue:)) {
        case .returnTravel: "At your speed toward launch"
        case .outbound: "Guess: \(Int((ReturnToLaunch.Config().outboundFactor * 100).rounded()))% of your speed so far"
        case .conservative: "Rough guess at a slow pace"
        case nil: nil
        }
    }

    /// "Turn back in 12 min", "Turn back now", or nil with the alert off. Only from a current
    /// reading: without one (none yet, or too old) there is no instruction, as the boat may
    /// already be home. Neither at launch: there is nowhere to turn back to.
    static func turnaround(_ readings: BackToLaunchReadings?, turnedBack: Bool) -> String? {
        guard let readings, !readings.isAtLaunch else { return nil }
        if isDue(margin: readings.margin, turnedBack: turnedBack) { return "Turn back now" }
        guard let margin = readings.margin else { return nil }
        return "Turn back in \(Formatting.duration(margin))"
    }

    /// The alert has fired, or the budget is used up.
    static func isDue(margin: Double?, turnedBack: Bool) -> Bool {
        turnedBack || (margin.map { $0 <= 0 } ?? false)
    }

    /// Budget choices in the settings: "Off", "30 min", "1 h 30 min".
    static func budget(minutes: Int?) -> String {
        guard let minutes else { return "Off" }
        return Formatting.duration(Double(minutes) * 60)
    }
}
