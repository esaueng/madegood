/// What to do with a version received from another device.
public enum MergeDecision: Equatable, Sendable {
    /// The incoming version is newer: apply it here (write the content, or move the record to
    /// Recently Deleted for a tombstone), then `commit` it.
    case apply
    /// This device holds a newer version: keep it, and make sure it reaches the transport
    /// the old one came from. This is also how a rolled-back (older) envelope is refused.
    case keepLocal
    /// Both devices hold this exact version.
    case alreadyCurrent
}

/// This device's view of every record's newest version: its stamp and whether it is a
/// tombstone. Merging is last-writer-wins per record (docs/PLAN.md §7): an incoming version
/// replaces ours only when its stamp is newer, so every device that sees the same versions
/// ends with the same winners whatever order they arrive in. Tombstones stay in the ledger
/// so an older copy of a deleted record can never bring it back.
///
/// The ledger holds no content. Callers store content themselves and use the ledger to
/// decide, then `commit` once the content is safely written, so a failed write never leaves
/// the ledger claiming a version that isn't on disk.
public struct SyncLedger: Hashable, Sendable, Codable {
    public struct Entry: Hashable, Sendable, Codable {
        public var stamp: SyncStamp
        public var isTombstone: Bool

        public init(stamp: SyncStamp, isTombstone: Bool) {
            self.stamp = stamp
            self.isTombstone = isTombstone
        }
    }

    /// This device's stable random ID.
    public let device: String
    public private(set) var clock: SyncClock
    public private(set) var entries: [SyncRecordID: Entry]

    public init(device: String) {
        precondition(SyncStamp(revision: 0, device: device).isEncodable, "Device ID must be 1–255 UTF-8 bytes")
        self.device = device
        self.clock = SyncClock()
        self.entries = [:]
    }

    public func entry(for id: SyncRecordID) -> Entry? { entries[id] }

    /// Stamps a change made on this device at `now` (unix time, s) and records it. Returns
    /// the stamp to seal the new version with.
    @discardableResult
    public mutating func recordLocalChange(
        to id: SyncRecordID, isTombstone: Bool = false, now: Double
    ) -> SyncStamp {
        let stamp = clock.next(now: now, device: device)
        entries[id] = Entry(stamp: stamp, isTombstone: isTombstone)
        return stamp
    }

    /// Decides what to do with an incoming version. Observing its stamp raises the clock
    /// either way, so the next local change orders after it.
    public mutating func decide(incoming stamp: SyncStamp, for id: SyncRecordID) -> MergeDecision {
        clock.observe(stamp)
        return Self.decision(local: entries[id]?.stamp, incoming: stamp)
    }

    /// Records an incoming version after it has been applied. Ignores one that is not newer
    /// than what the ledger holds, so committing twice or out of order is harmless.
    public mutating func commit(_ stamp: SyncStamp, isTombstone: Bool, for id: SyncRecordID) {
        clock.observe(stamp)
        guard Self.decision(local: entries[id]?.stamp, incoming: stamp) == .apply else { return }
        entries[id] = Entry(stamp: stamp, isTombstone: isTombstone)
    }

    /// Forgets tombstones whose deletion is older than `cutoff` (unix time, s), once
    /// Recently Deleted no longer offers them. Older versions of those records arriving
    /// later would be applied again, so only drop tombstones every transport has seen.
    public mutating func dropTombstones(deletedBefore cutoff: Double) {
        let cutoffMillis = Int64((cutoff * 1000).rounded(.down))
        entries = entries.filter { !($0.value.isTombstone && $0.value.stamp.revision < cutoffMillis) }
    }

    public static func decision(local: SyncStamp?, incoming: SyncStamp) -> MergeDecision {
        guard let local else { return .apply }
        if incoming > local { return .apply }
        if incoming == local { return .alreadyCurrent }
        return .keepLocal
    }

    // Codable: entries keyed by the record ID's string form, so the stored JSON is readable.
    private enum CodingKeys: String, CodingKey { case device, clock, entries }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        device = try container.decode(String.self, forKey: .device)
        clock = try container.decode(SyncClock.self, forKey: .clock)
        let raw = try container.decode([String: Entry].self, forKey: .entries)
        var entries: [SyncRecordID: Entry] = [:]
        for (key, entry) in raw {
            guard let id = SyncRecordID(rawValue: key) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .entries, in: container, debugDescription: "Not a sync record ID: \(key)")
            }
            entries[id] = entry
        }
        self.entries = entries
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(device, forKey: .device)
        try container.encode(clock, forKey: .clock)
        try container.encode(
            Dictionary(uniqueKeysWithValues: entries.map { ($0.key.rawValue, $0.value) }), forKey: .entries)
    }
}
