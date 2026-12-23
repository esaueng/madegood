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
/// opens, merges and applies what it fetches. Nearby devices (`NearbyService`) go through
/// the same sealing, merge and apply code (see "Nearby peers" below), so both transports
/// keep the same rules and can be on together.
///
/// Every record goes through SyncKit: `Envelope.seal` on the way out, `Envelope.open` and
/// `SyncLedger.decide` on the way in, then the write through the app's stores under the
/// storage lock, then `commit`, so the ledger never claims a version that isn't on disk. The
/// version is written down before that write (`SyncStateStore.noteReceived`), so a crash
/// before the ledger is saved can't leave content on disk that the ledger doesn't know (#397).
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
    /// Counts connection attempts: turning off, removing from iCloud or starting again makes
    /// any attempt still waiting on the network stale, and a stale one does nothing more.
    private var attempt = 0
    /// Zone and key-check creations still waiting on iCloud, and who waits for them to land
    /// ("Remove from iCloud" deletes the zone only after).
    private var mutationsInFlight = 0
    private var mutationWaiters: [CheckedContinuation<Void, Never>] = []
    /// "Remove from iCloud" is running: nothing connects, refreshes or scans meanwhile.
    private var removing = false
    private var pulling = false
    /// The key nearby connections run with now (`activateNearby`); nil while nearby is off.
    /// Whenever iCloud sync runs, it is the same key (`begin`).
    private var nearbyKeyInUse: SyncKey?
    /// Opaque names under `nearbyKeyInUse`, to find what a nearby device asks for.
    private var peerNames: [String: SyncRecordID] = [:]
    /// Versions too large for one nearby frame (`NearbyWire.maximumEnvelopeLength`): left
    /// out of inventories, so nearby devices don't ask for them again. Kept until relaunch.
    private var tooLargeForNearby: [SyncRecordID: SyncStamp] = [:]
    private var onNearbyKeyChange: @Sendable () -> Void = {}
    /// Called when merging recorded a change of this device's own (a waypoint a newer route
    /// still uses, kept over its deletion), for nearby devices to hear of it.
    private var onLocalChange: @Sendable () -> Void = {}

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

    /// Called when merging recorded a change of this device's own.
    func observeLocalChanges(_ changed: @escaping @Sendable () -> Void) {
        onLocalChange = changed
    }

    /// Called when nearby connections must start again with another key (iCloud sync began
    /// with a key other than the nearby one).
    func observeNearbyKey(_ changed: @escaping @Sendable () -> Void) {
        onNearbyKeyChange = changed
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
        attempt += 1
        store.update { $0.isEnabled = false }
        await stopTransport()
        phase = .idle
        publish()
    }

    /// Deletes the zone and turns iCloud sync off here. Local recordings stay. Throws when
    /// the zone couldn't be deleted (sync is then as it was).
    func removeFromICloud() async throws {
        let wasEnabled = store.state.isEnabled
        removing = true
        defer { removing = false }
        attempt += 1
        await stopTransport()
        phase = .idle
        // A creation already sent would land after the deletion and bring the zone back.
        await mutationsSettled()
        do {
            try await transport.deleteZone()
        } catch {
            if wasEnabled { Task { await self.connect() } }
            throw error
        }
        await retryWaiting(startingOver: true)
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
        await retryWaiting(startingOver: true)
        // Turned off or restarted meanwhile.
        guard phase == .keyChanged(to: to) else { return }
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
        guard !removing, store.exists, store.state.isEnabled else { return }
        switch phase {
        case .running:
            await retryWaiting()
            try? await transport.fetchChanges()
            await pullRestored()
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
        // A session recovered here pulls its trim and details first.
        await pullRestored()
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

    /// Whether the connection attempt `mine` is still the one to act on: sync is on and
    /// nothing has stopped or restarted it since. Checked after every wait, before anything
    /// that touches the keychain or iCloud.
    private func isCurrent(_ mine: Int) -> Bool {
        attempt == mine && store.state.isEnabled
    }

    /// Runs a change to the zone (creating it or its key check), counted while in flight.
    private func mutating<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        mutationsInFlight += 1
        defer {
            mutationsInFlight -= 1
            if mutationsInFlight == 0 {
                let waiters = mutationWaiters
                mutationWaiters = []
                waiters.forEach { $0.resume() }
            }
        }
        return try await body()
    }

    /// Returns once no zone change is in flight.
    private func mutationsSettled() async {
        while mutationsInFlight > 0 {
            await withCheckedContinuation { mutationWaiters.append($0) }
        }
    }

    // MARK: Key resolution

    private func connect() async {
        guard !removing, store.state.isEnabled, phase != .connecting else { return }
        retryTask?.cancel()
        retryTask = nil
        attempt += 1
        let mine = attempt
        phase = .connecting
        publish()
        do {
            let hasAccount = try await transport.accountIsAvailable()
            guard isCurrent(mine) else { return }
            guard hasAccount else {
                await stopTransport()
                return fail(.noAccount, retryAfter: .seconds(300))
            }
            var lookup = try await transport.keyCheck()
            guard isCurrent(mine) else { return }
            // With no zone yet, the key nearby devices already sync with is the one to publish.
            var available = try keyStore.keys(preferring: store.state.pinnedKey ?? store.state.nearbyKey)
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
                    if lookup == .zoneMissing {
                        try await mutating { try await transport.createZone() }
                        guard isCurrent(mine) else { return }
                    }
                    let check = KeyCheck(key: key).serialized
                    let winner = try await mutating { try await transport.createKeyCheck(check) }
                    guard isCurrent(mine) else { return }
                    if let winner {
                        // Another device turned sync on first: resolve again with its check.
                        lookup = .found(winner)
                    } else {
                        return try await begin(with: key, attempt: mine)
                    }
                case .use(let id):
                    guard let key = available.first(where: { $0.id == id }) else { return fail(.other) }
                    return try await begin(with: key, attempt: mine)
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
            // Turned off or restarted meanwhile: that decides what happens now.
            guard attempt == mine else { return }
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
    private func begin(with key: SyncKey, attempt mine: Int) async throws {
        // Turned off while the key was being resolved.
        guard isCurrent(mine) else {
            if attempt == mine { phase = .idle }
            return publish()
        }
        if self.key != key { names = [:] }
        self.key = key
        let nearbyMoves = store.state.nearbyKey != key.id
        store.update { state in
            state.pinnedKey = key.id
            state.problem = nil
            state.notice = nil
            // Nearby devices sync with the key iCloud sync uses: one key at a time.
            state.nearbyKey = key.id
        }
        if nearbyMoves, nearbyKeyInUse != nil, nearbyKeyInUse != key {
            nearbyKeyInUse = nil
            onNearbyKeyChange()
        }
        for id in store.state.ledger.entries.keys { names[key.opaqueName(for: id)] = id }
        phase = .running
        if !transportStarted {
            transportStarted = true
            await transport.start(delegate: self, state: store.engineState)
            guard isCurrent(mine) else { return }
        }
        publish()
        // Before anything from elsewhere lands on top of an edit the app stopped in.
        recoverInterruptedEdits()
        try await transport.fetchChanges()
        guard isCurrent(mine) else { return }
        // A first fetch since starting over decides what the zone already knows; only then
        // is a session it doesn't know new here (and not deleted elsewhere since).
        if !store.state.hasFetchedZone { store.update { $0.hasFetchedZone = true } }
        await retryWaiting()
        await pullRestored()
        _ = scanLibrary()
        await enqueuePending()
        guard isCurrent(mine) else { return }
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
        attempt += 1
        await stopTransport()
        phase = .idle
        await retryWaiting(startingOver: true)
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
        let engineStateSaved = store.saveUnsavedEngineState()
        if !engineStateSaved { publish() }
        if phase == .running {
            await retryWaiting()
            await pullRestored()
            await enqueuePending()
            let mine = attempt
            do {
                try await transport.sendChanges()
                if isCurrent(mine) { markSyncedIfDone() }
            } catch {
                if isCurrent(mine) { fail(.network) }
            }
        } else {
            // Versions a nearby device sent that failed to write: no iCloud pass to wait for.
            await retryWaiting()
            await connect()
        }
        // Engine state still unsaved: keep trying, with backoff, until it is.
        if !engineStateSaved, retryTask == nil, !store.saveUnsavedEngineState() {
            scheduleRetry(after: nextRetryDelay())
        }
    }

    // MARK: Local changes

    /// Records local edits whose write happened but whose record didn't (the app stopped
    /// between them, #386): the session records written down as about to change
    /// (`SyncLocalState.intents`) that did change, at the time of the edit, and the route
    /// library's changes since it was written down (`RouteRepository.recoverInterruptedEdit`).
    /// An edit cut short before its write changed nothing and is only forgotten. Then
    /// commits the collected deletions of an incoming version cut short in the same way
    /// (`RouteRepository.recoverCollections`). Returns whether it recorded any.
    @discardableResult
    func recoverInterruptedEdits() -> Bool {
        let routes = storage.routes.lock.withLock {
            let recovered = storage.routes.recoverInterruptedEdit()
            let collected = storage.routes.recoverCollections(now: now())
            return recovered || collected
        }
        let voyages = storage.voyages?.recoverInterruptedEdits() ?? false
        guard store.exists, store.state.intents.keys.contains(where: { !$0.isVoyageLibrary }) else {
            return routes || voyages
        }
        let isRecording = self.isRecording
        let sessions = storage.lock.withLock {
            let local = storage.localSessions(isRecording: isRecording)
            return store.update { state in
                let byID = Dictionary(local.map { ($0.sessionId, $0) }, uniquingKeysWith: { first, _ in first })
                var recorded = false
                for (id, intent) in state.intents.sorted(by: { $0.key < $1.key }) where !id.isVoyageLibrary {
                    let at = intent.at.timeIntervalSince1970
                    guard let session = id.entity.flatMap({ byID[$0] }) else {
                        state.intents[id] = nil
                        continue
                    }
                    let entry = state.ledger.entry(for: id)
                    switch id.kind {
                    case .sessionRecording:
                        state.intents[id] = nil
                        // The recording isn't where the edit was to put it: it never happened.
                        if let deletes = intent.deletes, deletes != (session.deletedAt != nil) { continue }
                        // The edit happened, after a received version that still waits: the
                        // ledger, which doesn't have that one yet, may seem to agree with it.
                        let isAfterWaiting = intent.deletes != nil && state.ledger.pending[id] != nil
                        if let deletedAt = session.deletedAt {
                            // Deleted here: a tombstone at the deletion time, as `delete` records.
                            guard isAfterWaiting || (entry.map { !$0.isTombstone } ?? false) else { continue }
                            state.ledger.recordLocalChange(
                                to: id, isTombstone: true, now: deletedAt.timeIntervalSince1970)
                        } else {
                            // Back from Recently Deleted here, as `recordRecovery` records.
                            guard isAfterWaiting || entry?.isTombstone == true else { continue }
                            state.ledger.recordLocalChange(to: id, now: at)
                            state.startPull(session.sessionId)
                        }
                    case .sessionTrim, .sessionDetails:
                        // Kept while the body can't be read now, to compare once it can.
                        guard let body = try? storage.body(for: id) else { continue }
                        state.intents[id] = nil
                        // A trim or details saved in History: their new version, as it is, if
                        // the save happened.
                        guard session.deletedAt == nil, entry != nil || state.ledger.pending[id] != nil,
                            let before = intent.bodyBefore,
                            SyncEditIntent.digest(body) != before
                        else { continue }
                        state.ledger.recordLocalChange(to: id, now: at)
                    default:
                        state.intents[id] = nil
                        continue
                    }
                    state.pending.insert(id)
                    recorded = true
                }
                return recorded
            }
        }
        return routes || voyages || sessions
    }

    /// Stamps local sessions the ledger doesn't know: finished recordings in History (and
    /// their trims and details), and those in Recently Deleted as tombstones at their
    /// deletion time; and routes it doesn't know, with their waypoints
    /// (`RouteRepository.unstamped`). Returns whether it stamped any.
    ///
    /// A recording in History that the ledger knows as deleted came back from outside sync:
    /// the watch sent it again because it missed the phone's acknowledgment. Every local
    /// delete, recover and incoming version changes the ledger under the same lock as the
    /// files, so nothing else leaves the two apart. It goes back to Recently Deleted, deleted
    /// when it was deleted elsewhere, so this device agrees with the others; undo there
    /// brings it back everywhere.
    ///
    /// Only once this device has compared its library with what others hold: the zone's
    /// first fetch since starting over, or (with iCloud sync off) an exchange with a nearby
    /// device (`afterPeerExchange`), whose tombstones have been applied by then.
    ///
    /// A record with a received version still waiting to be written (`unapplied`) is left to
    /// that version: a crash may have come after its content was written here (#397), which
    /// is then another device's, not this one's.
    @discardableResult
    private func scanLibrary(afterPeerExchange: Bool = false) -> Bool {
        let recovered = recoverInterruptedEdits()
        let state = store.state
        guard state.hasFetchedZone || (afterPeerExchange && !state.isEnabled) else { return recovered }
        let isRecording = self.isRecording
        let now = now().timeIntervalSince1970
        var returned: [RecordingStore.Entry] = []
        let stamped = storage.lock.withLock {
            var sessions = storage.localSessions(isRecording: isRecording)
            let ledger = store.state.ledger
            let waiting = store.state.waitingRecords
            for (index, session) in sessions.enumerated() where session.deletedAt == nil {
                let id = SyncRecordID(.sessionRecording, session.sessionId)
                guard let entry = ledger.entry(for: id), entry.isTombstone, !waiting.contains(id) else { continue }
                let deletedAt = Date(timeIntervalSince1970: Double(entry.stamp.revision) / 1000)
                // If it can't move now, the next scan tries again.
                guard let moved = try? storage.returnToRecentlyDeleted(session.sessionId, deletedAt: deletedAt)
                else { continue }
                returned.append(moved)
                sessions[index].deletedAt = deletedAt
            }
            return store.update { state in
                var stamped = false
                func stamp(_ id: SyncRecordID, tombstone: Bool = false, at time: Double) {
                    guard state.ledger.entry(for: id) == nil, !waiting.contains(id) else { return }
                    state.ledger.recordLocalChange(to: id, isTombstone: tombstone, now: time)
                    state.pending.insert(id)
                    stamped = true
                }
                let deleted = sessions.compactMap { session in session.deletedAt.map { (session, $0) } }
                for (session, deletedAt) in deleted.sorted(by: { $0.1 < $1.1 }) {
                    stamp(.init(.sessionRecording, session.sessionId), tombstone: true, at: deletedAt.timeIntervalSince1970)
                }
                for session in sessions {
                    // A recording sync hasn't seen is stamped when it ended (less the clock
                    // drift SyncKit allows, as the recording device's clock may have been
                    // fast), not now: it may be one restored from a backup without the
                    // ledger, and a deletion of it elsewhere (always after it ended) must win
                    // over that stamp, as it does over any copy of it. A new recording still
                    // syncs: nothing elsewhere holds it.
                    if session.deletedAt == nil {
                        let id = SyncRecordID(.sessionRecording, session.sessionId)
                        if state.ledger.entry(for: id) == nil, !waiting.contains(id) {
                            let ended = min(session.endedAt?.timeIntervalSince1970 ?? now, now)
                            let revision = max(
                                0, Int64(max(0, ended * 1000).rounded(.down)) - SyncClock.maximumDrift)
                            // `commit` takes the stamp as it is, where a local change would
                            // move it past the clock (to now).
                            state.ledger.commit(
                                SyncStamp(revision: revision, device: state.ledger.device), isTombstone: false,
                                for: id, now: now)
                            if state.ledger.entry(for: id) == nil {
                                state.ledger.recordLocalChange(to: id, now: now)
                            }
                            state.pending.insert(id)
                            stamped = true
                        }
                    }
                    // A restored session's trim and details are decided by its pull.
                    guard !state.toPull.contains(session.sessionId) else { continue }
                    if session.hasTrim { stamp(.init(.sessionTrim, session.sessionId), at: now) }
                    if session.hasDetails { stamp(.init(.sessionDetails, session.sessionId), at: now) }
                }
                return stamped
            }
        }
        let stampedRoutes = storage.routes.lock.withLock {
            guard let routes = storage.routes.storeForScan() else { return false }
            return store.update { state in
                let changes = RouteRepository.unstamped(
                    in: routes, ledger: state.ledger, waiting: state.waitingRecords)
                guard state.ledger.recordLocalChanges(changes, now: now) != nil else { return false }
                state.pending.formUnion(changes.keys)
                return true
            }
        }
        let stampedVoyages =
            storage.voyages.map { voyages in
                voyages.lock.withLock {
                    guard let library = voyages.storeForScan() else { return false }
                    return store.update { state in
                        // Voyages whose own record has arrived are no longer waited for.
                        state.voyagesFromSync = state.voyagesFromSync.filter { id in
                            state.ledger.entry(for: SyncRecordID(.voyage, id)) == nil
                        }
                        let waiting = state.waitingRecords
                        let changes = VoyageRepository.unstamped(
                            in: library, ledger: state.ledger, fromSync: state.voyagesFromSync
                        ).filter { !waiting.contains($0.key) }
                        guard state.ledger.recordLocalChanges(changes, now: now) != nil else { return false }
                        state.pending.formUnion(changes.keys)
                        return true
                    }
                }
            } ?? false
        if !returned.isEmpty {
            onApplied(returned)
            publish()
        }
        return stamped || stampedRoutes || stampedVoyages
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
            if state.pending.isEmpty, state.unapplied.isEmpty, state.toPull.isEmpty { state.lastSynced = now() }
            state.problem = nil
        }
        publish()
    }

    // MARK: SyncTransportDelegate

    private enum Sealing {
        case sealed(SealedRecord)
        /// Nothing (newer) here to send under that name.
        case nothing
        /// It couldn't be read now: it stays pending and goes on a later pass.
        case unreadable
        /// A recording whose sealed length, from its files' sizes, is over the limit asked
        /// for: not read.
        case tooLarge
    }

    /// Seals the newest version this device holds of `id`, reading its body and the ledger's
    /// stamp together under the storage lock. Both transports send only what this returns.
    /// With `maximumEnvelopeLength`, a recording is measured from its files' sizes first,
    /// under the same lock, and one too large isn't read into memory at all.
    private func seal(
        _ id: SyncRecordID, with key: SyncKey, maximumEnvelopeLength: Int? = nil
    ) -> (Sealing, SyncStamp?) {
        storage.lock(for: id).withLock {
            let ledger = store.state.ledger
            guard let entry = ledger.entry(for: id) else { return (.nothing, nil) }
            // A newer version from another device is waiting to be written here: this one
            // is older, and must not replace it anywhere.
            if let waiting = ledger.pending[id], entry.stamp < waiting { return (.nothing, nil) }
            let body: SyncRecord.Body
            if entry.isTombstone {
                body = .tombstone
            } else {
                if let maximumEnvelopeLength, id.kind == .sessionRecording, let session = id.entity,
                    let length = try? storage.recordingBodyLength(for: session),
                    Envelope.sealedLength(id: id, stamp: entry.stamp, bodyLength: length) > maximumEnvelopeLength
                {
                    storage.discardSentCopy(for: session)
                    return (.tooLarge, entry.stamp)
                }
                do {
                    guard let data = try storage.body(for: id) else { return (.nothing, nil) }
                    body = .data(data)
                } catch {
                    return (.unreadable, nil)
                }
            }
            guard let sealed = try? Envelope.seal(SyncRecord(id: id, stamp: entry.stamp, body: body), with: key)
            else { return (.unreadable, nil) }
            return (.sealed(sealed), entry.stamp)
        }
    }

    func sealedRecord(named name: String) async -> SealedRecord? {
        guard phase == .running, let key, let id = names[name] else { return nil }
        let (sealing, stamp) = seal(id, with: key)
        switch sealing {
        case .sealed(let sealed):
            sealedStamps[name] = stamp
            return sealed
        case .nothing:
            // Nothing here to send under that name (the recording left History, say): it
            // isn't pending any more. The ledger keeps its stamp.
            store.update { _ = $0.pending.remove(id) }
            publish()
            return nil
        case .unreadable, .tooLarge:
            scheduleRetry(after: nextRetryDelay())
            return nil
        }
    }

    func received(_ records: [TransportRecord]) async {
        guard phase == .running, let key else { return }
        await finish(process(records, retrying: false, key: key, relay: false))
    }

    /// The key records travel under now: iCloud sync's when it runs, else nearby sync's.
    private var keyInUse: SyncKey? { phase == .running ? key : nearbyKeyInUse }

    /// Writes what couldn't be written before: versions whose write failed, or was cut short
    /// by a crash. Each is opened with whichever key held here it was sealed with, so another
    /// key taking over loses none. One no key here opens is dropped, as nothing more can come
    /// of it.
    ///
    /// Only once a key is in use, and on connecting to iCloud only after the fetch: a newer
    /// version there replaces the one waiting, which may no longer be what to apply first (a
    /// route version that drops a waypoint the newer one keeps). `startingOver`: right before
    /// `SyncLocalState.startOver`, which drops what waits; only what a crash cut short, whose
    /// content may be on disk already (#397). The transport is stopped then, so nothing is
    /// sent and nothing here suspends.
    private func retryWaiting(startingOver: Bool = false) async {
        let inUse = keyInUse
        guard inUse != nil || startingOver,
            store.state.unapplied.values.contains(where: { $0.wasCutShort || !startingOver })
        else { return }
        // Queueing what a batch changed can suspend: sync may be turned off or restarted by
        // the time it returns.
        func isStillOn() -> Bool {
            keyInUse == inUse && (store.state.isEnabled || store.state.nearbyEnabled)
        }
        guard isStillOn() else { return }
        // An edit the app stopped in was made after them.
        recoverInterruptedEdits()
        let held = try? keyStore.keys(preferring: inUse?.id)
        var keys = held ?? []
        if let inUse, !keys.contains(inUse) { keys.insert(inUse, at: 0) }
        for key in keys {
            for relay in [false, true] {
                guard isStillOn() else { return }
                let waiting = store.state.unapplied
                    .filter { $0.value.relay == relay && ($0.value.wasCutShort || !startingOver) }
                    .filter { $0.key == key.opaqueName(for: $0.value.id) }
                    .map { TransportRecord(name: $0.key, envelope: $0.value.envelope) }
                guard !waiting.isEmpty else { continue }
                await finish(process(waiting, retrying: true, key: key, relay: relay))
            }
        }
        // Not while the keychain can't be read: the key may be there.
        guard held != nil, inUse != nil, !startingOver, isStillOn() else { return }
        store.update { state in
            state.unapplied = state.unapplied.filter { name, waiting in
                keys.contains { $0.opaqueName(for: waiting.id) == name }
            }
        }
    }

    /// Fetches the trim and details of sessions that became live again here (`toPull`) from
    /// the zone, by name, and merges them as any received version: one this device dropped
    /// has no ledger entry, so the zone's applies; one it still holds merges by last writer,
    /// so a newer edit elsewhere wins and a newer one here is sent. A trim or details file
    /// here that the ledger doesn't know and the zone doesn't have is this device's own: it
    /// is stamped then, after what the pull brought. Kept until it succeeds.
    private func pullRestored() async {
        guard !pulling else { return }
        pulling = true
        defer { pulling = false }
        // Again while sessions were restored during a pull.
        while phase == .running, !removing, let key {
            let sessions = store.state.toPull
            guard !sessions.isEmpty else { return }
            var pulled: [String] = []
            for session in sessions.sorted(by: { $0.uuidString < $1.uuidString }) {
                for id in [SyncRecordID(.sessionTrim, session), SyncRecordID(.sessionDetails, session)] {
                    let name = key.opaqueName(for: id)
                    names[name] = id
                    pulled.append(name)
                }
            }
            let mine = attempt
            let records: [TransportRecord]
            do {
                records = try await transport.fetchRecords(named: pulled)
            } catch {
                // Sync was turned off, removed or restarted meanwhile: the answer is about a
                // connection (or a zone) that is gone.
                guard isCurrent(mine) else { return }
                if case SyncTransportError.zoneMissing = error { return await zoneWasRemoved() }
                // Kept in `toPull`: tried again with backoff, on refresh and on relaunch.
                return scheduleRetry(after: nextRetryDelay())
            }
            guard isCurrent(mine), phase == .running, !removing, self.key == key else { return }
            let batch = process(records, retrying: false, key: key, relay: false)
            completePulls(of: sessions)
            await finish(batch)
            await enqueuePending()
        }
    }

    /// Ends the pulls of `sessions`, once what the other side holds of them was merged: a
    /// trim or details file here that the ledger doesn't know (and the other side didn't
    /// have) is this device's own, stamped now and sent.
    private func completePulls(of sessions: Set<UUID>) {
        let time = now().timeIntervalSince1970
        storage.lock.withLock {
            store.update { state in
                for session in sessions {
                    state.endPull(session)
                    // Here, unknown to the ledger and not on the other side: this device's own.
                    for id in [SyncRecordID(.sessionTrim, session), SyncRecordID(.sessionDetails, session)]
                    where state.ledger.entry(for: id) == nil && state.ledger.pending[id] == nil
                        && storage.holdsContent(id)
                    {
                        state.ledger.recordLocalChange(to: id, now: time)
                        state.pending.insert(id)
                    }
                }
            }
        }
    }

    private struct Batch {
        var changed = false
        var deleted: [RecordingStore.Entry] = []
        var keepLocal: [String] = []
        var failed = false
        /// Merging recorded changes of this device's own, to send.
        var restamped = false
    }

    /// Opens, merges and applies received records. `retrying`: they were kept to apply later
    /// (`unapplied`), so they were counted and answered when they first came. `relay`: they
    /// came from a nearby device, so once written they are also sent to iCloud, for devices
    /// that sync only there.
    private func process(_ records: [TransportRecord], retrying: Bool, key: SyncKey, relay: Bool) -> Batch {
        var batch = Batch()
        var opened: [(name: String, waiting: SyncLocalState.WaitingRecord, record: SyncRecord)] = []
        for record in records {
            // Anything that isn't an authentic envelope under this key (another key's, a
            // damaged one, one under the wrong name) is skipped and counted, never applied.
            guard let open = try? Envelope.open(record.envelope, named: record.name, with: key) else {
                if retrying {
                    store.update(persist: false) { _ = $0.unapplied.removeValue(forKey: record.name) }
                } else {
                    skipped += 1
                }
                continue
            }
            if key == self.key { names[record.name] = open.id }
            opened.append(
                (record.name, .init(id: open.id, stamp: open.stamp, envelope: record.envelope, relay: relay), open))
        }
        // Recordings first, so a session's trim and details find it in the same batch.
        let ordered = opened.enumerated().sorted { a, b in
            let ra = a.element.record.id.kind == .sessionRecording
            let rb = b.element.record.id.kind == .sessionRecording
            return ra != rb ? ra : a.offset < b.offset
        }
        for (_, item) in ordered {
            switch merge(item.record, keptAs: item.waiting, name: item.name, retrying: retrying) {
            case .applied(let deleted, let restamped):
                batch.changed = true
                batch.deleted += deleted
                batch.restamped = batch.restamped || restamped
                forget(item.name, upTo: item.waiting.stamp)
            case .keepLocal:
                batch.keepLocal.append(item.name)
                forget(item.name, upTo: item.waiting.stamp)
            case .superseded:
                batch.restamped = true
                forget(item.name, upTo: item.waiting.stamp)
            case .failed:
                keep(item.waiting, named: item.name)
                batch.failed = true
            case .none:
                forget(item.name, upTo: item.waiting.stamp)
            }
            store.settleReceived(item.name)
        }
        return batch
    }

    private func finish(_ batch: Batch) async {
        store.flush()
        if batch.changed { onApplied(batch.deleted) }
        publish()
        // A write failed (storage full, say): try again later, as well as on the next pass.
        if batch.failed { scheduleRetry(after: nextRetryDelay()) }
        if !batch.keepLocal.isEmpty, phase == .running, let key {
            // This device holds a newer version than the zone: send it again. (A nearby
            // device asks for it by itself: this device's inventory shows it newer.)
            await transport.enqueue(batch.keepLocal.compactMap { name in names[name].map(key.opaqueName(for:)) })
        }
        if batch.restamped {
            // New versions of this device's own, which no inventory sent so far shows.
            onLocalChange()
            await enqueuePending()
        }
    }

    /// Keeps a received version to apply later, unless a newer one is kept already.
    private func keep(_ waiting: SyncLocalState.WaitingRecord, named name: String) {
        store.update(persist: false) { $0.keepUnapplied(waiting, named: name) }
    }

    /// Lets go of a kept version once one at least as new has been dealt with.
    private func forget(_ name: String, upTo stamp: SyncStamp) {
        store.update(persist: false) { state in
            if let kept = state.unapplied[name], kept.stamp <= stamp { state.unapplied[name] = nil }
        }
    }

    private enum MergeResult {
        case applied(deleted: [RecordingStore.Entry], restamped: Bool)
        case keepLocal
        /// Not written: this device's own version, stamped again, is newer now.
        case superseded
        /// The write failed: kept, and tried again.
        case failed
        case none
    }

    /// note → decide → apply → commit, under the record's storage lock. `waiting`: the version
    /// as it came, sealed, which is written down before anything of it is written here
    /// (`SyncStateStore.noteReceived`, #397): the commit is only saved with the batch.
    private func merge(
        _ record: SyncRecord, keptAs waiting: SyncLocalState.WaitingRecord, name: String, retrying: Bool
    ) -> MergeResult {
        let time = now().timeIntervalSince1970
        return storage.lock(for: record.id).withLock {
            // A trim or details of a session deleted here for good isn't written, kept or
            // even decided (that would keep its stamp, and so its ID, here): if the session
            // comes back, its pull fetches the zone's version.
            if record.id.kind == .sessionTrim || record.id.kind == .sessionDetails, let session = record.id.entity,
                recordingIsGone(session)
            {
                return .none
            }
            var isNoted = false
            let state = store.state
            if SyncLedger.decision(local: state.ledger.entry(for: record.id)?.stamp, incoming: record.stamp) == .apply {
                // A newer version is already waiting to be written here (one a crash cut
                // short may be written already): this one is out of date.
                if let kept = state.unapplied[name], kept.stamp > record.stamp { return .none }
                // Before the ledger notes its stamp, so that is never saved without it.
                isNoted = (try? store.noteReceived(waiting, named: name)) != nil
            }
            let decision = store.update(persist: false) { state in
                let decision = state.ledger.decide(incoming: record.stamp, for: record.id, now: time)
                // Not written down: kept in the same update that notes its stamp, as another
                // thread's change may save the state at any time.
                if decision == .apply, !isNoted { state.keepUnapplied(waiting, named: name) }
                return decision
            }
            switch decision {
            case .apply:
                guard let session = record.id.entity else { return .none }
                // Whatever happens below, this device's own version is older than one that
                // exists: it isn't to be sent. (Until this one is written, `sealedRecord`
                // refuses older versions too.)
                store.update(persist: false) { _ = $0.pending.remove(record.id) }
                // It couldn't be written down (a full disk, say): tried again later.
                guard isNoted else { return .failed }
                // A recording that brings back a session deleted here for good (or never
                // here): its trim and details are to be pulled.
                let restoresSession =
                    record.id.kind == .sessionRecording && !record.isTombstone
                    && store.state.ledger.entry(for: record.id)?.isTombstone == true
                let deletedEntry = record.isTombstone ? storage.historyFolder(for: session).map(RecordingStore.entry(in:)) : nil
                // A deletion of a session that is neither in History nor in Recently Deleted
                // here drops its trim and details (`SessionSyncStorage.apply`).
                let dropsMetadata =
                    record.isTombstone && record.id.kind == .sessionRecording && deletedEntry == nil
                    && storage.deletedEntry(for: session) == nil
                let outcome: SessionSyncStorage.Outcome
                do {
                    if dropsMetadata {
                        // Each forgotten right after its own removal, so a failed one keeps
                        // its file and its entry together (and the deletion is tried again).
                        try storage.dropMetadata(of: session) { id in
                            store.update(persist: false) { $0.forgetDropped(id) }
                        }
                    }
                    outcome = try storage.apply(record, ledger: store.state.ledger)
                } catch {
                    // Not written: not committed. The ledger keeps its stamp as pending, so a
                    // local change orders after it and older versions aren't sent over it.
                    return .failed
                }
                let change: SessionSyncStorage.Outcome.Change
                let restamp: [SyncRecordID: Bool]
                let collected: [SyncRecordID: SyncStamp]
                switch outcome {
                case .applied(let applied, let ids, let derived):
                    (change, restamp, collected) = (applied, ids, derived)
                case .skipped:
                    skipped += 1
                    return .none
                case .superseded:
                    // Kept, as a change made here after the incoming version (its stamp is
                    // still the ledger's pending one, so the new stamp orders after it).
                    store.update(persist: false) { state in
                        state.ledger.recordLocalChanges([record.id: false], now: time)
                        state.pending.insert(record.id)
                    }
                    return .superseded
                }
                store.update(persist: false) { state in
                    state.ledger.commit(record.stamp, isTombstone: record.isTombstone, for: record.id, now: time)
                    if state.ledger.recordLocalChanges(restamp, now: time) != nil {
                        state.pending.formUnion(restamp.keys)
                    }
                    // Deletions derived from what was removed (`SyncStamp.collecting`): as if
                    // received, and sent like this device's own.
                    for (id, stamp) in collected {
                        state.collecting[id] = nil
                        state.ledger.commit(stamp, isTombstone: true, for: id, now: time)
                        if state.ledger.entry(for: id)?.stamp == stamp { state.pending.insert(id) }
                    }
                    // Whatever the change here (added, back from Recently Deleted, or already
                    // written before a crash): pulls are idempotent.
                    if restoresSession { state.startPull(session) }
                    // From a nearby device: iCloud may not have it yet. If it does, the save
                    // meets the same version there and stops.
                    if waiting.relay { state.pending.insert(record.id) }
                }
                if change == .none, restamp.isEmpty, collected.isEmpty { return .none }
                return .applied(
                    deleted: change == .deleted ? deletedEntry.map { [$0] } ?? [] : [],
                    restamped: !restamp.isEmpty || !collected.isEmpty)
            case .keepLocal:
                // A kept version that is older than this device's: nothing to answer.
                if retrying { return .none }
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

    /// The ledger holds a tombstone for the session's recording and nothing of it is left
    /// here, so a trim or details for it would be a file nothing points to. Call under the
    /// storage lock.
    private func recordingIsGone(_ session: UUID) -> Bool {
        store.state.ledger.entry(for: SyncRecordID(.sessionRecording, session))?.isTombstone == true
            && storage.historyFolder(for: session) == nil && storage.deletedEntry(for: session) == nil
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
        // The sync state couldn't be saved, so neither was the transport's: say so, and try
        // again (a relaunch before then fetches the same changes again).
        if !store.saveEngineState(state) {
            publish()
            scheduleRetry(after: nextRetryDelay())
        }
    }

    func activity(_ activity: SyncActivity) async {
        self.activity = activity
        switch activity {
        case .fetched:
            // A fetch (also one after a push) may have brought back a session: pull it.
            await pullRestored()
            markSyncedIfDone()
        case .sent: markSyncedIfDone()
        case .fetching, .sending: publish()
        }
    }

    // MARK: Nearby peers

    /// What pairing with a key would change here (the joining device shows it before the
    /// person confirms).
    struct PairingImpact: Equatable, Sendable {
        /// This device syncs with another key now: confirming moves it to this one.
        var replacesKey = false
        /// iCloud sync is on here with another key: confirming turns it off on this device.
        var turnsOffICloud = false
    }

    /// The key nearby connections use, ready to listen and connect with, or nil when there
    /// is none to use yet. Whenever iCloud sync runs, its key. Otherwise the key nearby sync
    /// last used (or iCloud sync, when it synced before), if the keychain holds it; with no
    /// such key, the newest in the keychain (one the iCloud Keychain brought); with none at
    /// all and iCloud sync off, a new key, stored in the keychain like iCloud sync's first
    /// key. With iCloud sync on and no key yet, iCloud sync decides it (`begin`).
    func activateNearby() -> SyncKey? {
        guard store.state.nearbyEnabled else { return nil }
        let chosen: SyncKey?
        if phase == .running, let key {
            chosen = key
        } else {
            let state = store.state
            let pinned = state.nearbyKey ?? state.pinnedKey
            let keys = (try? keyStore.keys(preferring: pinned)) ?? []
            if let pinned {
                // Gone from the keychain: wait for it (or for pairing) rather than make another.
                chosen = keys.first { $0.id == pinned }
            } else if let newest = keys.first {
                chosen = newest
            } else if !state.isEnabled {
                let new = SyncKey.generate()
                chosen = (try? keyStore.save(new)).map { new }
            } else {
                chosen = nil
            }
        }
        guard let chosen else {
            nearbyKeyInUse = nil
            return nil
        }
        if store.state.nearbyKey != chosen.id { store.update { $0.nearbyKey = chosen.id } }
        if nearbyKeyInUse != chosen { peerNames = [:] }
        nearbyKeyInUse = chosen
        return chosen
    }

    /// Nearby sync stopped: nothing more from nearby devices is taken in.
    func deactivateNearby() {
        nearbyKeyInUse = nil
        peerNames = [:]
    }

    func setNearbyEnabled(_ enabled: Bool) {
        store.update { $0.nearbyEnabled = enabled }
        if !enabled { deactivateNearby() }
    }

    /// What adopting `key` from a pairing would change here.
    func pairingImpact(of key: SyncKey) -> PairingImpact {
        let state = store.state
        let iCloudKey = phase == .running ? self.key?.id : state.pinnedKey
        let current = nearbyKeyInUse?.id ?? state.nearbyKey ?? iCloudKey
        return PairingImpact(
            replacesKey: current.map { $0 != key.id } ?? false,
            turnsOffICloud: state.isEnabled && (iCloudKey.map { $0 != key.id } ?? false))
    }

    /// The person confirmed the fingerprint of a key received by pairing (already in the
    /// keychain): nearby sync uses it from now on, and turns on. iCloud sync on another key
    /// turns off here; iCloud sync still waiting for its first key tries again (the
    /// keychain now holds this one).
    func adoptPairedKey(_ key: SyncKey) async {
        let impact = pairingImpact(of: key)
        if impact.turnsOffICloud { await turnOff() }
        store.update { state in
            state.nearbyKey = key.id
            state.nearbyEnabled = true
        }
        if nearbyKeyInUse != key {
            nearbyKeyInUse = nil
            peerNames = [:]
        }
        onNearbyKeyChange()
        if store.state.isEnabled, phase != .running { await connect() }
    }

    /// Whether nearby sync runs with `key` now: anything from a connection under another key
    /// (an older one, before a change) is ignored.
    private func nearbyIsCurrent(_ key: SyncKey) -> Bool {
        store.state.nearbyEnabled && nearbyKeyInUse == key
    }

    /// The newest version of every record this device holds, by opaque name under `key`, for
    /// a nearby device to compare with its own: tombstones included. Nil when nearby sync no
    /// longer runs with `key`.
    func nearbyInventory(key: SyncKey) -> [String: SyncStamp]? {
        guard nearbyIsCurrent(key) else { return nil }
        var inventory: [String: SyncStamp] = [:]
        for (id, entry) in store.state.ledger.entries {
            let name = key.opaqueName(for: id)
            peerNames[name] = id
            if tooLargeForNearby[id] == entry.stamp { continue }
            inventory[name] = entry.stamp
        }
        return inventory
    }

    /// The names of restored sessions' trims and details, which a nearby exchange asks for
    /// whatever the other side listed (as `pullRestored` fetches them from the zone), each
    /// with its session's pull generation: only an answer to a request sent during that pull
    /// ends it.
    func nearbyPulls(key: SyncKey) -> [String: Int] {
        guard nearbyIsCurrent(key) else { return [:] }
        // A pull from a state written before generations.
        if store.state.toPull.contains(where: { store.state.pullGenerations[$0] == nil }) {
            store.update { state in for session in state.toPull { state.startPull(session) } }
        }
        let state = store.state
        var names: [String: Int] = [:]
        for session in state.toPull {
            guard let generation = state.pullGenerations[session] else { continue }
            for id in [SyncRecordID(.sessionTrim, session), SyncRecordID(.sessionDetails, session)] {
                let name = key.opaqueName(for: id)
                peerNames[name] = id
                names[name] = generation
            }
        }
        return names
    }

    /// The names a nearby device asked for, recordings first, so a session's trim and details
    /// find it when they arrive.
    func orderForPeer(_ requested: [String], key: SyncKey) -> [String] {
        guard nearbyIsCurrent(key) else { return [] }
        if requested.contains(where: { peerNames[$0] == nil }) { _ = nearbyInventory(key: key) }
        let recordings = requested.filter { peerNames[$0]?.kind == .sessionRecording }
        return recordings + requested.filter { peerNames[$0]?.kind != .sessionRecording }
    }

    /// The record a nearby device asked for, sealed exactly as for iCloud; nil when there is
    /// nothing (newer) to send under that name or it can't be read now (the device asks
    /// again on a later exchange), or when it is too large for a frame (then this version is
    /// left out of later inventories).
    func sealForPeer(named name: String, key: SyncKey) -> SealedRecord? {
        guard nearbyIsCurrent(key), let id = peerNames[name] else { return nil }
        // A recording's sealed length follows from its files' sizes (or its converted copy's,
        // #371), measured under the same lock as sealing: one too large isn't read into
        // memory at all. (The check after sealing stays, for files that grew.)
        let (sealing, stamp) = seal(id, with: key, maximumEnvelopeLength: NearbyWire.maximumEnvelopeLength)
        if case .tooLarge = sealing, let stamp {
            tooLargeForNearby[id] = stamp
            return nil
        }
        guard case .sealed(let sealed) = sealing else { return nil }
        guard sealed.envelope.count <= NearbyWire.maximumEnvelopeLength else {
            tooLargeForNearby[id] = stamp
            return nil
        }
        return sealed
    }

    /// A nearby connection under `key` is open: write versions that failed to write before.
    func peerConnected(key: SyncKey) async {
        guard nearbyIsCurrent(key) else { return }
        // Before anything the nearby device sends lands on top of an edit the app stopped in.
        recoverInterruptedEdits()
        await retryWaiting()
    }

    /// Records a nearby device sent: opened, merged and applied as iCloud's are, then sent on
    /// to iCloud when it runs here.
    func receivedFromPeer(_ records: [TransportRecord], key: SyncKey) async {
        guard nearbyIsCurrent(key), !records.isEmpty else { return }
        await finish(process(records, retrying: false, key: key, relay: true))
        if phase == .running { await enqueuePending() }
    }

    /// An exchange with a nearby device under `key` finished: everything this device asked
    /// for was answered and merged. With iCloud sync off, the answer for a restored session's
    /// trim and details ends its pull, as the zone's does, if both were asked for during this
    /// pull (`answered`: name → the pull generation it was asked for in); then the library is
    /// compared with the ledger.
    func peerExchangeFinished(key: SyncKey, answered: [String: Int]) async {
        guard nearbyIsCurrent(key) else { return }
        let state = store.state
        if !state.isEnabled, !state.toPull.isEmpty {
            let done = state.toPull.filter { session in
                guard let generation = state.pullGenerations[session] else { return false }
                return [SyncRecordID(.sessionTrim, session), SyncRecordID(.sessionDetails, session)]
                    .allSatisfy { answered[key.opaqueName(for: $0)] == generation }
            }
            if !done.isEmpty { completePulls(of: done) }
        }
        scanLibrary(afterPeerExchange: true)
        store.update { $0.nearbyLastSynced = now() }
        if phase == .running { await enqueuePending() }
        publish()
    }

    var nearbyLastSynced: Date? { store.exists ? store.state.nearbyLastSynced : nil }

    /// The library changed (a recording from the watch, say). With nearby sync running and
    /// an exchange done before, stamps what the ledger doesn't know yet, so nearby devices
    /// can be told. Returns whether nearby sync runs.
    func nearbyLibraryChanged() -> Bool {
        guard let key = nearbyKeyInUse, nearbyIsCurrent(key) else { return false }
        if store.state.nearbyLastSynced != nil { scanLibrary(afterPeerExchange: true) }
        return true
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
            } else if store.lastWriteFailed {
                snapshot.status = .problem(.other)
            } else if !state.pending.isEmpty || !state.unapplied.isEmpty || !state.toPull.isEmpty || activity == .fetching {
                snapshot.status = .syncing(remaining: state.pending.count + state.unapplied.count)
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
