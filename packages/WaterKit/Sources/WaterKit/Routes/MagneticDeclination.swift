import Foundation

/// Magnetic declination (variation) from the World Magnetic Model, so bearings kept in
/// degrees true can be shown magnetic for steering by compass. Pure Swift: a degree-12
/// spherical-harmonic synthesis of the model's Gauss coefficients, as in the WMM technical
/// report, checked against NOAA's published test values.
///
/// Declination is positive east: magnetic = true − declination.
public enum MagneticDeclination {
    /// A WMM coefficient set.
    struct Model: Sendable {
        var name: String
        /// Decimal year of the coefficients.
        var epoch: Double
        /// The model is valid from `epoch` up to (not including) this decimal year.
        var validUntil: Double
        var coefficients: [(n: Int, m: Int, g: Double, h: Double, gDot: Double, hDot: Double)]
    }

    /// The model in use.
    static let model = wmm2025
    static let maximumDegree = 12

    /// How far the compass can be trusted at a place, from the field's horizontal strength
    /// (WMM report, "blackout zones" around the magnetic poles).
    public enum Zone: String, Sendable, Hashable, Codable {
        case normal
        /// Horizontal field under 6000 nT: the compass can be unreliable.
        case caution
        /// Horizontal field under 2000 nT: the compass is unreliable; show bearings true.
        case blackout
    }

    public struct Result: Sendable, Hashable {
        /// Declination, degrees, positive east.
        public var degrees: Double
        /// Horizontal field strength, nT.
        public var horizontalIntensity: Double
        public var zone: Zone
        /// The model used, such as "WMM-2025".
        public var model: String
    }

    static let cautionIntensity = 6000.0
    static let blackoutIntensity = 2000.0

    /// The declination at a place and time: geodetic latitude and longitude in degrees
    /// (WGS 84) and height above the ellipsoid in m. Nil for invalid input, at a geographic
    /// pole (where north has no direction), or outside the model's dates.
    public static func declination(latitude: Double, longitude: Double, height: Double = 0, date: Date) -> Result? {
        declination(latitude: latitude, longitude: longitude, height: height, decimalYear: decimalYear(date))
    }

    /// The same at a decimal year (2026.5 is the middle of 2026).
    public static func declination(
        latitude: Double, longitude: Double, height: Double = 0, decimalYear: Double
    ) -> Result? {
        guard let field = field(latitude: latitude, longitude: longitude, height: height, decimalYear: decimalYear)
        else { return nil }
        let horizontal = (field.x * field.x + field.y * field.y).squareRoot()
        let degrees = atan2(field.y, field.x) * 180 / .pi
        guard degrees.isFinite, horizontal.isFinite else { return nil }
        let zone: Zone =
            horizontal < blackoutIntensity ? .blackout : horizontal < cautionIntensity ? .caution : .normal
        return Result(degrees: degrees, horizontalIntensity: horizontal, zone: zone, model: model.name)
    }

    /// A bearing in degrees true as magnetic, 0 ≤ result < 360.
    public static func magnetic(fromTrue bearing: Double, declination: Double) -> Double {
        GPSFilter.normalize(bearing - declination)
    }

    /// A magnetic bearing as degrees true, 0 ≤ result < 360.
    public static func trueBearing(fromMagnetic bearing: Double, declination: Double) -> Double {
        GPSFilter.normalize(bearing + declination)
    }

    /// `date` as a decimal year in UTC: the year plus the fraction of it gone.
    public static func decimalYear(_ date: Date) -> Double {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let year = calendar.component(.year, from: date)
        guard let start = calendar.date(from: DateComponents(year: year, month: 1, day: 1)),
            let next = calendar.date(from: DateComponents(year: year + 1, month: 1, day: 1))
        else { return .nan }
        return Double(year) + date.timeIntervalSince(start) / next.timeIntervalSince(start)
    }

