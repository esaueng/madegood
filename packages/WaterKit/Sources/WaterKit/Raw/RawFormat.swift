import Foundation

/// The raw recording format, version 4 (docs/formats.md): a session folder holding
/// `meta.json` and one NDJSON file per stream, each optionally gzipped.
///
/// Every timestamp is an absolute time in Unix seconds; no file holds a reading of the
/// device's boot-time clock:
/// - `gps`, `hr`, `heading`, `events`: the wall clock.
/// - `motion`: the session's monotonic clock, `startedAt + (uptime − uptime at start)`,
///   computed on the device. It equals the wall clock at the start and never jumps when
///   the system clock is corrected.
/// Clock anchors in `clock.ndjson` pair the two (wall and monotonic, both absolute) so
/// readers can put every stream on one timeline. Version 1 stored raw device uptime in
/// `meta.clock`, motion and clock lines; `RawSessionReader` still reads it (`RawFormat.V1`).
/// Version 3 writes motion lines as arrays. Version 4 adds a monotonic timestamp to
/// GPS, heart rate, heading and events, and a monotonic clean stop to metadata.
///
/// The recorder writes lines with `RawFormat.line(_:)` and readers decode them with the
/// same types, so the format is defined once.
public enum RawFormat {
    public static let formatName = "madegood-raw"
    /// The latest version, which writers write unless told otherwise.
    public static let version = 4
    /// Versions `RawSessionReader` reads.
    public static let readableVersions: Set<Int> = [1, 2, 3, 4]
    /// The watch uses the newest writable version its paired phone can read.
    public static let writableVersions: Set<Int> = [2, 3, 4]
    public static let metaFileName = "meta.json"
    /// Standard gravity, for converting accelerometer values from g to m/s².
    public static let standardGravity = 9.80665

    public enum Stream: String, Sendable, CaseIterable {
        case gps, motion, hr, heading, events, clock

        public var fileName: String { "\(rawValue).ndjson" }
        public var gzippedFileName: String { RawFormat.gzippedFileName(ofStream: rawValue) }
    }

    /// The file `RawStreamWriter` writes a stream of this name to.
    public static func gzippedFileName(ofStream name: String) -> String { "\(name).ndjson.gz" }

