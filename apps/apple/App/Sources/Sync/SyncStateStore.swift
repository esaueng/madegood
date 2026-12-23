import CryptoKit
import Foundation
import SyncKit

/// Why sync stopped or isn't running, kept so Settings can say so after a relaunch.
enum SyncProblem: String, Codable, Sendable, Equatable {
    /// No iCloud account on this iPhone (or iCloud Drive is restricted).
    case noAccount
    /// iCloud couldn't be reached; retrying.
    case network
    /// The person's iCloud storage is full.
    case quotaExceeded
    /// The zone's key check doesn't verify under the key it names: the zone was altered.
    case invalidCheck
    /// Something else failed; retrying.
    case other
}

/// Why iCloud sync turned itself off on this device, shown under the switch.
enum SyncNotice: String, Codable, Sendable, Equatable {
    /// The synced data was removed from iCloud on another device (or the zone was reset).
    case removedFromICloud
    /// The iCloud account signed out or changed.
    case accountChanged
}

/// What device sync keeps on this device (docs/device-sync.md): the ledger of every record's
/// newest version, the key the zone was synced with, the records waiting to go up, and what
/// Settings shows. No content and no keys: the content is in the app's stores, the key in
/// the iCloud Keychain.
struct SyncLocalState: Codable, Sendable, Equatable {
    var version = 1
    /// iCloud sync is on.
    var isEnabled = false
    /// The person has read what end-to-end encryption means for recovery (the sheet shown
    /// before sync turns on the first time).
    var acknowledgedWarning = false
    var ledger: SyncLedger
    /// The key this device last synced the zone with (`KeyCheck.resolve`'s `pinned`).
    var pinnedKey: SyncKeyID?
    /// Records whose newest version this device hasn't seen saved in iCloud yet.
    var pending: Set<SyncRecordID> = []
    /// The library has been compared with the zone once since sync last started over, so a
    /// local session the zone doesn't know is new (not one deleted elsewhere since).
    var hasFetchedZone = false
    /// Versions received from another device that couldn't be written here yet (a failed
    /// write), or whose write a crash cut short before it was committed (#397,
    /// `SyncStateStore.noteReceived`), by record name, still sealed. Tried again on every
    /// pass until written; until then this device neither sends nor takes an older version of
    /// those records.
    var unapplied: [String: WaitingRecord] = [:]
    /// Sessions that became live again here (an undo here, or a recording that brought back
    /// a session deleted here for good): their trim and details are fetched from the zone by
    /// name (`SessionSync.pullRestored`). Kept until that succeeds.
    var toPull: Set<UUID> = []
    /// For each session in `toPull`, which pull it is (`startPull`): a nearby device's answer
    /// ends a pull only if it was asked for during that pull, not before the session came
    /// back.
    var pullGenerations: [UUID: Int] = [:]
    var nextPullGeneration = 0
    var lastSynced: Date?
    var problem: SyncProblem?
    var notice: SyncNotice?
    /// Sync with nearby devices is on (docs/device-sync.md, Nearby).
    var nearbyEnabled = false
    /// The key this device syncs with nearby devices: iCloud sync's key whenever that runs,
    /// otherwise the one it last used or was paired with. Separate from `pinnedKey`, which
    /// names the key the iCloud zone was synced with: a pin there with no zone means the
    /// zone was removed.
    var nearbyKey: SyncKeyID?
    /// When this device last finished an exchange with a nearby device.
    var nearbyLastSynced: Date?
    /// Session records a local edit is about to change (#386): written before the edit's
    /// own write, and cleared in the same update that records the change, so a crash
    /// between the write and the record leaves them here for `SessionSync` to record.
    var intents: [SyncRecordID: SyncEditIntent] = [:]
    /// A local route edit being written (#386), with the same purpose as `intents`: the
    /// next edit or scan records what changed since the library written down here.
    var routeEdit: RouteEditIntent?
    /// Collected deletions an incoming route version is about to make (#386,
    /// `SyncStamp.collecting`): written before it writes the library, and cleared when they
    /// are committed, so a crash between the two leaves them here for `SessionSync` to
    /// commit. Sent again, the version finds nothing left to collect.
    var collecting: [SyncRecordID: SyncStamp] = [:]
    /// Voyages added here for a leg or log entry from another device whose own voyage record
    /// hasn't arrived (#123): the library scan doesn't stamp them as this device's.
    var voyagesFromSync: Set<UUID> = []

