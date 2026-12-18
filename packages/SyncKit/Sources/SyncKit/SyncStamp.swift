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

    /// The latest revision a stamp may carry: the last millisecond of the year 9999. Keeps
    /// every revision far from overflow; see `SyncClock` for how far another device's stamps
    /// can move this device's clock.
    public static let maximumRevision: Int64 = 253_402_300_799_999

    public init(revision: Int64, device: String) {
        self.revision = revision
        self.device = device
    }

    public static func < (a: SyncStamp, b: SyncStamp) -> Bool {
        (a.revision, a.device) < (b.revision, b.device)
    }

    public var description: String { "[\(revision), \(device)]" }

    /// The device ID of collected versions (`collecting`): sorts after every device's random
    /// ID (lowercase hex and hyphens), and no device uses it.
    public static let collectedDevice = "~collected"

    /// The stamp of a deletion that every device derives alike from the version it removes
    /// (an unused waypoint's, docs/formats.md "Route and waypoint records"): the same
    /// revision, made by `collectedDevice`. It orders right after `stamp` and before any
    /// later revision, so devices that collect the same version write the same record, and a
    /// version made after it still wins.
    public static func collecting(_ stamp: SyncStamp) -> SyncStamp {
        SyncStamp(revision: stamp.revision, device: collectedDevice)
    }

    /// Whether this version was collected (`collecting`) rather than made by a device.
    public var isCollected: Bool { device == Self.collectedDevice }

    var isEncodable: Bool {
        (0...Self.maximumRevision).contains(revision) && !device.isEmpty
            && device.utf8.count <= Self.maximumDeviceByteCount
    }
}

/// A hybrid logical clock in milliseconds. A new local revision is
/// `max(now, highest revision seen + 1)`, and every revision observed from another device
/// raises "highest seen". So revisions never go backwards when the wall clock is corrected,
/// and a change made after seeing another device's version always wins over it.
///
/// Another device can move this clock at most `maximumDrift` past this device's wall
/// clock, as in a bounded-drift HLC: a stamp from far in the future (a wrong clock, or a
/// device holding the key that misbehaves) can't drag every later change there. A local
/// change to a record still orders after that record's current stamp, however far ahead
/// (`next(now:device:after:)`), so the effect stays on the records that carry such stamps.
public struct SyncClock: Hashable, Sendable, Codable {
    /// How far ahead of this device's wall clock another device can move it: one day.
    public static let maximumDrift: Int64 = 86_400_000

    /// The highest revision made here or observed from another device, within the drift
    /// bound. Never above `SyncStamp.maximumRevision` minus `maximumDrift`.
    public private(set) var highestSeen: Int64

    /// The highest `highestSeen` can be: a day below the revision limit, so a change to a
    /// record that carries no far-future stamp always gets a revision envelopes can carry.
    static let ceiling = SyncStamp.maximumRevision - maximumDrift

    public init(highestSeen: Int64 = 0) {
        self.highestSeen = min(max(0, highestSeen), Self.ceiling)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(highestSeen: try container.decode(Int64.self, forKey: .highestSeen))
    }

    /// The stamp for a local change by `device` at `now` (unix time, s), ordered after
    /// `current`, the changed record's stamp, if any. Successive changes to one record always
    /// get increasing stamps.
    public mutating func next(now: Double, device: String, after current: SyncStamp? = nil) -> SyncStamp {
        let millis = Self.millis(now)
        var revision = max(millis, highestSeen + 1)
        if let current { revision = max(revision, current.revision + 1) }
        highestSeen = max(highestSeen, min(revision, millis + Self.maximumDrift))
        return SyncStamp(revision: revision, device: device)
    }

    /// Notes a stamp from another device at `now` (unix time, s), so later local changes
    /// order after it, within the drift bound.
    public mutating func observe(_ stamp: SyncStamp, now: Double) {
        guard stamp.revision <= SyncStamp.maximumRevision else { return }
        highestSeen = max(highestSeen, min(stamp.revision, Self.millis(now) + Self.maximumDrift))
    }

    /// `now` in whole milliseconds, within 0...(`ceiling` − `maximumDrift`), so `now` plus
    /// the drift stays under the ceiling.
    private static func millis(_ now: Double) -> Int64 {
        guard now.isFinite else { return 0 }
        return Int64(max(0, min(now * 1000, Double(ceiling - maximumDrift))).rounded(.down))
    }
}
