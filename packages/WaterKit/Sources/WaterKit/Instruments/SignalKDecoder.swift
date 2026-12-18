import Foundation

/// Reads a Signal K server's WebSocket stream (#129): its hello message and delta
/// messages, one JSON object each, into `InstrumentSample`s for this boat only. Signal K
/// is already SI; angles are turned from radians into degrees and temperatures from
/// kelvin into °C. The paths docs/instruments.md lists are read; any other path, a value
/// that is null (the server doesn't know it), and every other vessel (AIS targets) are
/// skipped.
///
/// One decoder per connection: the hello names the boat (`self`), and a delta without a
/// context is the boat's.
public struct SignalKDecoder: Sendable {
    /// The boat's context from the hello (`vessels.urn:mrn:imo:mmsi:...`), or nil before it.
    public private(set) var selfContext: String?

    public init(selfContext: String? = nil) {
        self.selfContext = selfContext
    }

    public enum Message: Equatable, Sendable {
        /// The server's hello; `selfContext` is set from it.
        case hello
        /// A delta: the samples for this boat in it, maybe none.
        case delta([InstrumentSample])
        /// Anything else, or not a JSON object.
        case other
    }

    /// Reads one message.
    public mutating func decode(_ data: Data) -> Message {
        guard case .object(let object)? = try? JSONDecoder().decode(JSONValue.self, from: data) else { return .other }
        if case .array(let updates)? = object["updates"] {
            guard isSelf(object["context"]) else { return .delta([]) }
            return .delta(updates.flatMap(Self.samples(in:)))
        }
        if case .string? = object["version"] {
            if case .string(let context)? = object["self"], !context.isEmpty {
                selfContext = context.hasPrefix("vessels.") ? context : "vessels." + context
            }
            return .hello
        }
        return .other
    }

    /// A delta is the boat's with no context field, `vessels.self`, or the hello's `self`.
    private func isSelf(_ context: JSONValue?) -> Bool {
        switch context {
        case nil: return true
        // An explicit null is no context at all, not this boat.
        case .string(let context)?: return context == "vessels.self" || context == selfContext
        default: return false
        }
    }

    private static func samples(in update: JSONValue) -> [InstrumentSample] {
        guard case .object(let update) = update, case .array(let values)? = update["values"] else { return [] }
        let source = sourceName(update)
        let time = string(update["timestamp"]).flatMap(SignalKTime.seconds)
        return values.flatMap { value -> [InstrumentSample] in
            guard case .object(let value) = value, let path = string(value["path"]) else { return [] }
            return readings(path: path, value: value["value"]).map { InstrumentSample($0, source: source, time: time) }
        }
    }

    /// `$source`, else the source object's label (and its `talker` or `src`), else
    /// `signalk`.
    private static func sourceName(_ update: [String: JSONValue]) -> String {
        if let name = string(update["$source"]), !name.isEmpty { return name }
        if case .object(let source)? = update["source"], let label = string(source["label"]), !label.isEmpty {
            let detail = string(source["talker"]) ?? string(source["src"])
            return detail.map { "\(label).\($0)" } ?? label
        }
        return "signalk"
    }

    /// The readings for one path, or none for a path not read, a value of the wrong kind,
    /// or one that isn't finite once converted.
    static func readings(path: String, value: JSONValue?) -> [InstrumentReading] {
        read(path: path, value: value).filter(\.isFinite)
    }

    private static func read(path: String, value: JSONValue?) -> [InstrumentReading] {
        if path == "navigation.position" {
            guard case .object(let position)? = value, let lat = number(position["latitude"]),
                let lon = number(position["longitude"]), abs(lat) <= 90, abs(lon) <= 180
            else { return [] }
            return [.position(latitude: lat, longitude: lon)]
        }
        if path == "navigation.datetime" {
            return string(value).flatMap(SignalKTime.seconds).map { [.time($0)] } ?? []
        }
        if path.hasPrefix("propulsion."), path.hasSuffix(".revolutions") {
            let engine = path.dropFirst("propulsion.".count).dropLast(".revolutions".count)
            guard !engine.isEmpty, !engine.contains("."), let hertz = number(value), hertz >= 0 else { return [] }
            return [.engineRevolutions(engine: String(engine), hertz)]
        }
        guard let read = paths[path], let value = number(value) else { return [] }
        return read(value).map { [$0] } ?? []
    }

