import Foundation

/// The stable logical ID of something that syncs (docs/PLAN.md §7, Records). Session, voyage
/// and leg IDs are the device-generated UUIDs, so the same thing has the same ID on every
/// device. The string form (`rawValue`) is what an envelope seals and what its opaque name
/// is computed from; it never leaves the device in the clear.
public struct SyncRecordID: Hashable, Comparable, Sendable, Codable, CustomStringConvertible {
    public enum Kind: String, CaseIterable, Sendable, Codable {
        /// A session's raw recording and track. Immutable once written: only deleted.
        case sessionRecording = "session.recording"
        /// A session's trim.
        case sessionTrim = "session.trim"
        /// A session's name, notes and wind.
        case sessionDetails = "session.details"
        /// A voyage's index entry.
        case voyage = "voyage"
        /// A voyage's log.
        case voyageLog = "voyage.log"
        /// A leg's position journal.
        case legJournal = "leg.journal"
        /// The synced settings. One per person, so it has no entity ID.
        case settings = "settings"
        /// A route: its name, dates and waypoint order (docs/formats.md, "Route and
        /// waypoint records").
        case route = "route"
        /// A waypoint: its name, position and arrival radius.
        case waypoint = "waypoint"

        /// Kinds with one record per person rather than one per entity.
        public var isSingleton: Bool { self == .settings }

        /// Kinds whose content never changes after it is first written. Their versions
        /// differ only by deletion, so they never conflict.
        public var isImmutable: Bool { self == .sessionRecording }
    }

    public let kind: Kind
    /// The session, voyage, leg, route or waypoint this record belongs to; nil for singletons.
    public let entity: UUID?

    public init(_ kind: Kind, _ entity: UUID) {
        precondition(!kind.isSingleton, "\(kind) has no entity ID")
        self.kind = kind
        self.entity = entity
    }

    public static let settings = SyncRecordID(singleton: .settings)

    private init(singleton kind: Kind) {
        self.kind = kind
        self.entity = nil
    }

    /// `kind/uuid` with the UUID lowercased, or the bare kind for singletons.
    public var rawValue: String {
        guard let entity else { return kind.rawValue }
        return "\(kind.rawValue)/\(entity.uuidString.lowercased())"
    }

    /// Parses `rawValue`. Rejects unknown kinds and anything not in canonical form, so one
    /// record never has two spellings (and two opaque names).
    public init?(rawValue: String) {
        let parts = rawValue.split(separator: "/", omittingEmptySubsequences: false)
        guard let kind = Kind(rawValue: String(parts[0])) else { return nil }
        if kind.isSingleton {
            guard parts.count == 1 else { return nil }
            self.init(singleton: kind)
        } else {
            guard parts.count == 2, let uuid = UUID(uuidString: String(parts[1])) else { return nil }
            self.init(kind, uuid)
        }
        guard self.rawValue == rawValue else { return nil }
    }

    public var description: String { rawValue }

    public static func < (a: SyncRecordID, b: SyncRecordID) -> Bool { a.rawValue < b.rawValue }

    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        guard let id = SyncRecordID(rawValue: raw) else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "Not a sync record ID: \(raw)"))
        }
        self = id
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// One version of a record: what an envelope seals.
public struct SyncRecord: Equatable, Sendable {
    public enum Body: Equatable, Sendable {
        /// The record's content, in the format its kind defines (e.g. a recording's files).
        case data(Data)
        /// The record was deleted. The stamp's revision is the deletion time, which starts
        /// the 30-day Recently Deleted window on every device.
        case tombstone
    }

    public var id: SyncRecordID
    public var stamp: SyncStamp
    public var body: Body

    public init(id: SyncRecordID, stamp: SyncStamp, body: Body) {
        self.id = id
        self.stamp = stamp
        self.body = body
    }

    public var isTombstone: Bool { body == .tombstone }
}
