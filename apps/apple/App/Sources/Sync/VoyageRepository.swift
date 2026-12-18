import Foundation
import SyncKit
import WaterKit

/// The voyage library (docs/formats.md, "Voyage library (iPhone)") as the recorder and
/// device sync share it: one `VoyageStore`, read and changed only under `lock`, so a version
/// from another device and an edit or fix here never land between a write and its ledger
/// entry. Edits that sync go through `edit`, which records them in the sync ledger with one
/// stamp; sync reads and writes through `body(for:)` and `apply(_:ledger:)`
/// (docs/formats.md, "Voyage records", #123).
///
/// What syncs: each voyage's name, each finished leg with its saved fixes, and each log
/// entry. A leg still recording stays on the device recording it.
final class VoyageRepository: @unchecked Sendable {
    let root: URL
    let lock: NSLock
    /// Where local edits are recorded; nil when this library never syncs (Release builds,
    /// demo and test launches).
    private let sync: SyncStateStore?
    /// Called after an edit was recorded in the ledger, outside the lock.
    private let recorded: @Sendable () -> Void
    private var opened: VoyageStore?

    init(root: URL, lock: NSLock = NSLock(), sync: SyncStateStore?, recorded: @escaping @Sendable () -> Void = {}) {
        self.root = root
        self.lock = lock
        self.sync = sync
        self.recorded = recorded
    }

    /// The app's library, in Application Support (a UI test's own library in Debug, which
    /// never syncs). Voyages sync only in builds that have them (`MADEGOOD_VOYAGES`).
    @MainActor static let app: VoyageRepository = {
        var root = URL.applicationSupportDirectory.appending(path: "Voyages", directoryHint: .isDirectory)
        var testLibrary = false
        #if DEBUG
            if let testRoot = VoyageRecorder.testLibraryRoot() {
                root = testRoot
                testLibrary = true
            }
        #endif
        var syncs = false
        #if MADEGOOD_VOYAGES
            syncs = !testLibrary && SyncModel.syncs(arguments: ProcessInfo.processInfo.arguments)
        #endif
        return VoyageRepository(root: root, sync: syncs ? .app : nil, recorded: { SyncModel.recordedLocalChange() })
    }()

    /// The library as it is now, opening it the first time. Throws when it can't be read.
    func current() throws -> VoyageStore {
        try lock.withLock { try storeLocked() }
    }

    /// Opens the library (creating its folder, left out of backups) once. Call under `lock`.
    private func storeLocked() throws -> VoyageStore {
        if let opened { return opened }
        let store = try VoyageStore(root: root)
        var url = root
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try url.setResourceValues(attributes)
        opened = store
        return store
    }

    // MARK: Changing here

    /// Runs a change that doesn't sync (a fix, a leg starting, auto legs) on the library.
    /// What it changed is kept even when it throws afterwards.
    func update<T>(_ body: (inout VoyageStore) throws -> T) throws -> T {
        try lock.withLock {
            var store = try storeLocked()
            defer { opened = store }
            return try body(&store)
        }
    }

    /// Runs an edit made on this device, then records every voyage, finished leg and log
    /// entry it changed, added or removed in the sync ledger with one stamp, if sync was
    /// ever set up here. `intending` names the records it is about to change that exist or
    /// are known before it (an entry edited or deleted, the leg it ends): each is written
    /// down in the sync state with its body before the edit, so an edit cut short between
    /// its write and its record (a crash) is recorded at the next start
    /// (`recoverInterruptedEdits`). When that can't be written down, the edit isn't made
    /// (`SyncStateStore.JournalUnsaved`). Records the edit adds (a new voyage or entry)
    /// that a crash leaves unrecorded are found by the library scan (`unstamped`). What the
    /// edit saved is kept and recorded even when it throws afterwards.
    func edit<T>(intending: [SyncRecordID] = [], at date: Date = .now, _ body: (inout VoyageStore) throws -> T) throws
        -> T
    {
        let (result, didRecord): (Result<T, any Error>, Bool) = try lock.withLock {
            var store = try storeLocked()
            // An edit cut short before is recorded first: this one may write down the same
            // records again, which would lose what the note said.
            let recovered = recoverLocked(in: store)
            if let sync {
                for id in intending {
                    try sync.intend(id, at: date, bodyBefore: try Self.body(for: id, in: store))
                }
            }
            let before = store.voyages
            let result = Result { try body(&store) }
            opened = store
            let changes = Self.changes(from: before, to: store.voyages)
            let didRecord = sync?.recordLocalChanges(changes, clearing: intending, now: date) ?? false
            return (result, recovered || didRecord)
        }
        if didRecord { recorded() }
        return try result.get()
    }

