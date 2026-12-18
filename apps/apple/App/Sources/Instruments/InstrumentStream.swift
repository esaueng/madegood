#if MADEGOOD_VOYAGES
    import Foundation
    import WaterKit

    /// What a connection delivers, decoded with WaterKit's parsers (docs/instruments.md):
    /// NMEA 0183 bytes in any chunks, or Signal K messages one at a time.
    struct InstrumentStream: Sendable {
        enum Format: Sendable { case nmea, signalK }

        let format: Format
        private var lines = NMEALineReader()
        private var signalK = SignalKDecoder()
        /// Sentences or messages read so far.
        private(set) var received = 0
        /// Lines that weren't a valid NMEA sentence (a bad checksum, garbage), or Signal K
        /// messages that weren't JSON.
        private(set) var unreadable = 0

        init(format: Format) { self.format = format }

        /// The samples in a chunk: NMEA bytes (`endsMessage` for a UDP datagram, which may
        /// lack a final line end), or one Signal K message.
        mutating func receive(_ data: Data, endsMessage: Bool) -> [InstrumentSample] {
            switch format {
            case .nmea:
                var lines = lines.append(data)
                if endsMessage, let last = self.lines.finish() { lines.append(last) }
                return lines.flatMap { line -> [InstrumentSample] in
                    switch NMEASentence.parse(line) {
                    case .success(let sentence):
                        received += 1
                        return NMEADecoder.samples(from: sentence)
                    case .failure(.empty):
                        return []
                    case .failure:
                        unreadable += 1
                        return []
                    }
                }
            case .signalK:
                switch signalK.decode(data) {
                case .delta(let samples):
                    received += 1
                    return samples
                case .hello:
                    received += 1
                    return []
                case .other:
                    unreadable += 1
                    return []
                }
            }
        }
    }

    /// The latest value of each kind of reading, and when it arrived.
    struct InstrumentReadings: Equatable, Sendable {
        struct Entry: Equatable, Sendable {
            var reading: InstrumentReading
            var source: String
            var received: Date
        }

        /// A reading counts as current for this long; after that it is shown as old.
        static let freshFor: TimeInterval = 10

        private(set) var entries: [Key: Entry] = [:]

        /// One slot per kind of reading: depth per reference, engine speed per engine.
        enum Key: Hashable, Comparable, Sendable {
            case apparentWindAngle, apparentWindSpeed, trueWindAngle, trueWindSpeed, windDirection
            case windSpeedOverGround, speedThroughWater, headingTrue, headingMagnetic, magneticVariation
            case speedOverGround, courseOverGroundTrue, courseOverGroundMagnetic, position
            case depth(InstrumentReading.DepthReference)
            case waterTemperature, airTemperature, airPressure
            case engine(String)
            case time

            init(_ reading: InstrumentReading) {
                switch reading {
                case .apparentWindAngle: self = .apparentWindAngle
                case .apparentWindSpeed: self = .apparentWindSpeed
                case .trueWindAngle: self = .trueWindAngle
                case .trueWindSpeed: self = .trueWindSpeed
                case .windDirection: self = .windDirection
                case .windSpeedOverGround: self = .windSpeedOverGround
                case .depth(_, let below): self = .depth(below)
                case .speedThroughWater: self = .speedThroughWater
                case .headingTrue: self = .headingTrue
                case .headingMagnetic: self = .headingMagnetic
                case .magneticVariation: self = .magneticVariation
                case .position: self = .position
                case .speedOverGround: self = .speedOverGround
                case .courseOverGroundTrue: self = .courseOverGroundTrue
                case .courseOverGroundMagnetic: self = .courseOverGroundMagnetic
                case .time: self = .time
                case .waterTemperature: self = .waterTemperature
                case .airTemperature: self = .airTemperature
                case .airPressure: self = .airPressure
                case .engineRevolutions(let engine, _): self = .engine(engine)
                }
            }

            /// Display order: wind, then the boat's own movement, depth, environment, engines.
            private var rank: (Int, String) {
                switch self {
                case .apparentWindAngle: (0, "")
                case .apparentWindSpeed: (1, "")
                case .trueWindAngle: (2, "")
                case .trueWindSpeed: (3, "")
                case .windDirection: (4, "")
                case .windSpeedOverGround: (5, "")
                case .speedThroughWater: (6, "")
                case .headingTrue: (7, "")
                case .headingMagnetic: (8, "")
                case .magneticVariation: (9, "")
                case .speedOverGround: (10, "")
                case .courseOverGroundTrue: (11, "")
                case .courseOverGroundMagnetic: (12, "")
                case .position: (13, "")
                case .depth(let below): (14, below.rawValue)
                case .waterTemperature: (15, "")
                case .airTemperature: (16, "")
                case .airPressure: (17, "")
                case .engine(let engine): (18, engine)
                case .time: (19, "")
                }
            }

            static func < (lhs: Key, rhs: Key) -> Bool { lhs.rank < rhs.rank }
        }

        mutating func update(with samples: [InstrumentSample], at time: Date) {
            for sample in samples {
                entries[Key(sample.reading)] = Entry(reading: sample.reading, source: sample.source, received: time)
            }
        }

        /// The entries in display order.
        var sorted: [(key: Key, entry: Entry)] {
            entries.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
        }

        /// How far `time` may run behind a reading's arrival: a screen's clock ticks once a
        /// second, so it can lag what just arrived.
        static let clockSlack: TimeInterval = 2

        /// Within `freshFor` of arriving. Times come from `InstrumentClock`, which the iPhone's
        /// clock settings don't move; a reading from further ahead than `clockSlack` is
        /// treated as of unknown age all the same.
        func isFresh(_ entry: Entry, at time: Date) -> Bool {
            (-Self.clockSlack...Self.freshFor).contains(time.timeIntervalSince(entry.received))
        }
    }
#endif
