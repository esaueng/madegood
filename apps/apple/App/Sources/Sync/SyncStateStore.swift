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
    /// write), by record name, still sealed. Tried again on every pass until written; until
    /// then this device sends no older version of those records over them.
    var unapplied: [String: WaitingRecord] = [:]
    /// Trims and details received for a session whose recording is deleted here for good,
    /// by record name, still sealed: written if the recording comes back (an undo elsewhere).
    var held: [String: WaitingRecord] = [:]
    var lastSynced: Date?
    var problem: SyncProblem?
    var notice: SyncNotice?

    /// A received version kept to apply later, as it came (sealed), with what its envelope
    /// says, so a newer version replaces it and an older one doesn't.
    struct WaitingRecord: Codable, Sendable, Equatable {
        var id: SyncRecordID
        var stamp: SyncStamp
        var envelope: Data
    }

    init(device: String) {
        ledger = SyncLedger(device: device)
    }

    /// Forgets the zone: the next start resolves the key from scratch and sends every record
    /// again. The ledger stays, tombstones included, so nothing deleted comes back.
    mutating func startOver() {
        pinnedKey = nil
        hasFetchedZone = false
        pending = Set(ledger.entries.keys)
        // Sealed for the zone being left; the new one sends what it holds.
        unapplied = [:]
        held = [:]
    }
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

    /// Records a change made on this device to `id`, if sync was ever set up here, and marks
    /// it to be sent. Returns whether it was recorded.
    @discardableResult
    func recordLocalChange(to id: SyncRecordID, isTombstone: Bool = false, now: Date = .now) -> Bool {
        guard exists else { return false }
        update { state in
            state.ledger.recordLocalChange(to: id, isTombstone: isTombstone, now: now.timeIntervalSince1970)
            state.pending.insert(id)
        }
        return true
    }

    /// Records that a session came back from Recently Deleted on this device, if sync was ever
    /// set up here: its recording, and its trim and details if it has them, as new versions.
    /// A device that first saw the session deleted dropped its trim and details, so they go
    /// again with the recording. Call under the storage lock, right after the restore.
    @discardableResult
    func recordRecovery(of session: UUID, in storage: SessionSyncStorage, now: Date = .now) -> Bool {
        guard exists else { return false }
        let ids = [SyncRecordID(.sessionRecording, session)]
            + [SyncRecordID(.sessionTrim, session), SyncRecordID(.sessionDetails, session)].filter(storage.holdsContent)
        update { state in
            for id in ids {
                state.ledger.recordLocalChange(to: id, now: now.timeIntervalSince1970)
                state.pending.insert(id)
            }
        }
        return true
    }

    // MARK: Sync engine state

    var engineState: Data? {
        lock.withLock { try? Data(contentsOf: engineStateURL) }
    }

    /// Writes the transport's state after the ledger, so the ledger never lags behind the
    /// changes the transport has marked as fetched.
    func saveEngineState(_ data: Data?) {
        lock.withLock {
            writeLocked()
            if let data {
                write(data, to: engineStateURL)
            } else {
                try? FileManager.default.removeItem(at: engineStateURL)
            }
        }
    }

    // MARK: Files

    private func loadLocked() -> SyncLocalState {
        if let cached { return cached }
        let loaded: SyncLocalState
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
        cached = loaded
        return loaded
    }

    private func writeLocked() {
        guard dirty, let cached else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
        guard let data = try? encoder.encode(cached) else { return }
        if write(data, to: stateURL) { dirty = false }
    }

    @discardableResult
    private func write(_ data: Data, to url: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var excluded = URLResourceValues()
            excluded.isExcludedFromBackup = true
            var folder = directory
            try? folder.setResourceValues(excluded)
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return true
        } catch {
            print("SyncStateStore: could not save the sync state: \(error.localizedDescription)")
            return false
        }
    }
}
