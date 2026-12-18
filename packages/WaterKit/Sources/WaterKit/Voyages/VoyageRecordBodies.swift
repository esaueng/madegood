import Foundation

/// The bodies of the `voyage`, `leg.journal` and `voyage.log` device sync records (#123,
/// docs/formats.md, "Voyage records"). JSON with sorted keys and a version; a leg's body is
/// followed by its saved fixes as the leg journal holds them. A leg and a log entry carry
/// their voyage's ID and name, so either can be written before the voyage's own record
/// arrives.
public enum VoyageRecordBodies {
    public enum Failure: Error, Equatable {
        case unsupportedVersion
        case invalid
    }

    /// The voyage a leg or log entry belongs to.
    public struct VoyageRef: Codable, Equatable, Sendable {
        public var id: UUID
        public var name: String

        public init(id: UUID, name: String) {
            self.id = id
            self.name = name
        }

        private enum CodingKeys: String, CodingKey { case id, name }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            guard let id = UUID(uuidString: try container.decode(String.self, forKey: .id)) else {
                throw Failure.invalid
            }
            self.id = id
            name = try container.decode(String.self, forKey: .name)
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(id.uuidString.lowercased(), forKey: .id)
            try container.encode(name, forKey: .name)
        }
    }

    /// A finished leg with its saved fixes, oldest first.
    public struct Leg: Equatable, Sendable {
        public var voyage: VoyageRef
        public var leg: VoyageLeg
        public var track: [VoyageTrackPoint]
    }

    /// A log entry and its voyage.
    public struct LogEntry: Equatable, Sendable {
        public var voyage: VoyageRef
        public var entry: VoyageLogEntry
    }

    private struct VoyageBody: Codable {
        var version: Int
        var name: String
    }

    private struct LegHeader: Codable {
        var version: Int
        var voyage: VoyageRef
        var leg: VoyageLeg
    }

    private struct LogBody: Codable {
        var version: Int
        var voyage: VoyageRef
        var entry: VoyageLogEntry
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    // MARK: Writing

    public static func encodeVoyage(name: String) throws -> Data {
        try encoder.encode(VoyageBody(version: 1, name: name))
    }

    /// The leg's header line, then one line per fix, in time order within the leg: a fix
    /// before the leg's start, after its end or before the one before it is left out, as
    /// `decodeLeg` refuses a body with one. Throws for a leg still recording.
    public static func encodeLeg(_ leg: VoyageLeg, track: [VoyageTrackPoint], voyage: VoyageRef) throws -> Data {
        guard let end = leg.endedAt else { throw Failure.invalid }
        var data = try encoder.encode(LegHeader(version: 1, voyage: voyage, leg: leg))
        data.append(0x0A)
        var last = leg.startedAt
        for point in track {
            let time = point.position.timestamp
            guard time.isFinite, time >= last, time <= end else { continue }
            data.append(try RawFormat.line(point))
            last = time
        }
        return data
    }

    public static func encodeLogEntry(_ entry: VoyageLogEntry, voyage: VoyageRef) throws -> Data {
        try encoder.encode(LogBody(version: 1, voyage: voyage, entry: entry))
    }

    // MARK: Reading

    /// The voyage's name. Throws for another version or a blank name.
    public static func decodeVoyage(_ data: Data) throws -> String {
        let body = try JSONDecoder().decode(VoyageBody.self, from: data)
        guard body.version == 1 else { throw Failure.unsupportedVersion }
        guard !body.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Failure.invalid }
        return body.name
    }

    /// The leg record of leg `id`. Throws for another version, another leg's ID, a leg
    /// that hasn't ended (or ends before it starts, or at a time that isn't finite), a fix
    /// line that can't be read, or fixes out of time order or outside the leg (a journal
    /// read for sending never has them).
    public static func decodeLeg(_ data: Data, id: UUID) throws -> Leg {
        guard let newline = data.firstIndex(of: 0x0A) else { throw Failure.invalid }
        let header = try JSONDecoder().decode(LegHeader.self, from: data[data.startIndex..<newline])
        guard header.version == 1 else { throw Failure.unsupportedVersion }
        let leg = header.leg
        guard leg.id == id, leg.startedAt.isFinite, let end = leg.endedAt, end.isFinite, end >= leg.startedAt else {
            throw Failure.invalid
        }
        let decoder = JSONDecoder()
        let rest = data[(newline + 1)...]
        guard rest.isEmpty || rest.last == 0x0A else { throw Failure.invalid }
        let track = try rest.split(separator: 0x0A).map { line in
            try decoder.decode(VoyageTrackPoint.self, from: Data(line))
        }
        var last = leg.startedAt
        for point in track {
            let time = point.position.timestamp
            guard time.isFinite, time >= last, time <= end else { throw Failure.invalid }
            last = time
        }
        return Leg(voyage: header.voyage, leg: leg, track: track)
    }

    /// The log entry record of entry `id`. Throws for another version, another entry's ID
    /// or a time that isn't finite.
    public static func decodeLogEntry(_ data: Data, id: UUID) throws -> LogEntry {
        let body = try JSONDecoder().decode(LogBody.self, from: data)
        guard body.version == 1 else { throw Failure.unsupportedVersion }
        guard body.entry.id == id, body.entry.time.isFinite else { throw Failure.invalid }
        return LogEntry(voyage: body.voyage, entry: body.entry)
    }
}
