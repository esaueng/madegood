import Foundation

// Routes and waypoints for voyages (docs/voyage-navigation.md, docs/metrics.md "Following a
// route"). Not for navigation. SI units and degrees true inside, as everywhere.

/// A named position a route can pass through. Waypoints are shared: several routes can use
/// the same one, and editing it moves it in every route.
public struct Waypoint: Sendable, Hashable, Codable, Identifiable {
    /// Arrival radius a new waypoint gets, m (about 0.05 nmi): wide enough for GPS noise and
    /// a boat that cannot stop on the spot, close enough to mean "here".
    public static let defaultArrivalRadius = 100.0
    /// The arrival radius is kept within this range, m.
    public static let arrivalRadiusRange = 10.0...5_000.0
    /// Names longer than this, in characters, are cut.
    public static let maximumNameLength = 100

    public var id: UUID
    public var name: String
    /// Degrees, WGS 84.
    public var latitude: Double
    public var longitude: Double
    /// Inside this distance the waypoint is reached, m.
    public var arrivalRadius: Double

    public init(
        id: UUID = UUID(), name: String, latitude: Double, longitude: Double,
        arrivalRadius: Double = Waypoint.defaultArrivalRadius
    ) {
        self.id = id
        self.name = name
        self.latitude = latitude
        self.longitude = longitude
        self.arrivalRadius = arrivalRadius
    }

    /// Finite coordinates on the globe and a finite, positive arrival radius.
    public var isValid: Bool {
        latitude.isFinite && longitude.isFinite && abs(latitude) <= 90 && abs(longitude) <= 180
            && arrivalRadius.isFinite && arrivalRadius > 0
    }

    /// `radius` kept within `arrivalRadiusRange`; the default when not finite.
    public static func clampedArrivalRadius(_ radius: Double) -> Double {
        guard radius.isFinite else { return defaultArrivalRadius }
        return min(max(radius, arrivalRadiusRange.lowerBound), arrivalRadiusRange.upperBound)
    }

    /// `name` as one line of plain display text: line breaks and tabs become spaces; other
    /// control and format characters (bidirectional overrides among them) are removed, except
    /// the zero-width joiner emoji need; surrounding white space is trimmed; at most
    /// `maximumNameLength` characters.
    public static func cleanName(_ name: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in name.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .lineSeparator, .paragraphSeparator:
                scalars.append(" ")
            case .control:
                if scalar == "\t" || scalar == "\n" || scalar == "\r" { scalars.append(" ") }
            case .format:
                if scalar == "\u{200D}" { scalars.append(scalar) }
            case .surrogate, .privateUse, .unassigned:
                continue
            default:
                if !scalar.properties.isNoncharacterCodePoint { scalars.append(scalar) }
            }
        }
        let text = String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
        return String(text.prefix(maximumNameLength))
    }
}

/// An ordered list of waypoints to follow. Legs are great circles between consecutive
/// waypoints.
public struct Route: Sendable, Hashable, Codable, Identifiable {
    public var id: UUID
    public var name: String
    /// The waypoints in order, by ID. The same waypoint may appear more than once (out and
    /// back), but not twice in a row.
    public var waypointIDs: [UUID]
    public var created: Date
    public var modified: Date

    public init(id: UUID = UUID(), name: String, waypointIDs: [UUID], created: Date, modified: Date? = nil) {
        self.id = id
        self.name = name
        self.waypointIDs = waypointIDs
        self.created = created
        self.modified = modified ?? created
    }

    /// Why a route cannot be followed.
    public enum Problem: Error, Sendable, Hashable {
        case empty
        /// A waypoint ID with no waypoint.
        case missingWaypoint(UUID)
        case invalidWaypoint(UUID)
    }

    /// The route's waypoints in order, looked up in `waypoints`.
    public func resolved(in waypoints: [Waypoint]) throws(Problem) -> [Waypoint] {
        let byID = Dictionary(waypoints.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        guard !waypointIDs.isEmpty else { throw .empty }
        return try waypointIDs.map { id throws(Problem) in
            guard let waypoint = byID[id] else { throw .missingWaypoint(id) }
            guard waypoint.isValid else { throw .invalidWaypoint(id) }
            return waypoint
        }
    }

    /// The same route the other way round.
    public func reversed(modified: Date) -> Route {
        var route = self
        route.waypointIDs.reverse()
        route.modified = modified
        return route
    }
}

/// A route's legs, for the planner: each leg's great-circle distance and initial course.
public struct RouteLeg: Sendable, Hashable {
    public var from: Waypoint
    public var to: Waypoint
    /// Great-circle distance, m.
    public var distance: Double
    /// Initial great-circle course, degrees true; nil for a leg of zero length.
    public var initialCourse: Double?

    public init(from: Waypoint, to: Waypoint) {
        self.from = from
        self.to = to
        distance = Geo.distance(lat1: from.latitude, lon1: from.longitude, lat2: to.latitude, lon2: to.longitude)
        initialCourse =
            distance > RouteGeometry.zeroLength
            ? Geo.bearing(lat1: from.latitude, lon1: from.longitude, lat2: to.latitude, lon2: to.longitude) : nil
    }

    /// The legs between consecutive waypoints.
    public static func legs(of waypoints: [Waypoint]) -> [RouteLeg] {
        zip(waypoints, waypoints.dropFirst()).map { RouteLeg(from: $0, to: $1) }
    }

    /// Total length of `waypoints` along its legs, m.
    public static func length(of waypoints: [Waypoint]) -> Double {
        legs(of: waypoints).reduce(0) { $0 + $1.distance }
    }

    /// Time to sail `waypoints` at `speed` m/s, s; nil unless the speed is finite and positive.
    public static func duration(of waypoints: [Waypoint], at speed: Double) -> Double? {
        guard speed.isFinite, speed > 0 else { return nil }
        return length(of: waypoints) / speed
    }
}
