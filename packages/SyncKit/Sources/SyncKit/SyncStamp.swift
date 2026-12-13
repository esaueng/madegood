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

    public init(revision: Int64, device: String) {
        self.revision = revision
        self.device = device
    }

    public static func < (a: SyncStamp, b: SyncStamp) -> Bool {
        (a.revision, a.device) < (b.revision, b.device)
    }

    public var description: String { "[\(revision), \(device)]" }

    var isEncodable: Bool {
        revision >= 0 && !device.isEmpty && device.utf8.count <= Self.maximumDeviceByteCount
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
        self.highestSeen = max(0, highestSeen)
    }

    /// The stamp for a local change by `device` at `now` (unix time, s).
    public mutating func next(now: Double, device: String) -> SyncStamp {
        let millis = now.isFinite ? Int64(max(0, min(now * 1000, Double(Int64.max / 2))).rounded(.down)) : 0
        let revision = max(millis, highestSeen + 1)
        highestSeen = revision
        return SyncStamp(revision: revision, device: device)
    }

    /// Notes a stamp from another device, so later local changes order after it.
    public mutating func observe(_ stamp: SyncStamp) {
        highestSeen = max(highestSeen, stamp.revision)
    }
}
