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
    /// Trims and details of sessions recovered here, to send again at whatever version this
    /// device holds once that version is saved in iCloud, even if it came from another
    /// device meanwhile: a device that dropped them has forgotten them and needs it again.
    var resend: Set<SyncRecordID> = []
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
        // Sealed for the zone being left; the new one sends what it holds. The stamps they
        // were accepted at go too, or they would hold this device's versions back.
        unapplied = [:]
        held = [:]
        resend = []
        ledger.discardUncommitted()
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
    private var writeFailed = false
    private var unsavedEngineState: Data?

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
    /// set up here: its recording as a new version, and its trim and details sent again at
    /// the versions this device holds. A device that dropped them when it saw the session
    /// deleted forgot those versions (`forgetDroppedMetadata`), so it applies them again; a
    /// newer edit made elsewhere meanwhile still wins, as nobody changed them here. Call
    /// under the storage lock, right after the restore.
    @discardableResult
    func recordRecovery(of session: UUID, now: Date = .now) -> Bool {
        guard exists else { return false }
        update { state in
            let recording = SyncRecordID(.sessionRecording, session)
            state.ledger.recordLocalChange(to: recording, now: now.timeIntervalSince1970)
            state.pending.insert(recording)
            for id in [SyncRecordID(.sessionTrim, session), SyncRecordID(.sessionDetails, session)] {
                if let entry = state.ledger.entry(for: id), !entry.isTombstone {
                    state.pending.insert(id)
                    state.resend.insert(id)
                }
            }
        }
        return true
    }

    /// Forgets a session's trim and details in the ledger because this device is about to drop
    /// them (the session is deleted here for good), so an undo elsewhere brings them back
    /// here. Call under the storage lock, before removing them: the ledger must never claim
    /// a version whose content is gone, or an undo here would send an empty one under it.
    func forgetDroppedMetadata(of session: UUID) {
        guard exists else { return }
        update { state in
            for id in [SyncRecordID(.sessionTrim, session), SyncRecordID(.sessionDetails, session)] {
                state.ledger.forget(id)
                state.pending.remove(id)
            }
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

    /// Writes the state if it changed. Returns whether it is now saved.
    @discardableResult
    private func writeLocked() -> Bool {
        guard dirty, let cached else { return true }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
        let saved = (try? encoder.encode(cached)).map { write($0, to: stateURL) } ?? false
        if saved { dirty = false }
        writeFailed = !saved
        return saved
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