    /// A received version kept to apply later, as it came (sealed), with what its envelope
    /// says, so a newer version replaces it and an older one doesn't.
    struct WaitingRecord: Codable, Sendable, Equatable {
        var id: SyncRecordID
        var stamp: SyncStamp
        var envelope: Data
        /// It came from a nearby device: once written, it is also sent to iCloud.
        var relay = false
        /// A crash cut its write short (#397), so its content may be on disk already: applied
        /// before this device starts over, where one that was never written is dropped.
        var wasCutShort = false

        init(id: SyncRecordID, stamp: SyncStamp, envelope: Data, relay: Bool = false) {
            self.id = id
            self.stamp = stamp
            self.envelope = envelope
            self.relay = relay
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(SyncRecordID.self, forKey: .id)
            stamp = try container.decode(SyncStamp.self, forKey: .stamp)
            envelope = try container.decode(Data.self, forKey: .envelope)
            relay = try container.decodeIfPresent(Bool.self, forKey: .relay) ?? false
            wasCutShort = try container.decodeIfPresent(Bool.self, forKey: .wasCutShort) ?? false
        }
    }

    init(device: String) {
        ledger = SyncLedger(device: device)
    }

    /// Fields added after the first version of this file decode with their defaults, so a
    /// state written before them still loads (with its ledger).
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? false
        acknowledgedWarning = try container.decodeIfPresent(Bool.self, forKey: .acknowledgedWarning) ?? false
        ledger = try container.decode(SyncLedger.self, forKey: .ledger)
        pinnedKey = try container.decodeIfPresent(SyncKeyID.self, forKey: .pinnedKey)
        pending = try container.decodeIfPresent(Set<SyncRecordID>.self, forKey: .pending) ?? []
        hasFetchedZone = try container.decodeIfPresent(Bool.self, forKey: .hasFetchedZone) ?? false
        unapplied = try container.decodeIfPresent([String: WaitingRecord].self, forKey: .unapplied) ?? [:]
        toPull = try container.decodeIfPresent(Set<UUID>.self, forKey: .toPull) ?? []
        pullGenerations = try container.decodeIfPresent([UUID: Int].self, forKey: .pullGenerations) ?? [:]
        nextPullGeneration = try container.decodeIfPresent(Int.self, forKey: .nextPullGeneration) ?? 0
        lastSynced = try container.decodeIfPresent(Date.self, forKey: .lastSynced)
        problem = try container.decodeIfPresent(SyncProblem.self, forKey: .problem)
        notice = try container.decodeIfPresent(SyncNotice.self, forKey: .notice)
        nearbyEnabled = try container.decodeIfPresent(Bool.self, forKey: .nearbyEnabled) ?? false
        nearbyKey = try container.decodeIfPresent(SyncKeyID.self, forKey: .nearbyKey)
        nearbyLastSynced = try container.decodeIfPresent(Date.self, forKey: .nearbyLastSynced)
        // Notes for edits cut short: one this version can't read is dropped, never the state.
        intents = (try? container.decodeIfPresent([SyncRecordID: SyncEditIntent].self, forKey: .intents)) ?? [:]
        routeEdit = try? container.decodeIfPresent(RouteEditIntent.self, forKey: .routeEdit)
        collecting = (try? container.decodeIfPresent([SyncRecordID: SyncStamp].self, forKey: .collecting)) ?? [:]
        voyagesFromSync = (try? container.decodeIfPresent(Set<UUID>.self, forKey: .voyagesFromSync)) ?? []
    }

    /// The records with a received version waiting to be written here.
    var waitingRecords: Set<SyncRecordID> { Set(unapplied.values.map(\.id)) }

    /// Keeps a received version to apply later, unless a newer one is kept already.
    mutating func keepUnapplied(_ waiting: WaitingRecord, named name: String) {
        let kept = unapplied[name]
        if let kept, kept.stamp > waiting.stamp { return }
        unapplied[name] = waiting
        // Its write failed again: what the crash left on disk is still there.
        if kept?.wasCutShort == true { unapplied[name]?.wasCutShort = true }
    }

    /// Forgets a trim or details this device dropped, with everything kept for it: its ledger
    /// entry (never a tombstone), its pending mark, any received version still waiting to be
    /// written (sealed, so it would keep the name and notes), and the session's pull.
    mutating func forgetDropped(_ id: SyncRecordID) {
        ledger.forget(id)
        pending.remove(id)
        unapplied = unapplied.filter { $0.value.id != id }
        if let session = id.entity { endPull(session) }
    }

    /// The session came back: pull its trim and details. One already pulling keeps its pull.
    mutating func startPull(_ session: UUID) {
        toPull.insert(session)
        guard pullGenerations[session] == nil else { return }
        pullGenerations[session] = nextPullGeneration
        nextPullGeneration += 1
    }

    mutating func endPull(_ session: UUID) {
        toPull.remove(session)
        pullGenerations[session] = nil
    }

    /// Forgets the zone: the next start resolves the key from scratch and sends every record
    /// again. The ledger stays, tombstones included, so nothing deleted comes back. Nearby
    /// sync keeps its key: it has no zone to leave.
    mutating func startOver() {
        pinnedKey = nil
        hasFetchedZone = false
        pending = Set(ledger.entries.keys)
        // Sealed for the zone being left; the new one sends what it holds. The stamps they
        // were accepted at go too, or they would hold this device's versions back.
        unapplied = [:]
        // The whole zone is fetched again.
        toPull = []
        pullGenerations = [:]
        ledger.discardUncommitted()
    }
}