    /// The records an edit from `before` to `after` changed: true for a deletion. A voyage
    /// added or renamed, a leg that finished or was added finished, and a log entry added,
    /// changed, moved to another voyage or removed.
    static func changes(from before: [Voyage], to after: [Voyage]) -> [SyncRecordID: Bool] {
        var changes: [SyncRecordID: Bool] = [:]
        let names = Dictionary(before.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        for voyage in after where names[voyage.id] != voyage.name {
            changes[SyncRecordID(.voyage, voyage.id)] = false
        }
        let finished = Set(before.flatMap { $0.legs.filter { $0.endedAt != nil }.map(\.id) })
        for leg in after.flatMap(\.legs) where leg.endedAt != nil && !finished.contains(leg.id) {
            changes[SyncRecordID(.legJournal, leg.id)] = false
        }
        func entries(_ voyages: [Voyage]) -> [UUID: (entry: VoyageLogEntry, voyage: UUID)] {
            var byID: [UUID: (entry: VoyageLogEntry, voyage: UUID)] = [:]
            for voyage in voyages {
                for entry in voyage.log where byID[entry.id] == nil { byID[entry.id] = (entry, voyage.id) }
            }
            return byID
        }
        let old = entries(before)
        let new = entries(after)
        for id in old.keys where new[id] == nil { changes[SyncRecordID(.voyageLog, id)] = true }
        for (id, item) in new where old[id].map({ $0.entry != item.entry || $0.voyage != item.voyage }) ?? true {
            changes[SyncRecordID(.voyageLog, id)] = false
        }
        return changes
    }

    /// Records edits whose write happened but whose record didn't (the app stopped between
    /// them): each voyage record written down as about to change (`intents`) whose body
    /// differs now from the one written down, at the time of the edit, as a deletion when
    /// it is gone. An edit cut short before its write changed nothing and is only
    /// forgotten. Runs before every sync and every edit here. Returns whether it recorded
    /// any.
    @discardableResult
    func recoverInterruptedEdits() -> Bool {
        lock.withLock {
            guard let store = try? storeLocked() else { return false }
            return recoverLocked(in: store)
        }
    }

    /// `recoverInterruptedEdits`, under `lock`.
    private func recoverLocked(in store: VoyageStore) -> Bool {
        guard let sync, sync.exists, sync.state.intents.keys.contains(where: \.isVoyageLibrary) else { return false }
        return sync.update { state in
                var recorded = false
                for (id, intent) in state.intents.sorted(by: { $0.key < $1.key }) where id.isVoyageLibrary {
                    // Kept while the body can't be read now, to compare once it can.
                    let body: Data?
                    do {
                        body = try Self.body(for: id, in: store)
                    } catch {
                        continue
                    }
                    state.intents[id] = nil
                    // Gone, and there before: deleted. There, and different: changed.
                    let now = body.map(SyncEditIntent.digest)
                    guard now != intent.bodyBefore else { continue }
                    state.ledger.recordLocalChange(
                        to: id, isTombstone: body == nil, now: intent.at.timeIntervalSince1970)
                    state.pending.insert(id)
                    recorded = true
                }
                return recorded
            }
    }

    // MARK: Device sync

    /// What the library holds that the ledger doesn't know (made before sync was set up
    /// here, or added by an edit cut short before its record), to stamp as this device's:
    /// log entries, finished legs, and voyages. A voyage added here for a leg or entry from
    /// another device (`fromSync`, `SyncLocalState.voyagesFromSync`) is left alone: its own
    /// record is on its way from the device that named it.
    static func unstamped(in store: VoyageStore, ledger: SyncLedger, fromSync: Set<UUID>) -> [SyncRecordID: Bool] {
        var changes: [SyncRecordID: Bool] = [:]
        for voyage in store.voyages {
            let legs = voyage.legs.filter { $0.endedAt != nil }.map { SyncRecordID(.legJournal, $0.id) }
            let entries = voyage.log.map { SyncRecordID(.voyageLog, $0.id) }
            for id in legs + entries where ledger.entry(for: id) == nil { changes[id] = false }
            let id = SyncRecordID(.voyage, voyage.id)
            if ledger.entry(for: id) == nil, !fromSync.contains(voyage.id) { changes[id] = false }
        }
        return changes
    }

    /// The library for stamping what the ledger doesn't know (`unstamped`); nil when it
    /// can't be read. Call under `lock`.
    func storeForScan() -> VoyageStore? {
        try? storeLocked()
    }

    /// The content of a voyage, leg or log entry record, or nil when this device doesn't
    /// hold it (or holds the leg still recording). Throws when the library can't be read
    /// now. Call under `lock`.
    func body(for id: SyncRecordID) throws -> Data? {
        try Self.body(for: id, in: storeLocked())
    }

    private static func body(for id: SyncRecordID, in store: VoyageStore) throws -> Data? {
        guard let entity = id.entity else { return nil }
        switch id.kind {
        case .voyage:
            guard let voyage = store.voyages.first(where: { $0.id == entity }) else { return nil }
            return try VoyageRecordBodies.encodeVoyage(name: voyage.name)
        case .legJournal:
            for voyage in store.voyages {
                guard let leg = voyage.legs.first(where: { $0.id == entity }) else { continue }
                guard leg.endedAt != nil else { return nil }
                return try VoyageRecordBodies.encodeLeg(
                    leg, track: store.track(for: leg), voyage: .init(id: voyage.id, name: voyage.name))
            }
            return nil
        case .voyageLog:
            for voyage in store.voyages {
                guard let entry = voyage.log.first(where: { $0.id == entity }) else { continue }
                return try VoyageRecordBodies.encodeLogEntry(entry, voyage: .init(id: voyage.id, name: voyage.name))
            }
            return nil
        default:
            return nil
        }
    }

    /// Writes a version from another device, decided newer by the ledger
    /// (docs/formats.md, "Voyage records"):
    ///
    /// - A voyage is added, or renamed.
    /// - A finished leg is added with its fixes, unless it is here already: a finished leg
    ///   never changes.
    /// - A log entry replaces this device's copy; a deleted one goes.
    /// - A leg or entry whose voyage isn't here adds the voyage, named as the record says.
    /// - This version has no way to delete a voyage or a leg: their deletions are skipped.
    ///
    /// Call under `lock`.
    func apply(_ record: SyncRecord, ledger: SyncLedger) throws -> SessionSyncStorage.Outcome {
        guard let entity = record.id.entity else { return .skipped }
        var store = try storeLocked()
        defer { opened = store }
        switch (record.id.kind, record.body) {
        case (.voyage, .data(let data)):
            guard let name = try? VoyageRecordBodies.decodeVoyage(data) else { return .skipped }
            sync?.update(persist: false) { _ = $0.voyagesFromSync.remove(entity) }
            let isNew = !store.voyages.contains { $0.id == entity }
            try store.putVoyage(id: entity, name: name)
            return .applied(isNew ? .added : .edited)
        case (.legJournal, .data(let data)):
            guard let body = try? VoyageRecordBodies.decodeLeg(data, id: entity) else { return .skipped }
            noteVoyageFromSync(body.voyage.id, in: store)
            let added = try store.insertFinishedLeg(
                body.leg, track: body.track, voyageID: body.voyage.id, voyageName: body.voyage.name)
            return .applied(added ? .added : .none)
        case (.voyageLog, .data(let data)):
            guard let body = try? VoyageRecordBodies.decodeLogEntry(data, id: entity) else { return .skipped }
            noteVoyageFromSync(body.voyage.id, in: store)
            try store.putLogEntry(body.entry, voyageID: body.voyage.id, voyageName: body.voyage.name)
            return .applied(.edited)
        case (.voyageLog, .tombstone):
            return .applied(try store.removeLogEntry(entity) ? .deleted : .none)
        default:
            return .skipped
        }
    }

    /// Notes, and saves, before the write that adds it, a voyage a leg or entry from
    /// another device adds here, so the scan never takes it for this device's own, even
    /// after the app stops before the merge saves the rest of the sync state. Saving that
    /// early also writes the merge's state so far: the incoming stamp, still uncommitted,
    /// as when a write fails.
    private func noteVoyageFromSync(_ id: UUID, in store: VoyageStore) {
        guard !store.voyages.contains(where: { $0.id == id }) else { return }
        sync?.update { _ = $0.voyagesFromSync.insert(id) }
    }
}

extension SyncRecordID {
    /// A voyage, leg or log entry (the voyage library).
    var isVoyageLibrary: Bool { kind == .voyage || kind == .legJournal || kind == .voyageLog }
}
