import Foundation

/// Great-circle leg geometry on a spherical Earth (`Geo.earthRadius`), done with unit
/// vectors (n-vectors) so that legs across the antimeridian and near the poles need no
/// special cases. Accurate to about 0.5 % against WGS 84, like `Geo`.
public enum RouteGeometry {
    /// Legs shorter than this have no direction, m.
    public static let zeroLength = 1.0
    /// Within this distance of the line abeam a leg's end, a position is neither before nor
    /// past it, m.
    public static let abeamMargin = 1.0

    /// A unit vector from the Earth's center: x toward 0° N 0° E, y toward 0° N 90° E,
    /// z toward the north pole.
    struct Vector: Hashable {
        var x: Double
        var y: Double
        var z: Double

        init(x: Double, y: Double, z: Double) {
            self.x = x
            self.y = y
            self.z = z
        }

        init(latitude: Double, longitude: Double) {
            let phi = latitude * .pi / 180
            let lambda = longitude * .pi / 180
            self.init(x: cos(phi) * cos(lambda), y: cos(phi) * sin(lambda), z: sin(phi))
        }

        func dot(_ other: Vector) -> Double { x * other.x + y * other.y + z * other.z }

        func cross(_ other: Vector) -> Vector {
            Vector(x: y * other.z - z * other.y, y: z * other.x - x * other.z, z: x * other.y - y * other.x)
        }

        var length: Double { sqrt(dot(self)) }

        var normalized: Vector? {
            let length = length
            guard length > 0, length.isFinite else { return nil }
            return Vector(x: x / length, y: y / length, z: z / length)
        }
    }

    /// Where a position is relative to one leg.
    public struct LegPosition: Sendable, Hashable {
        /// Distance off the leg's great circle, m: positive to the right of the leg (looking
        /// from its start to its end), negative to the left.
        public var crossTrack: Double
        /// Whether the position is past the line through the leg's end at right angles to the
        /// leg (on the far side of it from the leg's start) by more than `abeamMargin`.
        public var isPastEnd: Bool
        /// Whether it is before that line (on the leg's start side) by more than
        /// `abeamMargin`. A position within the margin of the line is neither, whatever the
        /// rounding.
        public var isBeforeEnd: Bool
    }

    /// The position of (`latitude`, `longitude`) relative to the leg from `from` to `to`;
    /// nil for a leg shorter than `zeroLength` (it has no direction) or invalid input.
    public static func position(
        latitude: Double, longitude: Double, from: (latitude: Double, longitude: Double),
        to: (latitude: Double, longitude: Double)
    ) -> LegPosition? {
        guard
            [latitude, longitude, from.latitude, from.longitude, to.latitude, to.longitude].allSatisfy(\.isFinite)
        else { return nil }
        guard
            Geo.distance(lat1: from.latitude, lon1: from.longitude, lat2: to.latitude, lon2: to.longitude)
                >= zeroLength
        else { return nil }
        let a = Vector(latitude: from.latitude, longitude: from.longitude)
        let b = Vector(latitude: to.latitude, longitude: to.longitude)
        let p = Vector(latitude: latitude, longitude: longitude)
        // The great circle's pole: to the left of travel from a to b.
        guard let pole = a.cross(b).normalized else { return nil }
        let left = max(-1, min(1, p.dot(pole)))
        // The direction of travel at b, along the leg.
        let ahead = pole.cross(b)
        // The distance from the line abeam b, along the great circle through p at right angles
        // to it: positive past the line.
        let along = asin(max(-1, min(1, p.dot(ahead)))) * Geo.earthRadius
        return LegPosition(
            crossTrack: -asin(left) * Geo.earthRadius, isPastEnd: along > abeamMargin, isBeforeEnd: along < -abeamMargin)
    }
}
