/// A record version's position in the order every device agrees on: a hybrid-logical-clock
/// revision in milliseconds and the ID of the device that made it. Stamps compare as
/// (revision, device), as `SettingsSync.Stamp` in WaterKit does, so two devices that reach the
/// same revision independently still pick the same winner, and equal stamps are the same
/// version.
public struct SyncStamp: Comparable, Hashable, Sendable, Codable, CustomStringConvertible {
    /// Hybrid logical clock, milliseconds since 1970 (see `SyncClock`).
    public var revision: Int64
    /// The stable random ID of the device that made this version.
    public var device: String

    /// The longest device ID an envelope can carry, in UTF-8 bytes.
    public static let maximumDeviceByteCount = 255

    /// The latest revision a stamp may carry: the last millisecond of the year 9999. A
    /// bound, so an authentic but absurd revision from another device can't push the clock
    /// to where the next local change would overflow.
    public static let maximumRevision: Int64 = 253_402_300_799_999

    public init(revision: Int64, device: String) {
        self.revision = revision
        self.device = device
    }

    public static func < (a: SyncStamp, b: SyncStamp) -> Bool {
        (a.revision, a.device) < (b.revision, b.device)
    }

    public var description: String { "[\(revision), \(device)]" }

    var isEncodable: Bool {
        (0...Self.maximumRevision).contains(revision) && !device.isEmpty
            && device.utf8.count <= Self.maximumDeviceByteCount
    }
}

/// A hybrid logical clock in milliseconds. A new local revision is
/// `max(now, highest revision seen + 1)`, and every revision observed from another device
/// raises "highest seen". So revisions never go backwards when the wall clock is corrected,
/// and a change made after seeing another device's version always wins over it.
public struct SyncClock: Hashable, Sendable, Codable {
    /// The highest revision made here or observed from another device.
    public private(set) var highestSeen: Int64

    public init(highestSeen: Int64 = 0) {
        self.highestSeen = min(max(0, highestSeen), SyncStamp.maximumRevision)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(highestSeen: try container.decode(Int64.self, forKey: .highestSeen))
    }

    /// The stamp for a local change by `device` at `now` (unix time, s).
    public mutating func next(now: Double, device: String) -> SyncStamp {
        let limit = SyncStamp.maximumRevision
        let millis = now.isFinite ? Int64(max(0, min(now * 1000, Double(limit))).rounded(.down)) : 0
        // `highestSeen` never exceeds the limit (see `observe`), so this can't overflow. At
        // the limit itself revisions stop increasing, which is the year 9999.
        let revision = min(max(millis, highestSeen + 1), limit)
        highestSeen = revision
        return SyncStamp(revision: revision, device: device)
    }

    /// Notes a stamp from another device, so later local changes order after it.
    /// Revisions beyond `SyncStamp.maximumRevision` are ignored; envelopes can't carry them.
    public mutating func observe(_ stamp: SyncStamp) {
        guard stamp.revision <= SyncStamp.maximumRevision else { return }
        highestSeen = max(highestSeen, stamp.revision)
    }
}
