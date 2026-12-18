/// One value from a boat's instruments (Phase 6, #129): what NMEA 0183 sentences
/// (`NMEADecoder`) and Signal K deltas (`SignalKDelta`) decode to. SI units, as
/// everywhere in WaterKit: m, m/s, degrees, pascals; temperatures in °C, as
/// `WaterWeather`; engine speed in revolutions per second. See docs/instruments.md.
///
/// Angles relative to the bow are signed, in (-180, 180], positive to starboard (as
/// Signal K's). Directions are in [0, 360). Wind directions are where the wind blows
/// from.
public enum InstrumentReading: Equatable, Sendable {
    /// Apparent wind angle off the bow, degrees.
    case apparentWindAngle(Double)
    /// Apparent wind speed, m/s.
    case apparentWindSpeed(Double)
    /// True wind angle off the bow, referenced to the water, degrees.
    case trueWindAngle(Double)
    /// True wind speed referenced to the water, m/s.
    case trueWindSpeed(Double)
    /// True wind direction over ground, degrees true, where it blows from.
    case windDirection(Double)
    /// True wind speed over ground, m/s.
    case windSpeedOverGround(Double)
    /// Depth, m, below the transducer, the surface or the keel.
    case depth(Double, below: DepthReference)
    /// Speed through the water, m/s.
    case speedThroughWater(Double)
    /// Heading, degrees true.
    case headingTrue(Double)
    /// Heading, degrees magnetic (deviation applied, if the source gave it).
    case headingMagnetic(Double)
    /// Magnetic variation, degrees, east positive.
    case magneticVariation(Double)
    /// Position, degrees (WGS 84).
    case position(latitude: Double, longitude: Double)
    /// Speed over ground, m/s.
    case speedOverGround(Double)
    /// Course over ground, degrees true.
    case courseOverGroundTrue(Double)
    /// Course over ground, degrees magnetic.
    case courseOverGroundMagnetic(Double)
    /// The source's UTC time, seconds since 1970.
    case time(Double)
    /// Water temperature, °C.
    case waterTemperature(Double)
    /// Outside air temperature, °C.
    case airTemperature(Double)
    /// Outside air pressure, Pa.
    case airPressure(Double)
    /// An engine's speed, revolutions per second, by the source's engine ID.
    case engineRevolutions(engine: String, Double)

    public enum DepthReference: String, Sendable, CaseIterable {
        case transducer, surface, keel
    }
}

/// A reading with where it came from: an NMEA talker ID (`II`, `GP`, ...) or a Signal K
/// source, and the source's own time for it when it gave one (a tag block's `c:`, a
/// Signal K update's timestamp), seconds since 1970.
public struct InstrumentSample: Equatable, Sendable {
    public var reading: InstrumentReading
    public var source: String
    public var time: Double?

    public init(_ reading: InstrumentReading, source: String, time: Double? = nil) {
        self.reading = reading
        self.source = source
        self.time = time
    }
}

extension InstrumentReading {
    /// Whether every number in it is finite: decoders drop the rest.
    var isFinite: Bool {
        switch self {
        case .apparentWindAngle(let v), .apparentWindSpeed(let v), .trueWindAngle(let v), .trueWindSpeed(let v),
            .windDirection(let v), .windSpeedOverGround(let v), .depth(let v, _), .speedThroughWater(let v),
            .headingTrue(let v), .headingMagnetic(let v), .magneticVariation(let v), .speedOverGround(let v),
            .courseOverGroundTrue(let v), .courseOverGroundMagnetic(let v), .time(let v), .waterTemperature(let v),
            .airTemperature(let v), .airPressure(let v), .engineRevolutions(_, let v):
            return v.isFinite
        case .position(let latitude, let longitude):
            return latitude.isFinite && longitude.isFinite
        }
    }
}

enum InstrumentUnits {
    static let knot = 1852.0 / 3600.0
    static let kilometrePerHour = 1 / 3.6
    static let statuteMilePerHour = 1609.344 / 3600.0
    static let foot = 0.3048
    static let fathom = 1.8288
    static let bar = 100_000.0
    static let inchOfMercury = 3386.389
    static let absoluteZero = 273.15

    /// Degrees in [0, 360).
    static func direction(_ degrees: Double) -> Double {
        let d = degrees.truncatingRemainder(dividingBy: 360)
        return d < 0 ? d + 360 : d
    }

    /// Degrees in (-180, 180].
    static func relative(_ degrees: Double) -> Double {
        var d = degrees.truncatingRemainder(dividingBy: 360)
        if d > 180 { d -= 360 }
        if d <= -180 { d += 360 }
        return d
    }

    static func degrees(radians: Double) -> Double { radians * 180 / .pi }
}
