import Foundation
import SyncKit

@testable import MadeGood

/// An in-memory stand-in for the CloudKit private database's sync zone, shared by the
/// simulated devices of a test. It behaves as CloudKit does where sync depends on it: a save
/// carries the change tag the device last saw and conflicts when the zone has moved on; a
/// new record (the key check) is created only if absent; deleting the zone tells every device
/// that had synced it.
actor FakeCloud {
    struct Stored {
        var envelope: Data
        var tag: Int
        var sequence: Int
    }

    enum SaveResult {
        case saved(tag: Int)
        case conflict(TransportRecord, tag: Int)
        case zoneMissing
        case quotaExceeded
    }

    struct Changes {
        var records: [(TransportRecord, tag: Int)]
        var keyCheck: Data?
        var token: Int
        var generation: Int
        var zoneRemoved: Bool
    }

    private(set) var zoneExists = false
    /// Increases each time the zone is created, so a device can tell it was deleted since.
    private(set) var generation = 0
    private(set) var keyCheck: Data?
    private(set) var records: [String: Stored] = [:]
    private var sequence = 0
    private var nextTag = 0
    var quotaExceeded = false
    /// How many key-check creations to hold until all of them have arrived, so a test can
    /// make two devices race for the check.
    private var keyCheckBarrier = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func setQuotaExceeded(_ value: Bool) { quotaExceeded = value }

    func holdKeyCheckCreations(until count: Int) { keyCheckBarrier = count }

    func lookup() -> KeyCheckLookup {
        guard zoneExists else { return .zoneMissing }
        return keyCheck.map(KeyCheckLookup.found) ?? .absent
    }

    func createZone() {
        guard !zoneExists else { return }
        zoneExists = true
        generation += 1
    }

    func createKeyCheck(_ check: Data) async throws -> Data? {
        if keyCheckBarrier > 0 {
            await withCheckedContinuation { continuation in
                waiting.append(continuation)
                if waiting.count >= keyCheckBarrier {
                    keyCheckBarrier = 0
                    waiting.forEach { $0.resume() }
                    waiting = []
                }
            }
        }
        guard zoneExists else { throw SyncTransportError.zoneMissing }
        if let keyCheck { return keyCheck }
        keyCheck = check
        sequence += 1
        return nil
    }

    func save(name: String, envelope: Data, seenTag: Int?) -> SaveResult {
        guard zoneExists else { return .zoneMissing }
        if quotaExceeded { return .quotaExceeded }
        if let current = records[name], current.tag != seenTag {
            return .conflict(TransportRecord(name: name, envelope: current.envelope), tag: current.tag)
        }
        nextTag += 1
        sequence += 1
        records[name] = Stored(envelope: envelope, tag: nextTag, sequence: sequence)
        return .saved(tag: nextTag)
    }

    /// Replaces a record as a misbehaving server (or an attacker with access to it) could:
    /// for replay and damaged-record tests.
    func inject(name: String, envelope: Data) {
        nextTag += 1
        sequence += 1
        records[name] = Stored(envelope: envelope, tag: nextTag, sequence: sequence)
    }

    func changes(since token: Int, generation seen: Int?) -> Changes {
        if let seen, !zoneExists || seen != generation {
            return Changes(records: [], keyCheck: nil, token: 0, generation: generation, zoneRemoved: true)
        }
        let changed = records.filter { $0.value.sequence > token }.sorted { $0.value.sequence < $1.value.sequence }
        return Changes(
            records: changed.map { (TransportRecord(name: $0.key, envelope: $0.value.envelope), $0.value.tag) },
            keyCheck: keyCheck, token: sequence, generation: generation, zoneRemoved: false)
    }

    func fetch(_ names: [String]) throws -> [(TransportRecord, tag: Int)] {
        guard zoneExists else { throw SyncTransportError.zoneMissing }
        return names.compactMap { name in
            records[name].map { (TransportRecord(name: name, envelope: $0.envelope), $0.tag) }
        }
    }

    func deleteZone() {
        zoneExists = false
        keyCheck = nil
        records = [:]
    }

    /// Every byte the zone holds: names, envelopes and the key check.
    func storedBytes() -> [Data] {
        records.flatMap { [Data($0.key.utf8), $0.value.envelope] } + (keyCheck.map { [$0] } ?? [])
    }
}

