import Foundation

/// Watches a swing circle. Distances (including horizontal accuracy) are in metres,
/// bearings in degrees true, and fix timestamps in seconds on the caller's monotonic clock.
public struct AnchorAlarm: Sendable {
    public static let maximumAccuracy = 25.0
    // Treat optimistic GPS estimates as at least this uncertain near the boundary.
    private static let minimumOutsideAccuracy = 5.0
    public static let confirmationFixCount = 3
    /// Outside evidence lapses when the next confidently outside fix comes more than this
    /// long after the previous one, s: three fixes minutes apart are not persistent drift.
    public static let evidenceGap = 60.0
    public static let snoozeDuration = 120.0
    public static let radiusRange = 10.0...500.0

    public struct Point: Codable, Equatable, Sendable {
        public let latitude: Double
        public let longitude: Double

        public init?(latitude: Double, longitude: Double) {
            guard (-90...90).contains(latitude), (-180...180).contains(longitude) else { return nil }
            self.latitude = latitude
            self.longitude = longitude
        }
    }

    public struct Reading: Sendable {
        public let distance: Double
        /// Nil at the anchor itself, where there is no direction back to it.
        public let bearing: Double?
    }

    /// Where one usable fix puts the boat, given its accuracy. The alarm decides with
    /// this, and the swing gauge shows the same value, so the two never disagree.
    public enum Placement: Equatable, Sendable {
        /// The whole accuracy circle is inside the radius: distance + accuracy < radius.
        case inside
        /// The accuracy circle crosses the radius and the fix itself is within it.
        case edgeInside
        /// The accuracy circle crosses the radius and the fix itself is beyond it, but
        /// not confidently outside.
        case edgeOutside
        /// Confidently outside: distance − max(accuracy, 5 m) > radius.
        case outside
    }

    public enum FixAssessment: Equatable, Sendable {
        case unusable
        /// Inside, or crossing the boundary with the fix within the radius while no fix
        /// since the last confidently inside one was beyond it. Renews the GPS backup.
        case withinOrUncertain
        /// Crossing the boundary with the fix beyond the radius, or within it after one
        /// that was beyond it with no confidently inside fix since. Keeps the drift
        /// evidence but does not renew the GPS backup, so sustained ambiguity sounds it.
        case uncertainBeyondRadius
        case outside
        case driftConfirmed
    }

    public let anchor: Point
    public let radius: Double
    public private(set) var isDrifting = false

    private var lastFixTime: Double?
    private var outsideCount = 0
    private var lastOutsideTime: Double?
    /// A fix beyond the radius (edge or outside) since the last confidently inside one.
    private var beyondSinceInside = false

    public init?(anchor: Point, radius: Double, confirmedOutside: Bool = false) {
        guard Self.radiusRange.contains(radius),
            Point(latitude: anchor.latitude, longitude: anchor.longitude) != nil
        else { return nil }
        self.anchor = anchor
        self.radius = radius
        isDrifting = confirmedOutside
    }

    public func reading(at boat: Point) -> Reading {
        let distance = Geo.distance(
            lat1: boat.latitude, lon1: boat.longitude, lat2: anchor.latitude, lon2: anchor.longitude)
        let bearing =
            distance < 0.001
            ? nil
            : Geo.bearing(
                lat1: boat.latitude, lon1: boat.longitude, lat2: anchor.latitude, lon2: anchor.longitude)
        return Reading(distance: distance, bearing: bearing)
    }

    public func isClearlyOutside(at boat: Point, accuracy: Double) -> Bool {
        Self.placement(distance: reading(at: boat).distance, accuracy: accuracy, radius: radius) == .outside
    }

    /// Where a fix with this accuracy places the boat. Nil when the accuracy is unknown,
    /// negative or worse than `maximumAccuracy`: such a fix cannot place the boat.
    public func placement(at boat: Point, accuracy: Double?) -> Placement? {
        guard let accuracy, (0...Self.maximumAccuracy).contains(accuracy) else { return nil }
        return Self.placement(distance: reading(at: boat).distance, accuracy: accuracy, radius: radius)
    }

    public static func placement(distance: Double, accuracy: Double, radius: Double) -> Placement {
        if distance - max(accuracy, minimumOutsideAccuracy) > radius { return .outside }
        if distance + accuracy < radius { return .inside }
        return distance <= radius ? .edgeInside : .edgeOutside
    }

    /// Returns true when a run first confirms drift.
    @discardableResult
    public mutating func ingest(_ fix: GPSFix) -> Bool {
        assess(fix) == .driftConfirmed
    }

    /// A confidently inside fix clears drift and outside evidence. Fixes crossing the
    /// boundary and unusable fixes leave the evidence intact; it lapses when confidently
    /// outside fixes are more than `evidenceGap` apart.
    public mutating func assess(_ fix: GPSFix) -> FixAssessment {
        guard fix.t.isFinite, lastFixTime.map({ fix.t > $0 }) ?? true,
            let boat = Point(latitude: fix.latitude, longitude: fix.longitude),
            let placement = placement(at: boat, accuracy: fix.horizontalAccuracy)
        else { return .unusable }
        lastFixTime = fix.t
        switch placement {
        case .inside:
            isDrifting = false
            outsideCount = 0
            lastOutsideTime = nil
            beyondSinceInside = false
            return .withinOrUncertain
        case .edgeInside:
            // Fixes alternating either side of the radius (39 m and 44 m ±10 m at 40 m)
            // must not keep the backup quiet while none can confirm drift.
            return beyondSinceInside ? .uncertainBeyondRadius : .withinOrUncertain
        case .edgeOutside:
            beyondSinceInside = true
            return .uncertainBeyondRadius
        case .outside:
            beyondSinceInside = true
            guard !isDrifting else { return .outside }
            if let last = lastOutsideTime, fix.t - last > Self.evidenceGap { outsideCount = 0 }
            lastOutsideTime = fix.t
            outsideCount += 1
            isDrifting = outsideCount == Self.confirmationFixCount
            return isDrifting ? .driftConfirmed : .outside
        }
    }

    public func snoozeDeadline(afterStopAt time: Double) -> Double? {
        isDrifting ? time + Self.snoozeDuration : nil
    }
}