    /// The field's north (x), east (y) and down (z) components in nT, in the geodetic frame.
    static func field(
        latitude: Double, longitude: Double, height: Double, decimalYear: Double
    ) -> (x: Double, y: Double, z: Double)? {
        guard latitude.isFinite, longitude.isFinite, height.isFinite, decimalYear.isFinite, abs(latitude) <= 90,
            abs(longitude) <= 360, decimalYear >= model.epoch, decimalYear < model.validUntil
        else { return nil }
        // WGS 84 ellipsoid, km.
        let semiMajor = 6378.137
        let flattening = 1 / 298.257223563
        let eccentricitySquared = flattening * (2 - flattening)
        // The model's reference radius, km.
        let referenceRadius = 6371.2

        // Geodetic to geocentric spherical coordinates.
        let phi = latitude * .pi / 180
        let lambda = longitude * .pi / 180
        let heightKm = height / 1000
        let curvature = semiMajor / (1 - eccentricitySquared * sin(phi) * sin(phi)).squareRoot()
        let p = (curvature + heightKm) * cos(phi)
        let z = (curvature * (1 - eccentricitySquared) + heightKm) * sin(phi)
        let r = (p * p + z * z).squareRoot()
        let geocentricLatitude = asin(z / r)
        // Sine and cosine of the geocentric colatitude.
        let cosTheta = sin(geocentricLatitude)
        let sinTheta = cos(geocentricLatitude)
        // At a pole north has no direction.
        guard sinTheta > 1e-9 else { return nil }

        // Associated Legendre functions in Gauss normalization and their θ-derivatives, and
        // the factors that turn Schmidt semi-normalized coefficients into Gauss ones.
        let size = maximumDegree + 1
        var legendre = [[Double]](repeating: [Double](repeating: 0, count: size), count: size)
        var derivative = legendre
        var schmidt = legendre
        legendre[0][0] = 1
        schmidt[0][0] = 1
        for n in 1...maximumDegree {
            for m in 0...n {
                if n == m {
                    legendre[n][n] = sinTheta * legendre[n - 1][n - 1]
                    derivative[n][n] = sinTheta * derivative[n - 1][n - 1] + cosTheta * legendre[n - 1][n - 1]
                } else if n == 1 {
                    legendre[1][0] = cosTheta * legendre[0][0]
                    derivative[1][0] = cosTheta * derivative[0][0] - sinTheta * legendre[0][0]
                } else {
                    let k = Double((n - 1) * (n - 1) - m * m) / Double((2 * n - 1) * (2 * n - 3))
                    let twoBack = n - 2 >= m ? legendre[n - 2][m] : 0
                    let twoBackDerivative = n - 2 >= m ? derivative[n - 2][m] : 0
                    legendre[n][m] = cosTheta * legendre[n - 1][m] - k * twoBack
                    derivative[n][m] =
                        cosTheta * derivative[n - 1][m] - sinTheta * legendre[n - 1][m] - k * twoBackDerivative
                }
                if m == 0 {
                    schmidt[n][0] = schmidt[n - 1][0] * Double(2 * n - 1) / Double(n)
                } else {
                    let factor = Double((n - m + 1) * (m == 1 ? 2 : 1)) / Double(n + m)
                    schmidt[n][m] = schmidt[n][m - 1] * factor.squareRoot()
                }
            }
        }

        // Geocentric north, east and down components.
        let years = decimalYear - model.epoch
        var north = 0.0
        var east = 0.0
        var down = 0.0
        let ratio = referenceRadius / r
        for coefficient in model.coefficients {
            let (n, m) = (coefficient.n, coefficient.m)
            guard (1...maximumDegree).contains(n), (0...n).contains(m) else { continue }
            let scale = schmidt[n][m]
            let g = (coefficient.g + years * coefficient.gDot) * scale
            let h = (coefficient.h + years * coefficient.hDot) * scale
            let radial = pow(ratio, Double(n + 2))
            let cosM = cos(Double(m) * lambda)
            let sinM = sin(Double(m) * lambda)
            let along = g * cosM + h * sinM
            north += radial * along * derivative[n][m]
            east += radial * Double(m) * (g * sinM - h * cosM) * legendre[n][m] / sinTheta
            down -= radial * Double(n + 1) * along * legendre[n][m]
        }

        // Rotate from the geocentric to the geodetic frame.
        let tilt = geocentricLatitude - phi
        return (
            north * cos(tilt) - down * sin(tilt), east, north * sin(tilt) + down * cos(tilt)
        )
    }
}
