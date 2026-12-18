#if MADEGOOD_VOYAGES
    import Foundation
    import WaterKit

    /// How a reading reads on screen. Readings stay SI; this converts for display only:
    /// speeds in knots, depths in metres, temperatures in °C, pressure in hPa.
    enum InstrumentDisplay {
        /// m/s in a knot.
        static let knot = 1852.0 / 3600.0

        static func title(_ key: InstrumentReadings.Key) -> String {
            switch key {
            case .apparentWindAngle: "Apparent wind angle"
            case .apparentWindSpeed: "Apparent wind speed"
            case .trueWindAngle: "True wind angle"
            case .trueWindSpeed: "True wind speed"
            case .windDirection: "Wind direction"
            case .windSpeedOverGround: "Wind speed over ground"
            case .speedThroughWater: "Speed through water"
            case .headingTrue: "Heading (true)"
            case .headingMagnetic: "Heading (magnetic)"
            case .magneticVariation: "Magnetic variation"
            case .speedOverGround: "Speed over ground"
            case .courseOverGroundTrue: "Course over ground (true)"
            case .courseOverGroundMagnetic: "Course over ground (magnetic)"
            case .position: "Position"
            case .depth(.transducer): "Depth below transducer"
            case .depth(.surface): "Depth below surface"
            case .depth(.keel): "Depth below keel"
            case .waterTemperature: "Water temperature"
            case .airTemperature: "Air temperature"
            case .airPressure: "Air pressure"
            case .engine(let engine): "Engine \(engine)"
            case .time: "Instrument time"
            }
        }

        static func value(_ reading: InstrumentReading) -> String {
            switch reading {
            case .apparentWindAngle(let angle), .trueWindAngle(let angle):
                relative(angle)
            case .apparentWindSpeed(let speed), .trueWindSpeed(let speed), .windSpeedOverGround(let speed),
                .speedThroughWater(let speed), .speedOverGround(let speed):
                number(speed / knot, digits: 1) + " kn"
            case .windDirection(let direction), .courseOverGroundTrue(let direction):
                bearing(direction) + " T"
            case .headingTrue(let heading):
                bearing(heading) + " T"
            case .headingMagnetic(let heading), .courseOverGroundMagnetic(let heading):
                bearing(heading) + " M"
            case .magneticVariation(let variation):
                number(abs(variation), digits: 1) + "° " + (variation < 0 ? "W" : "E")
            case .position(let latitude, let longitude):
                coordinate(latitude, positive: "N", negative: "S") + " "
                    + coordinate(longitude, positive: "E", negative: "W")
            case .depth(let depth, _):
                number(depth, digits: 1) + " m"
            case .waterTemperature(let celsius), .airTemperature(let celsius):
                number(celsius, digits: 1) + " °C"
            case .airPressure(let pascals):
                number(pascals / 100, digits: 1) + " hPa"
            case .engineRevolutions(_, let hertz):
                number(hertz * 60, digits: 0) + " rpm"
            case .time(let seconds):
                utc(seconds)
            }
        }

        /// `2000-01-01 12:00:00 UTC`.
        static func utc(_ seconds: Double) -> String {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = .gmt
            let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: Date(timeIntervalSince1970: seconds))
            return String(
                format: "%04d-%02d-%02d %02d:%02d:%02d UTC", c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0,
                c.second ?? 0)
        }

        /// An angle off the bow, port or starboard.
        static func relative(_ degrees: Double) -> String {
            let side = degrees < 0 ? "port" : degrees > 0 ? "stbd" : ""
            return (number(abs(degrees), digits: 0) + "° " + side).trimmingCharacters(in: .whitespaces)
        }

        /// A direction as three digits: 005°.
        static func bearing(_ degrees: Double) -> String {
            let whole = Int(degrees.rounded()) % 360
            return String(repeating: "0", count: whole < 10 ? 2 : whole < 100 ? 1 : 0) + "\(whole)°"
        }

        /// Degrees and decimal minutes: 10°00.000′ N.
        static func coordinate(_ degrees: Double, positive: String, negative: String) -> String {
            let value = abs(degrees)
            var whole = Int(value)
            var minutes = ((value - Double(whole)) * 60 * 1000).rounded() / 1000
            if minutes >= 60 {
                whole += 1
                minutes -= 60
            }
            let minuteText = minutes.formatted(.number.precision(.integerAndFractionLength(integer: 2, fraction: 3)))
            return "\(whole)°\(minuteText)′ \(degrees < 0 ? negative : positive)"
        }

        static func number(_ value: Double, digits: Int) -> String {
            value.formatted(.number.precision(.fractionLength(digits)))
        }

        /// How long ago, for an old reading: "12 s ago", "3 min ago".
        static func age(_ seconds: TimeInterval) -> String {
            seconds < 60 ? "\(Int(seconds)) s ago" : "\(Int(seconds / 60)) min ago"
        }
    }
#endif
