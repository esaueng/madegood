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
    /// The stamp is outside the range envelopes can carry (only possible from corrupted
    /// local data, as `Envelope.open` refuses such stamps): ignore the version.
    case refused
}

/// This device's view of every record's newest version: its stamp and whether it is a
/// tombstone. Merging is last-writer-wins per record (docs/PLAN.md §7): an incoming version
/// replaces ours only when its stamp is newer, so every device that sees the same versions
/// ends with the same winners whatever order they arrive in. Tombstones stay in the ledger
/// for good, even after Recently Deleted purges the content: an entry is a few dozen bytes,
/// and forgetting one would let a transport bring the record back by replaying an older,
/// authentic envelope.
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
    /// For each record, the newest incoming stamp `decide` said to apply that hasn't been
    /// committed yet (its write failed, or is still running). A local change orders after
    /// it too, so retrying the incoming version later can't overwrite that change.
    public private(set) var pending: [SyncRecordID: SyncStamp]

    /// The largest revision stored data may hold: far above anything real, far below
    /// overflow for the `+ 1` of a local change.
    static let storedRevisionLimit = Int64.max / 4

    public init(device: String) {
        precondition(SyncStamp(revision: 0, device: device).isEncodable, "Device ID must be 1–255 UTF-8 bytes")
        self.device = device
        self.clock = SyncClock()
        self.entries = [:]
        self.pending = [:]
    }

    public func entry(for id: SyncRecordID) -> Entry? { entries[id] }

    /// Stamps a change made on this device at `now` (unix time, s) and records it. Returns
    /// the stamp to seal the new version with.
    @discardableResult
    public mutating func recordLocalChange(
        to id: SyncRecordID, isTombstone: Bool = false, now: Double
    ) -> SyncStamp {
        let floor = [entries[id]?.stamp, pending[id]].compactMap { $0 }.max()
        let stamp = clock.next(now: now, device: device, after: floor)
        entries[id] = Entry(stamp: stamp, isTombstone: isTombstone)
        pending[id] = nil
        return stamp
    }

    /// Stamps one change made on this device at `now` (unix time, s) to several records
    /// (`changes`: record → whether it is now a tombstone) with a single stamp, ordered after
    /// every one of them, and records it. Concurrent edits that change the same records
    /// then win or lose as a whole. Returns the stamp, or nil when `changes` is empty.
    @discardableResult
    public mutating func recordLocalChanges(_ changes: [SyncRecordID: Bool], now: Double) -> SyncStamp? {
        guard !changes.isEmpty else { return nil }
        let floor = changes.keys.flatMap { [entries[$0]?.stamp, pending[$0]] }.compactMap { $0 }.max()
        let stamp = clock.next(now: now, device: device, after: floor)
        for (id, isTombstone) in changes {
            entries[id] = Entry(stamp: stamp, isTombstone: isTombstone)
            pending[id] = nil
        }
        return stamp
    }

    /// Decides what to do with an incoming version received at `now` (unix time, s).
    /// Observing its stamp raises the clock either way, so the next local change orders
    /// after it.
    public mutating func decide(incoming stamp: SyncStamp, for id: SyncRecordID, now: Double) -> MergeDecision {
        guard stamp.isEncodable else { return .refused }
        clock.observe(stamp, now: now)
        let decision = Self.decision(local: entries[id]?.stamp, incoming: stamp)
        if decision == .apply, pending[id].map({ $0 < stamp }) ?? true { pending[id] = stamp }
        return decision
    }

    /// Records an incoming version after it has been applied. Ignores one that is not newer
    /// than what the ledger holds, so committing twice or out of order is harmless.
    /// Ignores a stamp `decide` would refuse.
    public mutating func commit(_ stamp: SyncStamp, isTombstone: Bool, for id: SyncRecordID, now: Double) {
        guard stamp.isEncodable else { return }
        clock.observe(stamp, now: now)
        guard Self.decision(local: entries[id]?.stamp, incoming: stamp) == .apply else { return }
        entries[id] = Entry(stamp: stamp, isTombstone: isTombstone)
        if let waiting = pending[id], waiting <= stamp { pending[id] = nil }
    }

    /// Forgets a record whose content this device dropped (a session's trim or details,
    /// when the session is deleted here for good), so the same version is applied again if
    /// it is sent again (an undo on another device re-sends it at its stamp). The clock keeps
    /// what it observed. A tombstone is never forgotten: that would let an older version of
    /// its record come back.
    public mutating func forget(_ id: SyncRecordID) {
        guard entries[id]?.isTombstone != true else { return }
        entries[id] = nil
        pending[id] = nil
    }

    /// Drops every incoming stamp `decide` said to apply that was never committed, when the
    /// versions they stand for are gone (this device left the zone they came from), so they
    /// no longer hold back this device's own versions.
    public mutating func discardUncommitted() {
        pending = [:]
    }

    public static func decision(local: SyncStamp?, incoming: SyncStamp) -> MergeDecision {
        guard let local else { return .apply }
        if incoming > local { return .apply }
        if incoming == local { return .alreadyCurrent }
        return .keepLocal
    }

    // Codable: entries keyed by the record ID's string form, so the stored JSON is readable.
    private enum CodingKeys: String, CodingKey { case device, clock, entries, pending }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        device = try container.decode(String.self, forKey: .device)
        clock = try container.decode(SyncClock.self, forKey: .clock)
        func records<Value>(
            _ raw: [String: Value], limit: Int64, stamp: (Value) -> SyncStamp
        ) throws -> [SyncRecordID: Value] {
            var out: [SyncRecordID: Value] = [:]
            for (key, value) in raw {
                let stamp = stamp(value)
                guard let id = SyncRecordID(rawValue: key), (0...limit).contains(stamp.revision),
                    !stamp.device.isEmpty, stamp.device.utf8.count <= SyncStamp.maximumDeviceByteCount
                else {
                    throw DecodingError.dataCorruptedError(
                        forKey: .entries, in: container, debugDescription: "Not a valid ledger entry: \(key)")
                }
                out[id] = value
            }
            return out
        }
        // Entries may hold this device's own changes past the revision limit (see
        // `SyncClock`); pending stamps only ever come from `decide`, which refuses those.
        entries = try records(
            try container.decode([String: Entry].self, forKey: .entries), limit: Self.storedRevisionLimit
        ) { $0.stamp }
        pending = try records(
            try container.decodeIfPresent([String: SyncStamp].self, forKey: .pending) ?? [:],
            limit: SyncStamp.maximumRevision
        ) { $0 }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(device, forKey: .device)
        try container.encode(clock, forKey: .clock)
        try container.encode(
            Dictionary(uniqueKeysWithValues: entries.map { ($0.key.rawValue, $0.value) }), forKey: .entries)
        try container.encode(
            Dictionary(uniqueKeysWithValues: pending.map { ($0.key.rawValue, $0.value) }), forKey: .pending)
    }
}