/// A local edit of a session record, written down before its write (#386).
struct SyncEditIntent: Codable, Sendable, Equatable {
    /// When the edit was made: its change is recorded at this time.
    var at: Date
    /// For a trim or details, a digest of its body before the edit (`digest(_:)`): the
    /// change is recorded only if the body differs now, as an edit cut short before its
    /// write changed nothing. Nil for a recording, whose place (History or Recently
    /// Deleted) says whether it changed.
    var bodyBefore: String?
    /// For a recording, whether the edit deletes it (true) or undoes its deletion (false):
    /// where it is now then says whether the edit happened, also while a received deletion
    /// or undo that the ledger doesn't have yet waits (#397). Nil for other records, and in
    /// notes from before this field.
    var deletes: Bool?

    static func digest(_ body: Data) -> String {
        SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
    }
}

/// A local route edit, written down before its write (#386): the library before it, and
/// when it was made.
struct RouteEditIntent: Codable, Sendable, Equatable {
    var before: RouteLibrarySnapshot
    var at: Date
}

/// Reads and writes `SyncLocalState` (and CloudKit's sync engine state beside it) in
/// Application Support, atomically. Thread-safe: SessionLibrary records local changes under
/// `RecordingTransfer.storageLock` (always taken before this store's own lock, never after).
///
/// The files are left out of device backups: a backup restored onto another iPhone must not
/// carry this device's ID, or two devices would stamp versions as one. A device without the
/// files starts over, fetching the zone before it compares its library with it.
final class SyncStateStore: @unchecked Sendable {
    let directory: URL
    private let lock = NSLock()
    private var cached: SyncLocalState?
    private var dirty = false
    private var writeFailed = false
    private var unsavedEngineState: Data?
    /// The received versions written down in `receivedDirectory`, by record name.
    private var received: [String: ReceivedNote] = [:]

    /// A received version written down before it is applied (`noteReceived`).
    private struct ReceivedNote {
        var byteCount: Int
        /// The state says what became of it, so its file goes once that state is saved.
        var isSettled: Bool
    }

    /// Received versions written down since the last save, in bytes, after which the state is
    /// saved within a batch too: so a first sync's recordings aren't all kept twice until
    /// the batch ends, and a crash leaves no more than about this to apply again.
    static let receivedByteLimit = 8 << 20

    init(directory: URL) {
        self.directory = directory
    }

