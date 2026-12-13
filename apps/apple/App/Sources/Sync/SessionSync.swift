import Foundation
import SyncKit
import WaterKit

/// What Settings shows about sync.
enum SyncStatus: Equatable, Sendable {
    case off
    case settingUp
    case upToDate(lastSynced: Date?)
    case syncing(remaining: Int)
    /// The zone is sealed with a key this device doesn't hold yet.
    case waitingForKey
    /// The zone now names another key than the one this device synced with.
    case keyChanged
    case problem(SyncProblem)
}

/// Sync as Settings sees it at one moment.
struct SyncSnapshot: Equatable, Sendable {
    var sequence = 0
    var isEnabled = false
    var acknowledgedWarning = false
    var status = SyncStatus.off
    /// The key in use, as 6 groups of 4 digits.
    var fingerprint: String?
    var notice: SyncNotice?
    /// Records received that couldn't be opened or applied since launch.
    var skipped = 0
    /// This device has synced a zone (or is set up to): "Remove from iCloud" applies.
    var canRemoveFromICloud = false
}

/// Device sync of sessions through a transport (docs/device-sync.md): resolves the sync key
/// against the zone's key check, seals each changed record when the transport sends it, and
/// opens, merges and applies what it fetches.
///
/// Every record goes through SyncKit: `Envelope.seal` on the way out, `Envelope.open` and
/// `SyncLedger.decide` on the way in, then the write through the app's stores under the
/// storage lock, then `commit`, so the ledger never claims a version that isn't on disk.
/// Nothing is logged about records, keys or content.
actor SessionSync: SyncTransportDelegate {
    typealias Deleted = @Sendable ([RecordingStore.Entry]) -> Void

    nonisolated let store: SyncStateStore
    nonisolated let storage: SessionSyncStorage
    nonisolated let keyStore: any SyncKeyStore
    nonisolated let transport: any SyncTransport
    private let now: @Sendable () -> Date
    private let isRecording: @Sendable (URL) -> Bool
    private let retryBase: Duration
    private var onChange: @Sendable (SyncSnapshot) -> Void = { _ in }
    private var onApplied: @Sendable (_ deleted: [RecordingStore.Entry]) -> Void = { _ in }

    private enum Phase: Equatable {
        case idle
        case connecting
        case waitingForKey(SyncKeyID)
        case keyChanged(to: SyncKeyID)
        case invalidCheck
        case running
    }

    private var phase = Phase.idle
    private var key: SyncKey?
    private var transportStarted = false
    private var names: [String: SyncRecordID] = [:]
    /// The stamp each record was last sealed with, to know which version a save confirmed.
    private var sealedStamps: [String: SyncStamp] = [:]
    private var activity: SyncActivity?
    private var skipped = 0
    private var sequence = 0
    private var retryTask: Task<Void, Never>?
    private var retryDelay: Duration
    private var scanTask: Task<Void, Never>?

    init(
        store: SyncStateStore, storage: SessionSyncStorage, keyStore: any SyncKeyStore, transport: any SyncTransport,
        now: @escaping @Sendable () -> Date = { .now },
        isRecording: @escaping @Sendable (URL) -> Bool = { _ in false },
        retryBase: Duration = .seconds(30)
    ) {
        self.store = store
        self.storage = storage
        self.keyStore = keyStore
        self.transport = transport
        self.now = now
        self.isRecording = isRecording
        self.retryBase = retryBase
        self.retryDelay = retryBase
    }

    func observe(
        _ onChange: @escaping @Sendable (SyncSnapshot) -> Void,
        applied: @escaping @Sendable (_ deleted: [RecordingStore.Entry]) -> Void
    ) {
        self.onChange = onChange
        self.onApplied = applied
        publish()
    }

    // MARK: Turning it on and off

    /// Starts syncing if it is on (at launch).
    func start() async {
        storage.removeStaging()
        publish()
        guard store.exists, store.state.isEnabled else { return }
        await connect()
    }

    /// Turns iCloud sync on, after the person has read the warning.
    func turnOn() async {
        store.update { state in
            state.isEnabled = true
            state.acknowledgedWarning = true
            state.notice = nil
            state.problem = nil
        }
        await connect()
    }

    /// Stops syncing here. Local recordings, the ledger and the zone stay as they are.
    func turnOff() async {
        store.update { $0.isEnabled = false }
        await stopTransport()
        phase = .idle
        publish()
    }

    /// Deletes the zone and turns iCloud sync off here. Local recordings stay. Throws when
    /// the zone couldn't be deleted (sync is then as it was).
    func removeFromICloud() async throws {
        let wasEnabled = store.state.isEnabled
        await stopTransport()
        phase = .idle
        do {
            try await transport.deleteZone()
        } catch {
            if wasEnabled { Task { await self.connect() } }
            throw error
        }
        store.update { state in
            state.isEnabled = false
            state.startOver()
            state.problem = nil
            state.notice = nil
        }
        store.saveEngineState(nil)
        publish()
    }

    /// The person confirmed the zone's new key: pin it and start over with it.
    func acceptKeyChange() async {
        guard case .keyChanged(let to) = phase else { return }
        store.update { state in
            state.startOver()
            state.pinnedKey = to
        }
        store.saveEngineState(nil)
        phase = .idle
        await connect()
    }

    /// The app came to the foreground: catch up, and look for a key that may have arrived.
    func refresh() async {
        guard store.exists, store.state.isEnabled else { return }
        switch phase {
        case .running:
            try? await transport.fetchChanges()
            await enqueuePending()
            try? await transport.sendChanges()
        case .connecting:
            break
        default:
            await connect()
        }
    }

    /// Local changes were recorded in the ledger (`SyncStateStore.recordLocalChange`).
    func localChangesRecorded() async {
        await enqueuePending()
    }

    /// The library changed (a recording arrived from the watch, or a session ended): stamp
    /// recordings sync hasn't seen. Coalesced, so a burst of files scans once.
    func libraryChanged() {
        guard phase == .running, scanTask == nil else { return }
        scanTask = Task {
            try? await Task.sleep(for: .seconds(1))
            await self.scanNow()
        }
    }

    func scanNow() async {
        scanTask = nil
        guard phase == .running else { return }
        if scanLibrary() { await enqueuePending() }
    }

    // MARK: Key resolution

    private func connect() async {
        guard store.state.isEnabled, phase != .connecting else { return }
        retryTask?.cancel()
        retryTask = nil
        phase = .connecting
        publish()
        do {
            guard try await transport.accountIsAvailable() else {
                await stopTransport()
                return fail(.noAccount, retryAfter: .seconds(300))
            }
            var lookup = try await transport.keyCheck()
            var available = try keyStore.keys(preferring: store.state.pinnedKey)
            for _ in 0..<4 {
                var check: KeyCheck?
                if case .found(let data) = lookup {
                    guard let parsed = try? KeyCheck(serialized: data) else { return await stop(.invalidCheck) }
                    check = parsed
                }
                switch KeyCheck.resolve(available: available, zone: check, pinned: store.state.pinnedKey) {
                case .generate:
                    let new = SyncKey.generate()
                    try keyStore.save(new)
                    available.insert(new, at: 0)
                case .publish(let id):
                    guard let key = available.first(where: { $0.id == id }) else { return fail(.other) }
                    if lookup == .zoneMissing { try await transport.createZone() }
                    if let winner = try await transport.createKeyCheck(KeyCheck(key: key).serialized) {
                        // Another device turned sync on first: resolve again with its check.
                        lookup = .found(winner)
                    } else {
                        return try await begin(with: key)
                    }
                case .use(let id):
                    guard let key = available.first(where: { $0.id == id }) else { return fail(.other) }
                    return try await begin(with: key)
                case .waitForKey(let id):
                    await stop(.waitingForKey(id))
                    // The key arrives through the iCloud Keychain, which says nothing when it
                    // does: look again in a minute (and whenever the app comes forward).
                    return scheduleRetry(after: .seconds(60))
                case .invalidCheck:
                    return await stop(.invalidCheck)
                case .keyChanged(_, let to):
                    return await stop(.keyChanged(to: to))
                case .zoneRemoved:
                    return await turnOffAfterRemoval(.removedFromICloud)
                }
            }
            fail(.other)
        } catch {
            phase = .idle
            await stopTransport()
            switch error {
            case SyncTransportError.noAccount: fail(.noAccount, retryAfter: .seconds(300))
            case SyncTransportError.quotaExceeded: fail(.quotaExceeded)
            case SyncTransportError.network: fail(.network)
            default: fail(.other)
            }
        }
    }

    /// Syncs with `key`: pins it, starts the transport, fetches, stamps what the zone
    /// doesn't know yet, and sends.
    private func begin(with key: SyncKey) async throws {
        // Turned off while the key was being resolved.
        guard store.state.isEnabled else {
            phase = .idle
            return publish()
        }
        if self.key != key { names = [:] }
        self.key = key
        store.update { state in
            state.pinnedKey = key.id
            state.problem = nil
            state.notice = nil
        }
        for id in store.state.ledger.entries.keys { names[key.opaqueName(for: id)] = id }
        phase = .running
        if !transportStarted {
            await transport.start(delegate: self, state: store.engineState)
            transportStarted = true
        }
        publish()
        try await transport.fetchChanges()
        // A first fetch since starting over decides what the zone already knows; only then
        // is a session it doesn't know new here (and not deleted elsewhere since).
        if !store.state.hasFetchedZone { store.update { $0.hasFetchedZone = true } }
        _ = scanLibrary()
        await enqueuePending()
        try await transport.sendChanges()
        retryDelay = retryBase
        markSyncedIfDone()
    }

    private func stop(_ phase: Phase) async {
        await stopTransport()
        self.phase = phase
        publish()
    }

    private func stopTransport() async {
        retryTask?.cancel()
        retryTask = nil
        scanTask?.cancel()
        scanTask = nil
        key = nil
        sealedStamps = [:]
        guard transportStarted else { return }
        transportStarted = false
        await transport.stop()
    }

    /// The zone is gone, or the account changed: stop here rather than upload everything
    /// again, keep the local data, and say why. Turning it on again starts over.
    private func turnOffAfterRemoval(_ notice: SyncNotice) async {
        await stopTransport()
        phase = .idle
        store.update { state in
            state.isEnabled = false
            state.startOver()
            state.problem = nil
            state.notice = notice
        }
        store.saveEngineState(nil)
        publish()
    }

    private func fail(_ problem: SyncProblem, retryAfter delay: Duration? = nil) {
        if phase == .connecting { phase = .idle }
        store.update { $0.problem = problem }
        publish()
        scheduleRetry(after: delay ?? nextRetryDelay())
    }

    private func nextRetryDelay() -> Duration {
        defer { retryDelay = min(retryDelay * 2, .seconds(3600)) }
        return retryDelay
    }

    private func scheduleRetry(after delay: Duration) {
        retryTask?.cancel()
        retryTask = Task {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self.retry()
        }
    }

    private func retry() async {
        retryTask = nil
        if phase == .running {
            await enqueuePending()
            do {
                try await transport.sendChanges()
                markSyncedIfDone()
            } catch {
                fail(.network)
            }
        } else {
            await connect()
        }
    }

    // MARK: Local changes

    /// Stamps local sessions the ledger doesn't know: finished recordings in History (and
    /// their trims and details), and those in Recently Deleted as tombstones at their
    /// deletion time. Returns whether it stamped any.
    @discardableResult
    private func scanLibrary() -> Bool {
        guard store.state.hasFetchedZone else { return false }
        let isRecording = self.isRecording
        let sessions = storage.lock.withLock { storage.localSessions(isRecording: isRecording) }
        let now = now().timeIntervalSince1970
        return storage.lock.withLock {
            store.update { state in
                var stamped = false
                func stamp(_ id: SyncRecordID, tombstone: Bool = false, at time: Double) {
                    guard state.ledger.entry(for: id) == nil else { return }
                    state.ledger.recordLocalChange(to: id, isTombstone: tombstone, now: time)
                    state.pending.insert(id)
                    stamped = true
                }
                let deleted = sessions.compactMap { session in session.deletedAt.map { (session, $0) } }
                for (session, deletedAt) in deleted.sorted(by: { $0.1 < $1.1 }) {
                    stamp(.init(.sessionRecording, session.sessionId), tombstone: true, at: deletedAt.timeIntervalSince1970)
                }
                for session in sessions {
                    if session.deletedAt == nil { stamp(.init(.sessionRecording, session.sessionId), at: now) }
                    if session.hasTrim { stamp(.init(.sessionTrim, session.sessionId), at: now) }
                    if session.hasDetails { stamp(.init(.sessionDetails, session.sessionId), at: now) }
                }
                return stamped
            }
        }
    }

    private func enqueuePending() async {
        guard phase == .running, let key else { return publish() }
        let pending = store.state.pending
        var queued: [String] = []
        for id in pending.sorted() {
            let name = key.opaqueName(for: id)
            names[name] = id
            queued.append(name)
        }
        publish()
        guard !queued.isEmpty else { return }
        await transport.enqueue(queued)
    }

    private func markSyncedIfDone() {
        guard phase == .running else { return }
        store.update { state in
            if state.pending.isEmpty { state.lastSynced = now() }
            state.problem = nil
        }
        publish()
    }

    // MARK: SyncTransportDelegate

    func sealedRecord(named name: String) async -> SealedRecord? {
        guard phase == .running, let key, let id = names[name] else { return nil }
        let sealed: SealedRecord? = storage.lock.withLock {
            guard let entry = store.state.ledger.entry(for: id) else { return nil }
            let body: SyncRecord.Body
            if entry.isTombstone {
                body = .tombstone
            } else if let data = try? storage.body(for: id) {
                body = .data(data)
            } else {
                return nil
            }
            guard let sealed = try? Envelope.seal(SyncRecord(id: id, stamp: entry.stamp, body: body), with: key)
            else { return nil }
            sealedStamps[name] = entry.stamp
            return sealed
        }
        // Nothing here to send under that name (the recording left History, say): it isn't
        // pending any more. The ledger keeps its stamp.
        if sealed == nil { store.update { _ = $0.pending.remove(id) } }
        return sealed
    }

    func received(_ records: [TransportRecord]) async {
        guard phase == .running, let key else { return }
        var deleted: [RecordingStore.Entry] = []
        var changed = false
        var keepLocal: [String] = []
        for record in records {
            // Anything that isn't an authentic envelope under this key (another key's, a
            // damaged one, one under the wrong name) is skipped and counted, never applied.
            guard let opened = try? Envelope.open(record.envelope, named: record.name, with: key) else {
                skipped += 1
                continue
            }
            names[record.name] = opened.id
            switch merge(opened, name: record.name) {
            case .applied(let entries):
                changed = true
                deleted += entries
            case .keepLocal:
                keepLocal.append(record.name)
            case .none:
                break
            }
        }
        store.flush()
        if changed { onApplied(deleted) }
        publish()
        if !keepLocal.isEmpty {
            // This device holds a newer version than the zone: send it again.
            await transport.enqueue(keepLocal)
        }
    }

    private enum MergeResult {
        case applied(deleted: [RecordingStore.Entry])
        case keepLocal
        case none
    }

    /// decide → apply → commit, under the storage lock.
    private func merge(_ record: SyncRecord, name: String) -> MergeResult {
        let time = now().timeIntervalSince1970
        return storage.lock.withLock {
            let decision = store.update(persist: false) {
                $0.ledger.decide(incoming: record.stamp, for: record.id, now: time)
            }
            switch decision {
            case .apply:
                guard let session = record.id.entity else { return .none }
                let recordingID = SyncRecordID(.sessionRecording, session)
                let recordingIsGone =
                    record.id.kind != .sessionRecording
                    && store.state.ledger.entry(for: recordingID)?.isTombstone == true
                    && storage.historyFolder(for: session) == nil && storage.deletedEntry(for: session) == nil
                let deletedEntry = record.isTombstone ? storage.historyFolder(for: session).map(RecordingStore.entry(in:)) : nil
                let outcome: SessionSyncStorage.Outcome
                do {
                    outcome = try storage.apply(record, recordingIsGone: recordingIsGone)
                } catch {
                    // Not written: not committed. The ledger remembers it as pending, so a
                    // local change orders after it, and the next fetch can bring it again.
                    skipped += 1
                    return .none
                }
                guard case .applied(let change) = outcome else {
                    skipped += 1
                    return .none
                }
                store.update(persist: false) { state in
                    state.ledger.commit(record.stamp, isTombstone: record.isTombstone, for: record.id, now: time)
                    // The version this device was about to send is older: drop it.
                    state.pending.remove(record.id)
                }
                if change == .none { return .none }
                return .applied(deleted: change == .deleted ? deletedEntry.map { [$0] } ?? [] : [])
            case .keepLocal:
                store.update(persist: false) { _ = $0.pending.insert(record.id) }
                return .keepLocal
            case .alreadyCurrent:
                // The zone holds the version this device holds.
                if store.state.pending.contains(record.id), sealedStamps[name] == record.stamp {
                    store.update(persist: false) { _ = $0.pending.remove(record.id) }
                }
                return .none
            case .refused:
                return .none
            }
        }
    }

    func keyCheckChanged(_ check: Data?) async {
        guard phase == .running, let key else { return }
        if check == KeyCheck(key: key).serialized { return }
        // Seal nothing more until the change is resolved (and, if need be, confirmed).
        await stopTransport()
        phase = .idle
        await connect()
    }

    func sent(_ names: [String]) async {
        store.update { state in
            for name in names {
                defer { sealedStamps[name] = nil }
                guard let id = self.names[name], let stamp = sealedStamps[name],
                    state.ledger.entry(for: id)?.stamp == stamp
                else { continue }
                state.pending.remove(id)
            }
        }
        markSyncedIfDone()
    }

    func failedToSend(_ names: [String], _ error: SyncTransportError) async {
        for name in names { sealedStamps[name] = nil }
        switch error {
        case .zoneMissing: await zoneWasRemoved()
        case .noAccount: fail(.noAccount, retryAfter: .seconds(300))
        case .quotaExceeded: fail(.quotaExceeded)
        case .network: fail(.network)
        case .other: fail(.other)
        }
    }

    func zoneWasRemoved() async {
        guard store.state.isEnabled, phase == .running else { return }
        await turnOffAfterRemoval(.removedFromICloud)
    }

    func accountChanged(signedIn: Bool) async {
        if signedIn {
            if phase != .running { await connect() }
        } else if store.state.isEnabled {
            await turnOffAfterRemoval(.accountChanged)
        }
    }

    func transportStateChanged(_ state: Data?) async {
        guard transportStarted else { return }
        store.saveEngineState(state)
    }

    func activity(_ activity: SyncActivity) async {
        self.activity = activity
        switch activity {
        case .fetched, .sent: markSyncedIfDone()
        case .fetching, .sending: publish()
        }
    }

    // MARK: Status

    func snapshot() -> SyncSnapshot {
        let state = store.exists ? store.state : nil
        var snapshot = SyncSnapshot()
        snapshot.sequence = sequence
        snapshot.isEnabled = state?.isEnabled ?? false
        snapshot.acknowledgedWarning = state?.acknowledgedWarning ?? false
        snapshot.notice = state?.notice
        snapshot.skipped = skipped
        snapshot.fingerprint = phase == .running ? key?.fingerprint.description : nil
        snapshot.canRemoveFromICloud = state.map { $0.isEnabled || $0.pinnedKey != nil } ?? false
        guard let state, state.isEnabled else {
            snapshot.status = .off
            return snapshot
        }
        switch phase {
        case .waitingForKey: snapshot.status = .waitingForKey
        case .keyChanged: snapshot.status = .keyChanged
        case .invalidCheck: snapshot.status = .problem(.invalidCheck)
        case .connecting: snapshot.status = state.problem.map(SyncStatus.problem) ?? .settingUp
        case .idle: snapshot.status = state.problem.map(SyncStatus.problem) ?? .settingUp
        case .running:
            if let problem = state.problem {
                snapshot.status = .problem(problem)
            } else if !state.pending.isEmpty || activity == .fetching {
                snapshot.status = .syncing(remaining: state.pending.count)
            } else {
                snapshot.status = .upToDate(lastSynced: state.lastSynced)
            }
        }
        return snapshot
    }

    private func publish() {
        sequence += 1
        onChange(snapshot())
    }
}
