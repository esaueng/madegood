import Foundation

/// Plain-language notes on how much to trust a man-overboard mark and the current
/// position, shared by the watch and phone screens.
enum ManOverboardNotes {
    /// The man-overboard arrow's VoiceOver label.
    static func arrowLabel(bearing: Double, arrow: Double, isCourseRelative: Bool) -> String {
        guard isCourseRelative else { return "Mark bears \(Int(bearing.rounded()) % 360) degrees true" }
        return "Mark \(BackToLaunchText.relativeDirection(arrow: arrow))"
    }

    /// Why the marked position may not be where MOB was pressed, or nil when it is a
    /// fresh fix from the moment of the press. An approximate pin always says so.
    static func markQuality(_ mark: ManOverboard.Mark) -> String? {
        // Both times come from the device that marked, so they compare on one clock.
        let after = mark.positionOffset
        if mark.isApproximatePin {
            if after > 1 {
                return "Approximate mark — position from \(Formatting.duration(after)) after MOB was pressed"
            }
            let before = max(mark.positionAge, -after)
            if before > ManOverboard.freshFor || mark.isApproximate == true {
                return "Approximate mark — position from \(Formatting.duration(before)) before MOB was pressed"
            }
            return "Approximate mark — GPS accuracy was poor"
        }
        if after > 1 {
            return "Position from \(Formatting.duration(after)) after MOB was pressed"
        }
        return nil
    }

    /// Why this device cannot mark or steer back, and what to do about it.
    static func locationIssue(_ issue: ManOverboard.LocationIssue) -> String {
        switch issue {
        case .denied: "Location access is off. Allow it in Settings."
        case .restricted: "Location is restricted on this device."
        case .reducedAccuracy: "Precise location is off. Turn it on in Settings."
        case .unavailable: "Location is unavailable."
        }
    }

    /// Which device marked the target, when that is worth saying.
    static func origin(_ mark: ManOverboard.Mark) -> String {
        mark.origin == .watch ? "Marked on Apple Watch" : "Marked on this device"
    }

    /// Why there is no guidance now: no position yet, or the last one is too old.
    static func waiting(positionAge: TimeInterval?, hasMark: Bool) -> String {
        guard hasMark else { return "Getting a position to mark" }
        guard let positionAge else { return "Waiting for GPS" }
        return "No GPS — last fix \(Formatting.duration(positionAge)) ago"
    }
}