    private static let paths: [String: @Sendable (Double) -> InstrumentReading?] = [
        "environment.wind.angleApparent": { .apparentWindAngle(relative($0)) },
        "environment.wind.speedApparent": { $0 >= 0 ? .apparentWindSpeed($0) : nil },
        "environment.wind.angleTrueWater": { .trueWindAngle(relative($0)) },
        "environment.wind.speedTrue": { $0 >= 0 ? .trueWindSpeed($0) : nil },
        "environment.wind.directionTrue": { .windDirection(direction($0)) },
        "environment.wind.speedOverGround": { $0 >= 0 ? .windSpeedOverGround($0) : nil },
        "environment.depth.belowTransducer": { $0 >= 0 ? .depth($0, below: .transducer) : nil },
        "environment.depth.belowSurface": { $0 >= 0 ? .depth($0, below: .surface) : nil },
        "environment.depth.belowKeel": { .depth($0, below: .keel) },
        "navigation.speedThroughWater": { $0 >= 0 ? .speedThroughWater($0) : nil },
        "navigation.headingTrue": { .headingTrue(direction($0)) },
        "navigation.headingMagnetic": { .headingMagnetic(direction($0)) },
        "navigation.magneticVariation": { .magneticVariation(relative($0)) },
        "navigation.speedOverGround": { $0 >= 0 ? .speedOverGround($0) : nil },
        "navigation.courseOverGroundTrue": { .courseOverGroundTrue(direction($0)) },
        "navigation.courseOverGroundMagnetic": { .courseOverGroundMagnetic(direction($0)) },
        "environment.water.temperature": { $0 > 0 ? .waterTemperature($0 - InstrumentUnits.absoluteZero) : nil },
        "environment.outside.temperature": { $0 > 0 ? .airTemperature($0 - InstrumentUnits.absoluteZero) : nil },
        "environment.outside.pressure": { $0 > 0 ? .airPressure($0) : nil },
    ]

    /// The paths read, besides `navigation.position`, `navigation.datetime` and
    /// `propulsion.<id>.revolutions`.
    public static var readPaths: Set<String> { Set(paths.keys) }

    private static func relative(_ radians: Double) -> Double {
        InstrumentUnits.relative(InstrumentUnits.degrees(radians: radians))
    }

    private static func direction(_ radians: Double) -> Double {
        InstrumentUnits.direction(InstrumentUnits.degrees(radians: radians))
    }

    private static func number(_ value: JSONValue?) -> Double? {
        guard case .number(let number)? = value, number.isFinite else { return nil }
        return number
    }

    private static func string(_ value: JSONValue?) -> String? {
        guard case .string(let string)? = value else { return nil }
        return string
    }
}

/// Signal K's RFC 3339 timestamps (`2000-01-01T12:00:00.000Z`, or with an offset).
enum SignalKTime {
    static func seconds(_ text: String) -> Double? {
        let chars = Array(text.utf8)
        guard chars.count >= 20, chars[4] == UInt8(ascii: "-"), chars[7] == UInt8(ascii: "-"),
            chars[10] == UInt8(ascii: "T") || chars[10] == UInt8(ascii: "t"), chars[13] == UInt8(ascii: ":"),
            chars[16] == UInt8(ascii: ":"),
            let year = int(chars[0..<4]), let month = int(chars[5..<7]), let day = int(chars[8..<10]),
            let hour = int(chars[11..<13]), let minute = int(chars[14..<16]), let second = int(chars[17..<19]),
            hour < 24, minute < 60, second < 61,
            let start = CivilDate.seconds(year: year, month: month, day: day)
        else { return nil }
        var index = 19
        var fraction = 0.0
        if index < chars.count, chars[index] == UInt8(ascii: ".") {
            index += 1
            var scale = 0.1
            let digitsStart = index
            while index < chars.count, let digit = digit(chars[index]) {
                fraction += Double(digit) * scale
                scale /= 10
                index += 1
            }
            guard index > digitsStart else { return nil }
        }
        guard index < chars.count else { return nil }
        var offset = 0
        switch chars[index] {
        case UInt8(ascii: "Z"), UInt8(ascii: "z"):
            guard index + 1 == chars.count else { return nil }
        case UInt8(ascii: "+"), UInt8(ascii: "-"):
            guard index + 6 == chars.count, chars[index + 3] == UInt8(ascii: ":"),
                let hours = int(chars[(index + 1)..<(index + 3)]), let minutes = int(chars[(index + 4)..<(index + 6)]),
                hours < 24, minutes < 60
            else { return nil }
            offset = (hours * 3600 + minutes * 60) * (chars[index] == UInt8(ascii: "+") ? 1 : -1)
        default:
            return nil
        }
        return start + Double(hour * 3600 + minute * 60 + second - offset) + fraction
    }

    private static func digit(_ byte: UInt8) -> Int? {
        byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9") ? Int(byte - UInt8(ascii: "0")) : nil
    }

    private static func int(_ bytes: ArraySlice<UInt8>) -> Int? {
        var value = 0
        for byte in bytes {
            guard let digit = digit(byte) else { return nil }
            value = value * 10 + digit
        }
        return value
    }
}