/// One device's connection to a `FakeCloud`, shaped like CKSyncEngine: queued names are
/// sealed when sent, fetched records are handed to the delegate, and its state (change
/// token, zone generation and change tags) is reported for the coordinator to keep.
actor FakeTransport: SyncTransport {
    let cloud: FakeCloud
    var accountAvailable = true
    private var delegate: (any SyncTransportDelegate)?
    private var queue: [String] = []
    private var token = 0
    private var generation: Int?
    private var tags: [String: Int] = [:]
    private var seenKeyCheck: Data?
    private(set) var started = false
    /// Hands fetched records to the delegate this many at a time, as CKSyncEngine may split a
    /// fetch into pages; nil for all at once.
    private var pageSize: Int?
    private var holdNextLookup = false
    private var heldLookup: CheckedContinuation<Void, Never>?
    private var lookupHeldWaiters: [CheckedContinuation<Void, Never>] = []
    private var holdNextCreation = false
    private var heldCreation: CheckedContinuation<Void, Never>?
    private var creationHeldWaiters: [CheckedContinuation<Void, Never>] = []
    private var holdNextDeletion = false
    private var heldDeletion: CheckedContinuation<Void, Never>?
    private var deletionHeldWaiters: [CheckedContinuation<Void, Never>] = []
    private var holdNextPullFetch = false
    private var heldPull: CheckedContinuation<SyncTransportError?, Never>?
    private var pullHeldWaiters: [CheckedContinuation<Void, Never>] = []
    private var holdNextSave = false
    private var heldSave: CheckedContinuation<Void, Never>?
    private var saveHeldWaiters: [CheckedContinuation<Void, Never>] = []
    private var holdNextQueueing = false
    private var heldQueueing: CheckedContinuation<Void, Never>?
    private var queueingHeldWaiters: [CheckedContinuation<Void, Never>] = []
    /// Zone creations this device asked for.
    private(set) var zoneCreations = 0
    private var lastReported: Data?

    init(cloud: FakeCloud) {
        self.cloud = cloud
    }

    func setAccountAvailable(_ value: Bool) { accountAvailable = value }

    func setPageSize(_ value: Int?) { pageSize = value }

    /// Forgets every change tag, as a device that lost its saved CloudKit system fields
    /// (a crash before they were written): its next saves conflict.
    func forgetChangeTags() { tags = [:] }

    /// Holds the next key-check lookup before it reads the zone, until `releaseLookup`, so
    /// a test can act while a device is in the middle of turning sync on.
    func holdNextKeyCheckLookup() { holdNextLookup = true }

    /// Returns once a lookup is being held.
    func waitUntilLookupHeld() async {
        if heldLookup != nil { return }
        await withCheckedContinuation { lookupHeldWaiters.append($0) }
    }

    func releaseLookup() {
        heldLookup?.resume()
        heldLookup = nil
    }

    /// Holds the next zone creation after it was sent and before it reaches the zone, until
    /// `releaseZoneCreation`: a request in flight that lands later.
    func holdNextZoneCreation() { holdNextCreation = true }

    func waitUntilZoneCreationHeld() async {
        if heldCreation != nil { return }
        await withCheckedContinuation { creationHeldWaiters.append($0) }
    }

    func releaseZoneCreation() {
        heldCreation?.resume()
        heldCreation = nil
    }

    /// Holds the next zone deletion after the zone is deleted and before the answer comes
    /// back, until `releaseZoneDeletion`.
    func holdNextZoneDeletion() { holdNextDeletion = true }

    func waitUntilZoneDeletionHeld() async {
        if heldDeletion != nil { return }
        await withCheckedContinuation { deletionHeldWaiters.append($0) }
    }

    func releaseZoneDeletion() {
        heldDeletion?.resume()
        heldDeletion = nil
    }

    /// Holds the next direct record fetch (a pull) before it reads the zone, until
    /// `releasePull`, which can make it fail instead.
    func holdNextPull() { holdNextPullFetch = true }

    func waitUntilPullHeld() async {
        if heldPull != nil { return }
        await withCheckedContinuation { pullHeldWaiters.append($0) }
    }

    func releasePull(failing error: SyncTransportError? = nil) {
        heldPull?.resume(returning: error)
        heldPull = nil
    }

    /// Holds the next save after its record was sealed and before it reaches the zone, until
    /// `releaseSave`: a send in flight.
    func holdNextSaveAfterSealing() { holdNextSave = true }

    func waitUntilSaveHeld() async {
        if heldSave != nil { return }
        await withCheckedContinuation { saveHeldWaiters.append($0) }
    }

    func releaseSave() {
        heldSave?.resume()
        heldSave = nil
    }

    /// Holds the next `enqueue` of any record until `releaseEnqueue`.
    func holdNextEnqueue() { holdNextQueueing = true }

    func waitUntilEnqueueHeld() async {
        if heldQueueing != nil { return }
        await withCheckedContinuation { queueingHeldWaiters.append($0) }
    }

    func releaseEnqueue() {
        heldQueueing?.resume()
        heldQueueing = nil
    }

    private struct State: Codable {
        var token: Int
        var generation: Int?
        var tags: [String: Int]
    }

    func accountIsAvailable() async throws -> Bool { accountAvailable }

    func keyCheck() async throws -> KeyCheckLookup {
        if holdNextLookup {
            holdNextLookup = false
            await withCheckedContinuation { continuation in
                heldLookup = continuation
                lookupHeldWaiters.forEach { $0.resume() }
                lookupHeldWaiters = []
            }
        }
        return await cloud.lookup()
    }

    func createZone() async throws {
        zoneCreations += 1
        if holdNextCreation {
            holdNextCreation = false
            await withCheckedContinuation { continuation in
                heldCreation = continuation
                creationHeldWaiters.forEach { $0.resume() }
                creationHeldWaiters = []
            }
        }
        await cloud.createZone()
    }

    func createKeyCheck(_ check: Data) async throws -> Data? { try await cloud.createKeyCheck(check) }

    func start(delegate: any SyncTransportDelegate, state: Data?) async {
        self.delegate = delegate
        if let state, let decoded = try? JSONDecoder().decode(State.self, from: state) {
            token = decoded.token
            generation = decoded.generation
            tags = decoded.tags
        } else {
            token = 0
            generation = nil
            tags = [:]
        }
        seenKeyCheck = nil
        started = true
    }

    func enqueue(_ names: [String]) async {
        if holdNextQueueing {
            holdNextQueueing = false
            await withCheckedContinuation { continuation in
                heldQueueing = continuation
                queueingHeldWaiters.forEach { $0.resume() }
                queueingHeldWaiters = []
            }
        }
        for name in names where !queue.contains(name) { queue.append(name) }
    }

    func fetchChanges() async throws {
        guard started, let delegate else { return }
        await delegate.activity(.fetching)
        let changes = await cloud.changes(since: token, generation: generation)
        if changes.zoneRemoved {
            await delegate.zoneWasRemoved()
            return
        }
        token = changes.token
        generation = changes.generation
        if let seenKeyCheck, changes.keyCheck != seenKeyCheck {
            await delegate.keyCheckChanged(changes.keyCheck)
        }
        seenKeyCheck = changes.keyCheck
        for (record, tag) in changes.records { tags[record.name] = tag }
        let records = changes.records.map(\.0)
        let size = max(1, pageSize ?? records.count)
        for start in stride(from: 0, to: records.count, by: size) {
            await delegate.received(Array(records[start..<min(start + size, records.count)]))
        }
        await reportState()
        await delegate.activity(.fetched)
    }

    func sendChanges() async throws {
        guard started, let delegate else { return }
        await delegate.activity(.sending)
        let batch = queue
        queue = []
        var saved: [String] = []
        var conflicts: [TransportRecord] = []
        var failures: [SyncTransportError: [String]] = [:]
        for name in batch {
            guard let sealed = await delegate.sealedRecord(named: name) else { continue }
            precondition(sealed.name == name)
            if holdNextSave {
                holdNextSave = false
                await withCheckedContinuation { continuation in
                    heldSave = continuation
                    saveHeldWaiters.forEach { $0.resume() }
                    saveHeldWaiters = []
                }
            }
            switch await cloud.save(name: name, envelope: sealed.envelope, seenTag: tags[name]) {
            case .saved(let tag):
                tags[name] = tag
                saved.append(name)
            case .conflict(let record, let tag):
                tags[name] = tag
                conflicts.append(record)
            case .zoneMissing:
                failures[.zoneMissing, default: []].append(name)
            case .quotaExceeded:
                failures[.quotaExceeded, default: []].append(name)
            }
        }
        if !saved.isEmpty { await delegate.sent(saved) }
        if !conflicts.isEmpty { await delegate.received(conflicts) }
        for (error, names) in failures { await delegate.failedToSend(names, error) }
        await reportState()
        await delegate.activity(.sent)
    }

    func fetchRecords(named names: [String]) async throws -> [TransportRecord] {
        if holdNextPullFetch {
            holdNextPullFetch = false
            let failure = await withCheckedContinuation { continuation in
                heldPull = continuation
                pullHeldWaiters.forEach { $0.resume() }
                pullHeldWaiters = []
            }
            if let failure { throw failure }
        }
        if failPulls { throw SyncTransportError.network }
        pulls += 1
        // As CloudKitTransport: the change tags aren't kept, so a stale save conflicts.
        return try await cloud.fetch(names).map(\.0)
    }

    /// Fails direct record fetches (offline), for tests of pulls that must wait.
    var failPulls = false
    private(set) var pulls = 0
    func setFailPulls(_ value: Bool) { failPulls = value }

    func stop() async {
        started = false
        delegate = nil
        queue = []
    }

    func deleteZone() async throws {
        await cloud.deleteZone()
        if holdNextDeletion {
            holdNextDeletion = false
            await withCheckedContinuation { continuation in
                heldDeletion = continuation
                deletionHeldWaiters.forEach { $0.resume() }
                deletionHeldWaiters = []
            }
        }
    }

    var queued: [String] { queue }

    /// Reports the state when it changed, as CKSyncEngine sends a state update.
    private func reportState() async {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let state = try? encoder.encode(State(token: token, generation: generation, tags: tags))
        guard state != lastReported else { return }
        lastReported = state
        await delegate?.transportStateChanged(state)
    }
}