    static var appDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Sync", isDirectory: true)
    }

    static let app = SyncStateStore(directory: appDirectory)

    private var stateURL: URL { directory.appendingPathComponent("state.json") }
    private var engineStateURL: URL { directory.appendingPathComponent("engine-state.json") }
    private var receivedDirectory: URL { directory.appendingPathComponent("received", isDirectory: true) }

    /// Whether sync was ever set up on this device: only then do local changes go in the ledger.
    var exists: Bool {
        lock.withLock { FileManager.default.fileExists(atPath: stateURL.path) }
    }

    var state: SyncLocalState {
        lock.withLock { loadLocked() }
    }

    /// Changes the state and, unless `persist` is false, writes it. Unwritten changes are
    /// written by the next `flush` or persisted update.
    @discardableResult
    func update<T>(persist: Bool = true, _ body: (inout SyncLocalState) throws -> T) rethrows -> T {
        try lock.withLock {
            var state = loadLocked()
            let result = try body(&state)
            if state != cached {
                cached = state
                dirty = true
            }
            if persist { writeLocked() }
            return result
        }
    }

    func flush() {
        lock.withLock { writeLocked() }
    }

    /// Changes the state and saves it, or, when it can't be saved, leaves it as it was and
    /// throws `JournalUnsaved`.
    private func journal(_ body: (inout SyncLocalState) -> Void) throws {
        try lock.withLock {
            let previous = loadLocked()
            let wasDirty = dirty
            var state = previous
            body(&state)
            guard state != previous else { return }
            cached = state
            dirty = true
            guard writeLocked() else {
                cached = previous
                dirty = wasDirty
                throw JournalUnsaved()
            }
        }
    }

    /// Records a change made on this device to `id`, if sync was ever set up here, and marks
    /// it to be sent. Returns whether it was recorded.
    @discardableResult
    func recordLocalChange(to id: SyncRecordID, isTombstone: Bool = false, now: Date = .now) -> Bool {
        guard exists else { return false }
        update { state in
            state.ledger.recordLocalChange(to: id, isTombstone: isTombstone, now: now.timeIntervalSince1970)
            state.pending.insert(id)
            state.intents[id] = nil
        }
        return true
    }

    /// The state couldn't be saved, so an edit that must be written down first isn't made.
    struct JournalUnsaved: Error {}

    /// Writes down, before a local edit's write, that it is about to change `id`, if sync was
    /// ever set up here (`intents`): when (`at`), for a trim or details the body it has before
    /// the edit, and for a recording whether it is deleted or restored. Returns whether it
    /// did. Throws, leaving nothing written down, when the state can't be saved: the edit
    /// isn't to be made then.
    @discardableResult
    func intend(_ id: SyncRecordID, at date: Date, bodyBefore: Data?, deletes: Bool? = nil) throws -> Bool {
        guard exists else { return false }
        try journal {
            $0.intents[id] = SyncEditIntent(
                at: date, bodyBefore: bodyBefore.map(SyncEditIntent.digest), deletes: deletes)
        }
        return true
    }

    /// The edit noted with `intend` failed before writing anything.
    func abandon(_ id: SyncRecordID) {
        guard exists else { return }
        update { $0.intents[id] = nil }
    }

    /// Writes down the route library before a local edit's write at `at`, if sync was ever
    /// set up here (`routeEdit`). Throws, as `intend` does, when the state can't be saved.
    func beginRouteEdit(_ before: RouteLibrarySnapshot, at date: Date) throws {
        guard exists else { return }
        try journal { $0.routeEdit = RouteEditIntent(before: before, at: date) }
    }

    /// Writes down collected deletions an incoming version is about to make, before it
    /// writes the library (`collecting`), if sync was ever set up here. Throws, as `intend`
    /// does, when the state can't be saved: the version isn't to be written then.
    func beginCollecting(_ collected: [SyncRecordID: SyncStamp]) throws {
        guard exists, !collected.isEmpty else { return }
        try journal { state in state.collecting.merge(collected) { max($0, $1) } }
    }

    /// The version noted with `beginCollecting` wasn't written.
    func abandonCollecting(_ ids: some Sequence<SyncRecordID>) {
        guard exists else { return }
        update { state in
            for id in ids { state.collecting[id] = nil }
        }
    }

    /// Records a local route edit: the records `changes` returns from the ledger and the
    /// library written down before it (if any), with one stamp at `now` (or, with nil, at
    /// the time written down), and clears that in the same update. Returns whether it
    /// recorded any.
    @discardableResult
    func recordRouteEdit(
        now: Date? = .now, _ changes: (_ ledger: SyncLedger, _ before: RouteLibrarySnapshot?) -> [SyncRecordID: Bool]
    ) -> Bool {
        guard exists else { return false }
        return update { state in
            let changes = changes(state.ledger, state.routeEdit?.before)
            let now = now ?? state.routeEdit?.at ?? .now
            state.routeEdit = nil
            guard state.ledger.recordLocalChanges(changes, now: now.timeIntervalSince1970) != nil else { return false }
            state.pending.formUnion(changes.keys)
            return true
        }
    }

    /// Records one voyage edit made on this device (#123), if sync was ever set up here:
    /// every record in `changes` (record → whether it is now a tombstone) with one stamp at
    /// `now`, marked to be sent. Clears what was written down for `intended` and for them.
    /// Returns whether it recorded any.
    @discardableResult
    func recordLocalChanges(
        _ changes: [SyncRecordID: Bool], clearing intended: [SyncRecordID], now: Date
    ) -> Bool {
        guard exists else { return false }
        return update { state in
            for id in intended { state.intents[id] = nil }
            for id in changes.keys { state.intents[id] = nil }
            guard state.ledger.recordLocalChanges(changes, now: now.timeIntervalSince1970) != nil else { return false }
            state.pending.formUnion(changes.keys)
            return true
        }
    }

    /// Records that a session came back from Recently Deleted on this device, if sync was ever
    /// set up here: its recording as a new version, and its trim and details to be pulled
    /// from the zone (`toPull`), so the newest version anywhere wins. Call under the storage
    /// lock, right after the restore.
    @discardableResult
    func recordRecovery(of session: UUID, now: Date = .now) -> Bool {
        guard exists else { return false }
        update { state in
            let recording = SyncRecordID(.sessionRecording, session)
            state.ledger.recordLocalChange(to: recording, now: now.timeIntervalSince1970)
            state.pending.insert(recording)
            state.intents[recording] = nil
            state.startPull(session)
        }
        return true
    }

    /// Forgets a trim or details this device just removed (the session is deleted here for
    /// good), so the ledger never claims content that is gone and a pull brings the zone's
    /// version back if the session returns. Call under the storage lock, right after that
    /// record's own removal succeeded. Tombstones are never forgotten.
    func forgetDropped(_ id: SyncRecordID) {
        guard exists else { return }
        update { $0.forgetDropped(id) }
    }

    // MARK: Received versions

    /// Writes down a received version, still sealed, in its own small file, before anything
    /// of it is written to the app's stores (#397). If the app stops before the state that
    /// commits it is saved, the next launch finds it here and keeps it as one whose write
    /// failed (`SyncLocalState.unapplied`), so it is applied again, and neither an older
    /// version nor a local change can be ordered wrongly around it. The whole version is
    /// kept, not only its stamp: a stamp without its record would hold back versions this
    /// device couldn't write or relay. Throws when it can't be written: the version isn't to
    /// be applied then. Call `settleReceived` once the state says what became of it.
    func noteReceived(_ waiting: SyncLocalState.WaitingRecord, named name: String) throws {
        try lock.withLock {
            _ = loadLocked()
            // An earlier version under this name is replaced only once the state that says
            // what became of it is saved.
            if received[name] != nil, !writeLocked() { throw JournalUnsaved() }
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            let data = try encoder.encode(waiting)
            try save(data, to: receivedDirectory.appendingPathComponent(name))
            received[name] = ReceivedNote(byteCount: data.count, isSettled: false)
        }
    }

    /// The version written down under `name` was committed, kept in `unapplied` or refused,
    /// and the state says so: its file goes with the next save of the state.
    func settleReceived(_ name: String) {
        lock.withLock {
            guard received[name] != nil else { return }
            received[name]?.isSettled = true
            if received.values.reduce(0, { $0 + $1.byteCount }) >= Self.receivedByteLimit { writeLocked() }
        }
    }

    /// Takes over the received versions a stop left written down: one newer than what the
    /// ledger holds waits in `unapplied`, with its stamp noted in the ledger, as after a
    /// failed write. The files go once this state is saved.
    private func takeOverReceivedLocked(into state: inout SyncLocalState) {
        let files = try? FileManager.default.contentsOfDirectory(
            at: receivedDirectory, includingPropertiesForKeys: nil)
        for file in files ?? [] {
            let name = file.lastPathComponent
            guard let data = try? Data(contentsOf: file) else { continue }
            received[name] = ReceivedNote(byteCount: data.count, isSettled: true)
            // Anything else is a file a stop left half written, or another version's.
            guard SyncKey.isOpaqueName(name),
                var waiting = try? PropertyListDecoder().decode(SyncLocalState.WaitingRecord.self, from: data),
                state.ledger.decide(incoming: waiting.stamp, for: waiting.id, now: Date.now.timeIntervalSince1970)
                    == .apply
            else { continue }
            waiting.wasCutShort = true
            state.keepUnapplied(waiting, named: name)
        }
    }

    /// Removes the files of received versions the saved state accounts for.
    private func removeSettledLocked() {
        for name in received.filter(\.value.isSettled).keys {
            let file = receivedDirectory.appendingPathComponent(name)
            try? FileManager.default.removeItem(at: file)
            // One that can't be removed now goes with a later save.
            if !FileManager.default.fileExists(atPath: file.path) { received[name] = nil }
        }
    }

    // MARK: Sync engine state

    var engineState: Data? {
        lock.withLock { try? Data(contentsOf: engineStateURL) }
    }

    /// Writes the transport's state after the ledger, and only once the ledger is written, so
    /// the transport's fetch cursor never gets ahead of changes this device hasn't saved: if
    /// the state can't be written, the old engine state stays and a relaunch fetches those
    /// changes again. Returns whether it was written. Removing it (nil) is always safe.
    /// Bytes that couldn't be saved are kept and saved by `saveUnsavedEngineState`.
    @discardableResult
    func saveEngineState(_ data: Data?) -> Bool {
        lock.withLock { saveEngineStateLocked(data) }
    }

    /// Saves engine state that couldn't be saved before. Returns whether nothing is left
    /// unsaved.
    @discardableResult
    func saveUnsavedEngineState() -> Bool {
        lock.withLock {
            guard let unsavedEngineState else { return writeLocked() }
            return saveEngineStateLocked(unsavedEngineState)
        }
    }

    private func saveEngineStateLocked(_ data: Data?) -> Bool {
        let saved = writeLocked()
        guard let data else {
            unsavedEngineState = nil
            try? FileManager.default.removeItem(at: engineStateURL)
            return saved
        }
        if saved, write(data, to: engineStateURL) {
            unsavedEngineState = nil
            return true
        }
        unsavedEngineState = data
        return false
    }

    /// The last attempt to save the state or the engine state failed (and nothing has saved
    /// since).
    var lastWriteFailed: Bool {
        lock.withLock { writeFailed || unsavedEngineState != nil }
    }

    // MARK: Files

    private func loadLocked() -> SyncLocalState {
        if let cached { return cached }
        var loaded: SyncLocalState
        if let data = try? Data(contentsOf: stateURL) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .secondsSince1970
            if let state = try? decoder.decode(SyncLocalState.self, from: data), state.version == 1 {
                loaded = state
            } else {
                // Unreadable (or a newer app's): kept aside, never overwritten in place.
                let aside = directory.appendingPathComponent("state-unreadable-\(UUID().uuidString).json")
                try? FileManager.default.moveItem(at: stateURL, to: aside)
                loaded = SyncLocalState(device: UUID().uuidString.lowercased())
                dirty = true
            }
        } else {
            loaded = SyncLocalState(device: UUID().uuidString.lowercased())
            dirty = true
        }
        let saved = loaded
        takeOverReceivedLocked(into: &loaded)
        if loaded != saved { dirty = true }
        cached = loaded
        return loaded
    }

    /// Writes the state if it changed, then removes the received versions it accounts for.
    /// Returns whether it is now saved.
    @discardableResult
    private func writeLocked() -> Bool {
        guard dirty, let cached else {
            removeSettledLocked()
            return true
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
        let saved = (try? encoder.encode(cached)).map { write($0, to: stateURL) } ?? false
        if saved {
            dirty = false
            removeSettledLocked()
        }
        writeFailed = !saved
        return saved
    }

    @discardableResult
    private func write(_ data: Data, to url: URL) -> Bool {
        do {
            try save(data, to: url)
            return true
        } catch {
            print("SyncStateStore: could not save the sync state: \(error.localizedDescription)")
            return false
        }
    }

    private func save(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var excluded = URLResourceValues()
        excluded.isExcludedFromBackup = true
        var folder = directory
        try? folder.setResourceValues(excluded)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
