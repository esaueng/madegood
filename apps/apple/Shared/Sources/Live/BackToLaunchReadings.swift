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

    /// `elapsed` is the session's elapsed time now, s, which dates the estimate's fix.
    init(_ estimate: ReturnToLaunch.Estimate, elapsed: Double) {
        distance = estimate.distance
        isAtLaunch = estimate.isAtLaunch
        bearing = estimate.bearing
        arrow = estimate.arrow
        isCourseRelative = estimate.isCourseRelative
        timeHome = estimate.timeHome
        basis = estimate.basis?.rawValue
        fixAge = max(0, elapsed - estimate.t)
    }

    /// The latest estimate's readings at session time `t`, s (the engine's clock), with the
    /// fix's age at `t`; nil before a fix or once it is older than `freshFor`.
    init?(_ tracker: ReturnToLaunch?, at t: Double) {
        guard let estimate = tracker?.estimate(at: t) else { return nil }
        self.init(estimate, elapsed: t)
    }

    /// Whether the fix is still within `ReturnToLaunch.Config.freshFor` once the readings
    /// themselves are `age` s old (a mirrored snapshot's age; 0 for this device's own).
    func isFresh(readingsAge age: TimeInterval) -> Bool {
        (fixAge ?? 0) + max(0, age) <= ReturnToLaunch.Config().freshFor
    }
}

/// The words the watch and iPhone show for back to launch.
enum BackToLaunchText {
    static let notForNavigation = "Not for navigation"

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
}