    /// Whether a stream can have this name: letters, digits, "-" and "_", and a letter or digit
    /// first. So its file stays in the recording's folder, and is never taken for the copy a
    /// repair makes (`RawStreamRepair.temporaryPrefix`), which is removed.
    public static func isStreamName(_ name: String) -> Bool {
        let isPlain = { (byte: UInt8) in
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
                UInt8(ascii: "0")...UInt8(ascii: "9"):
                true
            default: false
            }
        }
        guard let first = name.utf8.first, isPlain(first) else { return false }
        return name.utf8.allSatisfy { isPlain($0) || $0 == UInt8(ascii: "-") || $0 == UInt8(ascii: "_") }
    }

    // MARK: meta.json

    public struct Meta: Sendable, Hashable, Codable {
        /// Always `madegood-raw`.
        public var format: String
        public var version: Int
        public var sessionId: UUID
        public var sport: Sport
        /// Unix time of the session start, s. Session time `t` is measured from here.
        public var startedAt: Double
        /// Unix time of the session end; nil if the recording did not stop cleanly.
        public var endedAt: Double?
        /// Absolute monotonic time at a clean stop (v4 recordings).
        public var endedMono: Double?

        public var elapsed: Double? { (endedMono ?? endedAt).map { max(0, $0 - startedAt) } }
        public var device: Device
        public var app: App
        /// Requested sampling rates, Hz, by stream name.
        public var requestedRates: [String: Double]?
        public var analysisSettings: SportProfile.RecordingSettings?

        public init(
            sessionId: UUID, sport: Sport, startedAt: Double, endedAt: Double? = nil,
            device: Device, app: App, requestedRates: [String: Double]? = nil, version: Int = RawFormat.version,
            analysisSettings: SportProfile.RecordingSettings? = nil
        ) {
            self.format = RawFormat.formatName
            self.version = version
            self.sessionId = sessionId
            self.sport = sport
            self.startedAt = startedAt
            self.endedAt = endedAt
            self.device = device
            self.app = app
            self.requestedRates = requestedRates
            self.analysisSettings = analysisSettings
        }
    }

    /// The recording device. Never includes the user-assigned device name.
    public struct Device: Sendable, Hashable, Codable {
        /// `watch` or `phone`.
        public var kind: String
        /// Hardware model identifier, e.g. `Watch7,5`.
        public var model: String
        /// OS name and version, e.g. `watchOS 26.1`.
        public var os: String

        public init(kind: String, model: String, os: String) {
            self.kind = kind
            self.model = model
            self.os = os
        }
    }

    public struct App: Sendable, Hashable, Codable {
        public var version: String
        public var build: String

        public init(version: String, build: String) {
            self.version = version
            self.build = build
        }
    }

    // MARK: Stream lines

    /// A simultaneous reading of the wall clock and the session's monotonic clock, both as
    /// Unix seconds (`clock.ndjson`). The start is an implicit anchor: `mono` equals `unix`
    /// at `meta.startedAt`. The recorder writes another every 60 s and whenever the system
    /// clock changes.
    public struct ClockAnchor: Sendable, Hashable, Codable {
        public var unix: Double
        public var mono: Double

        public init(unix: Double, mono: Double) {
            self.unix = unix
            self.mono = mono
        }
    }

    /// The session's monotonic clock on the device: turns boot-time readings (motion
    /// timestamps, `ProcessInfo.systemUptime`) into absolute times. Only these absolute
    /// times are written; the uptime reading itself never leaves memory.
    public struct MonotonicClock: Sendable, Hashable {
        public let startUnix: Double
        let startUptime: Double

        /// `startUnix` and `startUptime` read together at the session start.
        public init(startUnix: Double, startUptime: Double) {
            self.startUnix = startUnix
            self.startUptime = startUptime
        }

        /// The absolute monotonic time of an uptime reading, Unix s.
        public func absolute(uptime: Double) -> Double {
            // Subtract the large values first so sub-millisecond offsets keep full precision.
            startUnix + (uptime - startUptime)
        }

        /// Projects a sensor's UTC time into the newest plausible clock segment. A step
        /// happened between the last reading before it and the first reading after it.
        public func sampleTime(
            unix: Double, receivedAt: ClockAnchor,
            steps: [(before: ClockAnchor, after: ClockAnchor)] = []
        ) -> Double {
            let current = receivedAt.mono + (unix - receivedAt.unix)
            if let last = steps.last, current >= last.before.mono, current <= receivedAt.mono {
                return current
            }
            for index in steps.indices.reversed() {
                let step = steps[index]
                let candidate = step.before.mono + (unix - step.before.unix)
                let from = index == steps.startIndex ? -Double.infinity : steps[index - 1].before.mono
                if candidate >= from, candidate <= step.after.mono, candidate <= receivedAt.mono {
                    return candidate
                }
            }
            return min(current, receivedAt.mono)
        }

        /// A clock anchor for a wall-clock and uptime reading taken together.
        public func anchor(unix: Double, uptime: Double) -> ClockAnchor {
            ClockAnchor(unix: unix, mono: absolute(uptime: uptime))
        }
    }

    /// Version 1, read for recordings made before version 2. It stored device uptime.
    public enum V1 {
        /// `meta.clock` and `clock.ndjson` lines of version 1.
        public struct ClockAnchor: Sendable, Hashable, Codable {
            public var unix: Double
            public var uptime: Double

            public init(unix: Double, uptime: Double) {
                self.unix = unix
                self.uptime = uptime
            }
        }

        /// The version 1 fields a version 2 `Meta` does not have.
        public struct MetaClock: Sendable, Hashable, Codable {
            public var clock: ClockAnchor
        }

        /// A complete version 1 `meta.json`, for writing old recordings in tests and tools.
        public static func encodeMeta(_ meta: Meta, clock: ClockAnchor) throws -> Data {
            struct Legacy: Encodable {
                var meta: Meta
                var clock: ClockAnchor
                enum Keys: String, CodingKey { case clock }
                func encode(to encoder: any Encoder) throws {
                    var legacy = meta
                    legacy.version = 1
                    try legacy.encode(to: encoder)
                    var container = encoder.container(keyedBy: Keys.self)
                    try container.encode(clock, forKey: .clock)
                }
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            return try encoder.encode(Legacy(meta: meta, clock: clock))
        }
    }

    /// `gps.ndjson`. Invalid values (CoreLocation reports -1) are written as absent.
    public struct GPSLine: Sendable, Hashable, Codable {
        public var ts: Double
        public var mono: Double?
        public var lat: Double
        public var lon: Double
        public var alt: Double?
        public var hacc: Double?
        public var vacc: Double?
        public var spd: Double?
        public var spdacc: Double?
        public var crs: Double?
        public var crsacc: Double?

        public init(
            ts: Double, mono: Double? = nil, lat: Double, lon: Double, alt: Double? = nil, hacc: Double? = nil, vacc: Double? = nil,
            spd: Double? = nil, spdacc: Double? = nil, crs: Double? = nil, crsacc: Double? = nil
        ) {
            self.ts = ts
            self.mono = mono
            self.lat = lat
            self.lon = lon
            self.alt = alt
            self.hacc = hacc
            self.vacc = vacc
            self.spd = spd
            self.spdacc = spdacc
            self.crs = crs
            self.crsacc = crsacc
        }

        enum CodingKeys: String, CodingKey {
            case ts, mono, lat, lon, alt, hacc, vacc, spd, spdacc, crs, crsacc
        }

        /// Writes every value as reported. GPS is small (about 1 Hz), and analysis compares
        /// almost every field with a threshold: accuracy (25 m, 15 m, 20°), speed (the 50 m/s
        /// limit, auto-pause), the distance between fixes (the jump limit) and course steps
        /// (maneuvers). Rounding any of them could turn a decision made live into a
        /// different one on replay.
        public func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(ts, forKey: .ts)
            if RawFormat.lineVersion(encoder) >= 4 { try c.encodeIfPresent(mono, forKey: .mono) }
            try c.encode(lat, forKey: .lat)
            try c.encode(lon, forKey: .lon)
            try c.encodeIfPresent(alt, forKey: .alt)
            try c.encodeIfPresent(hacc, forKey: .hacc)
            try c.encodeIfPresent(vacc, forKey: .vacc)
            try c.encodeIfPresent(spd, forKey: .spd)
            try c.encodeIfPresent(spdacc, forKey: .spdacc)
            try c.encodeIfPresent(crs, forKey: .crs)
            try c.encodeIfPresent(crsacc, forKey: .crsacc)
        }
    }

    /// `motion.ndjson`. `ts` is the session's monotonic clock, Unix s (version 1: device
    /// uptime). Accelerations are m/s² (convert from g with
    /// `standardGravity`), rotation rate rad/s, attitude a unit quaternion.
    ///
    /// Versions 1 and 2 write an object with a key per value. Version 3 writes the same
    /// numbers as an array in `CodingKeys` order, `[ts, ax, ay, az, gx, gy, gz, rx, ry, rz,
    /// qx, qy, qz, qw]`: motion is about 100 lines a second, and the keys were a sixth of
    /// its compressed size. Decoding takes either shape.
    public struct MotionLine: Sendable, Hashable, Codable {
        public var ts: Double
        public var ax: Double, ay: Double, az: Double
        public var gx: Double, gy: Double, gz: Double
        public var rx: Double, ry: Double, rz: Double
        public var qx: Double, qy: Double, qz: Double, qw: Double

        public init(
            ts: Double, userAcceleration a: Vector3, gravity g: Vector3, rotationRate r: Vector3,
            attitude q: Quaternion
        ) {
            self.ts = ts
            ax = a.x
            ay = a.y
            az = a.z
            gx = g.x
            gy = g.y
            gz = g.z
            rx = r.x
            ry = r.y
            rz = r.z
            qx = q.x
            qy = q.y
            qz = q.z
            qw = q.w
        }

        enum CodingKeys: String, CodingKey, CaseIterable {
            case ts, ax, ay, az, gx, gy, gz, rx, ry, rz, qx, qy, qz, qw
        }

        /// The values in `CodingKeys` order, `ts` first.
        var values: [Double] { [ts, ax, ay, az, gx, gy, gz, rx, ry, rz, qx, qy, qz, qw] }

        /// Each value's `Resolution` step, in `values` order; `ts` (nil) is never rounded.
        static let steps: [Double?] = {
            typealias R = Resolution
            let a = R.acceleration
            let r = R.rotationRate
            let q = R.attitude
            return [nil, a, a, a, a, a, a, r, r, r, q, q, q, q]
        }()

        init(values v: [Double]) {
            ts = v[0]
            ax = v[1]
            ay = v[2]
            az = v[3]
            gx = v[4]
            gy = v[5]
            gz = v[6]
            rx = v[7]
            ry = v[8]
            rz = v[9]
            qx = v[10]
            qy = v[11]
            qz = v[12]
            qw = v[13]
        }

        /// Reads either shape: an array of exactly the 14 numbers (version 3) or an object
        /// (versions 1 and 2).
        public init(from decoder: any Decoder) throws {
            guard var array = try? decoder.unkeyedContainer() else {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                var v: [Double] = []
                for key in CodingKeys.allCases { v.append(try c.decode(Double.self, forKey: key)) }
                self.init(values: v)
                return
            }
            var v: [Double] = []
            while v.count < CodingKeys.allCases.count {
                v.append(try array.decode(Double.self))
            }
            guard array.isAtEnd else {
                throw DecodingError.dataCorrupted(
                    .init(codingPath: decoder.codingPath, debugDescription: "More than 14 motion values"))
            }
            self.init(values: v)
        }

        /// Writes the values rounded to `Resolution` (docs/formats.md, "Resolution"), and
        /// `ts` exactly: readers place it relative to clock anchors. The shape follows the
        /// version the line is written for (`RawFormat.line`).
        public func encode(to encoder: any Encoder) throws {
            let rounding = LineRounding(encoder)
            var rounded: [Double] = []
            for (value, step) in zip(values, Self.steps) {
                rounded.append(step.map { rounding(value, $0) } ?? value)
            }
            if RawFormat.lineVersion(encoder) >= 3 {
                var c = encoder.unkeyedContainer()
                for value in rounded { try c.encode(value) }
            } else {
                var c = encoder.container(keyedBy: CodingKeys.self)
                for (key, value) in zip(CodingKeys.allCases, rounded) { try c.encode(value, forKey: key) }
            }
        }
    }

    /// `hr.ndjson`. `ts` is the sample's start date.
    public struct HRLine: Sendable, Hashable, Codable {
        public var ts: Double
        public var mono: Double?
        public var bpm: Double

        public init(ts: Double, mono: Double? = nil, bpm: Double) {
            self.ts = ts
            self.mono = mono
            self.bpm = bpm
        }

        enum CodingKeys: String, CodingKey { case ts, mono, bpm }

        public func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(ts, forKey: .ts)
            if RawFormat.lineVersion(encoder) >= 4 { try c.encodeIfPresent(mono, forKey: .mono) }
            try c.encode(bpm, forKey: .bpm)
        }
    }

    /// `heading.ndjson`. Degrees; `true` is absent when unavailable.
    public struct HeadingLine: Sendable, Hashable, Codable {
        public var ts: Double
        public var mono: Double?
        public var mag: Double?
        public var trueHeading: Double?
        public var acc: Double?

        enum CodingKeys: String, CodingKey {
            case ts, mono, mag, acc
            case trueHeading = "true"
        }

        public init(ts: Double, mono: Double? = nil, mag: Double? = nil, trueHeading: Double? = nil, acc: Double? = nil) {
            self.ts = ts
            self.mono = mono
            self.mag = mag
            self.trueHeading = trueHeading
            self.acc = acc
        }

        /// Writes the headings rounded to `Resolution`; `acc` is written as reported, like
        /// every accuracy.
        public func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            typealias R = Resolution
            let rounding = LineRounding(encoder)
            try c.encode(ts, forKey: .ts)
            if RawFormat.lineVersion(encoder) >= 4 { try c.encodeIfPresent(mono, forKey: .mono) }
            try c.encodeIfPresent(mag.map { rounding($0, R.heading) }, forKey: .mag)
            try c.encodeIfPresent(trueHeading.map { rounding($0, R.heading) }, forKey: .trueHeading)
            try c.encodeIfPresent(acc, forKey: .acc)
        }
    }

    /// Passes at most one heading line per `interval` of `ts`. CoreLocation delivers
    /// heading at about 50 Hz with no filter; the recording keeps about 1 Hz (PLAN §4.2,
    /// `Resolution.headingInterval`). A `ts` earlier than the last one passed (a wall-clock
    /// correction) passes and restarts the interval.
    public struct HeadingThrottle: Sendable, Hashable {
        public let interval: Double
        private var last: Double?

        public init(interval: Double = Resolution.headingInterval) {
            self.interval = interval
        }

        /// Whether to write a line at `ts`; records it as the last line when it does.
        public mutating func admit(_ ts: Double) -> Bool {
            if let last, ts >= last, ts - last < interval { return false }
            last = ts
            return true
        }
    }

    /// `events.ndjson`: start, stop, pause, resume, mark, lap, mob, ...
    public struct EventLine: Sendable, Hashable, Codable {
        public var ts: Double
        public var mono: Double?
        public var type: String
        public var data: [String: JSONValue]?

        public init(ts: Double, mono: Double? = nil, type: EventType, data: [String: JSONValue]? = nil) {
            self.ts = ts
            self.mono = mono
            self.type = type.rawValue
            self.data = data
        }

        enum CodingKeys: String, CodingKey { case ts, mono, type, data }

        public func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(ts, forKey: .ts)
            if RawFormat.lineVersion(encoder) >= 4 { try c.encodeIfPresent(mono, forKey: .mono) }
            try c.encode(type, forKey: .type)
            try c.encodeIfPresent(data, forKey: .data)
        }
    }

    // MARK: Resolution

    /// The steps writers round motion and heading values to (docs/formats.md, "Resolution").
    /// Each is far below the sensor's noise, so analysis of a written recording differs from
    /// the live readings by no more than noise would, and short numbers keep the files small.
    /// Readers must not assume finer values. GPS lines, accuracy fields (heading `acc`) and
    /// timestamps are never rounded: analysis compares them with thresholds and places
    /// readings relative to clock anchors and pause events, and rounding must not change
    /// those decisions.
    public enum Resolution {
        /// `motion` user acceleration and gravity, m/s².
        public static let acceleration = 1e-3
        /// `motion` rotation rate, rad/s.
        public static let rotationRate = 1e-4
        /// `motion` attitude quaternion components.
        public static let attitude = 1e-5
        /// `heading` `mag`, `true`, degrees.
        public static let heading = 0.1
        /// The shortest time between two heading lines, s (about 1 Hz).
        public static let headingInterval = 1.0
    }

    /// `value` rounded to the nearest multiple of `step`, a negative power of ten (or 1).
    /// Divides by the exact power of ten rather than multiplying by `step`, so the result
    /// is the double nearest the decimal and JSON prints it short (`0.079`, never
    /// `0.07900000000000001`). The result is within half a step of `value`, plus the error
    /// of the scaling product (under 1e-14 of the value), so a value within that distance
    /// of a half step may round either way. Values too large to scale exactly, and NaN, are
    /// returned unchanged; -0 becomes 0.
    public static func round(_ value: Double, to step: Double) -> Double {
        let scale = (1 / step).rounded()
        let scaled = (value * scale).rounded()
        guard scaled.magnitude < 0x1p53 else { return value }
        return scaled / scale + 0
    }

    /// The version a line is being written for (`RawFormat.line`).
    static func lineVersion(_ encoder: any Encoder) -> Int {
        encoder.userInfo[lineVersionKey] as? Int ?? version
    }

    static let lineVersionKey = CodingUserInfoKey(rawValue: "app.madegood.raw.version")!

    /// Rounds a line's values to `Resolution` unless its encoder asks for exact values.
    struct LineRounding {
        static let exactValuesKey = CodingUserInfoKey(rawValue: "app.madegood.raw.exactValues")!
        let isOn: Bool

        init(_ encoder: any Encoder) {
            isOn = encoder.userInfo[Self.exactValuesKey] as? Bool != true
        }

        func callAsFunction(_ value: Double, _ step: Double) -> Double {
            isOn ? RawFormat.round(value, to: step) : value
        }
    }

    // MARK: Writing

    /// Encodes one NDJSON line for a recording of `version` (one of `writableVersions`),
    /// including the trailing newline. Throws on NaN or infinity, which JSON cannot
    /// represent; recorders must map invalid readings to nil first. Values are rounded to
    /// `Resolution`; `exactValues` writes them unrounded, for converting a recording without
    /// changing it.
    public static func line(
        _ value: some Encodable, exactValues: Bool = false, version: Int = RawFormat.version
    ) throws -> Data {
        let encoder = lineEncoder
        if exactValues { encoder.userInfo[LineRounding.exactValuesKey] = true }
        encoder.userInfo[lineVersionKey] = version
        var data = try encoder.encode(value)
        data.append(0x0A)
        return data
    }

    /// Encodes `meta.json`.
    public static func encodeMeta(_ meta: Meta) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(meta)
    }

    private static var lineEncoder: JSONEncoder {
        let encoder = JSONEncoder()
        // Sorted keys give every line of a stream the same key order, which compresses better.
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
}
