import Foundation
import SyncKit

/// What an exchange with a nearby device needs from this device's sync: `SessionSync`, so
/// records from a nearby device go through the same sealing, merge and apply code as
/// iCloud's (docs/device-sync.md, Nearby).
protocol NearbyPeer: AnyObject, Sendable {
    func nearbyInventory(key: SyncKey) async -> [String: SyncStamp]?
    func orderForPeer(_ requested: [String], key: SyncKey) async -> [String]
    func sealForPeer(named name: String, key: SyncKey) async -> SealedRecord?
    func peerConnected(key: SyncKey) async
    func receivedFromPeer(_ records: [TransportRecord], key: SyncKey) async
    /// The names of records this device must ask for whatever the other side listed (the
    /// trims and details of restored sessions it is pulling), each with its pull's generation.
    func nearbyPulls(key: SyncKey) async -> [String: Int]
    /// A round ended: everything asked for was answered. `answered`: the pull names the other
    /// side answered in it (a record or absent), with the generation they were asked for in.
    func peerExchangeFinished(key: SyncKey, answered: [String: Int]) async
}

extension SessionSync: NearbyPeer {}

/// The nearby sync protocol over one connection (docs/formats.md, "Nearby sync v1"). Both
/// sides run the same steps: a hello, then each lists the newest version of every record it
/// holds (its inventory); each asks for the records where the other is newer, or that it
/// doesn't have, and gets them as sealed envelopes; once its requests are answered it ends
/// the round (`peerExchangeFinished`) and lists what changed here since (a scan, a local
/// edit) that the other doesn't hold yet. A record body only travels when asked for, so
/// nothing the other side already holds is sent.
///
/// The receiving loop never waits for its own sends (a sender task drains an outbox), so
/// two devices sending large records to each other at once can't block each other. Any
/// frame that breaks the format, comes when it shouldn't, or exceeds the limits closes the
/// connection; so does `idleTimeout` without a byte either way while nothing runs here.
actor NearbyExchange {
    struct Counts: Equatable, Sendable {
        var recordsSent = 0
        var recordsReceived = 0
        var absent = 0
        var rounds = 0
    }

    nonisolated let channel: any NearbyChannel
    nonisolated let key: SyncKey
    private let peer: any NearbyPeer
    private let idleTimeout: Duration
    /// The most names of the other side's records this side keeps track of; more closes
    /// the connection.
    private let maximumPeerNames: Int
    private(set) var counts = Counts()
    /// Called after each finished round, on whatever executor.
    private let onRound: @Sendable () -> Void

    /// What the other device holds, as far as this one knows: from its inventory and what
    /// it was sent.
    private var peerHolds: [String: SyncStamp] = [:]
    /// How many of those names came from the other side's inventories (the rest are this
    /// side's own, sent to it): the part bounded by `maximumPeerNames`.
    private var learnedFromPeer = 0
    /// What this side listed, so a version is listed once per connection.
    private var listed: [String: SyncStamp] = [:]
    private var incomingInventory: [NearbyItem] = []
    private var incomingRequest: [String] = []
    /// Requests sent and not yet answered with `served`, and the names they asked for.
    private var unanswered = 0
    private var asked: Set<String> = []
    /// Pull names asked for and not answered yet, and those the other side answered (a
    /// record or absent) in this round, with the pull generation they were asked for in. Only
    /// these end a pull: an answer to a request sent before the session came back doesn't.
    private var pullAsked: [String: Int] = [:]
    private var pullAnswered: [String: Int] = [:]
    private var batch: [TransportRecord] = []
    private var batchBytes = 0
    private var toServe: [[String]] = []
    private var serving: Task<Void, Never>?
    private var outbox: [NearbyFrame] = []
    private var outboxBytes = 0
    private var senderWaiting: CheckedContinuation<NearbyFrame?, Never>?
    private var roomWaiters: [CheckedContinuation<Void, Never>] = []
    private var localWork = 0
    private var lastLocalWork = Date()
    private var closed = false
    private var finishedOnce = false
    private var finishWaiters: [CheckedContinuation<Void, Never>] = []

    /// Records applied in one go, and their bytes.
    static let batchCount = 16
    static let batchBytesLimit = 32 << 20
    /// Bytes queued to send before serving waits.
    static let outboxLimit = 32 << 20

    init(
        channel: any NearbyChannel, key: SyncKey, peer: any NearbyPeer, idleTimeout: Duration = .seconds(60),
        maximumPeerNames: Int = NearbyWire.maximumItems, onRound: @escaping @Sendable () -> Void = {}
    ) {
        self.channel = channel
        self.key = key
        self.peer = peer
        self.idleTimeout = idleTimeout
        self.maximumPeerNames = maximumPeerNames
        self.onRound = onRound
    }

    /// Runs the exchange until the connection closes (idle, by the other side, or on a
    /// protocol error). Returns the error that closed it, if any.
    @discardableResult
    func run() async -> NearbyProtocolError? {
        let sender = Task { await self.sendLoop() }
        let watchdog = Task { await self.watch() }
        defer {
            sender.cancel()
            watchdog.cancel()
            serving?.cancel()
        }
        do {
            enqueue(.hello(version: NearbyWire.version))
            guard case .hello(let version) = try await channel.receive() else { throw NearbyProtocolError.unexpected }
            guard version == NearbyWire.version else { throw NearbyProtocolError.unsupportedVersion }
            await working { await peer.peerConnected(key: key) }
            try await list(everything: true)
            while !closed {
                let frame = try await channel.receive()
                try await handle(frame)
            }
            return nil
        } catch {
            close()
            return error as? NearbyProtocolError ?? .closed
        }
    }

    /// Something changed here (a local edit, a recording from the watch): list it.
    func localChange() async {
        guard !closed, finishedOnce else { return }
        try? await list(everything: false)
    }

    /// Returns once the first round finished (or the connection closed).
    func waitForFirstRound() async {
        if finishedOnce || closed { return }
        await withCheckedContinuation { finishWaiters.append($0) }
    }

    var isClosed: Bool { closed }

    func close() {
        guard !closed else { return }
        closed = true
        channel.close()
        senderWaiting?.resume(returning: nil)
        senderWaiting = nil
        roomWaiters.forEach { $0.resume() }
        roomWaiters = []
        finishWaiters.forEach { $0.resume() }
        finishWaiters = []
    }

    // MARK: Receiving

    private func handle(_ frame: NearbyFrame) async throws {
        switch frame {
        case .inventory(let items, let final):
            guard incomingInventory.count + items.count <= NearbyWire.maximumItems else {
                throw NearbyProtocolError.oversized
            }
            incomingInventory += items
            if final { try await inventoryReceived() }
        case .request(let names, let final):
            guard incomingRequest.count + names.count <= NearbyWire.maximumItems,
                toServe.reduce(0, { $0 + $1.count }) + incomingRequest.count + names.count <= NearbyWire.maximumItems
            else { throw NearbyProtocolError.oversized }
            incomingRequest += names
            if final {
                toServe.append(incomingRequest)
                incomingRequest = []
                if serving == nil { serving = Task { await self.serve() } }
            }
        case .record(let name, let envelope):
            guard asked.remove(name) != nil else { throw NearbyProtocolError.unexpected }
            if let generation = pullAsked.removeValue(forKey: name) { pullAnswered[name] = generation }
            batch.append(TransportRecord(name: name, envelope: envelope))
            batchBytes += envelope.count
            counts.recordsReceived += 1
            if batch.count >= Self.batchCount || batchBytes >= Self.batchBytesLimit { await applyBatch() }
        case .absent(let name):
            guard asked.remove(name) != nil else { throw NearbyProtocolError.unexpected }
            if let generation = pullAsked.removeValue(forKey: name) { pullAnswered[name] = generation }
            counts.absent += 1
        case .served:
            guard unanswered > 0 else { throw NearbyProtocolError.unexpected }
            unanswered -= 1
            await applyBatch()
            if unanswered == 0 {
                // Anything not answered is treated as absent: asked for again next time.
                asked = []
                try await finishRound()
            }
        case .hello, .pairingRequest, .pairingKey:
            throw NearbyProtocolError.unexpected
        }
    }

    /// The other side's inventory is complete: ask for what it holds newer.
    private func inventoryReceived() async throws {
        let items = incomingInventory
        incomingInventory = []
        // What the other side holds is kept for the connection: bounded, as one inventory is.
        let added = Set(items.lazy.map(\.name).filter { self.peerHolds[$0] == nil }).count
        guard learnedFromPeer + added <= maximumPeerNames else { throw NearbyProtocolError.oversized }
        learnedFromPeer += added
        for item in items where peerHolds[item.name].map({ $0 < item.stamp }) ?? true {
            peerHolds[item.name] = item.stamp
        }
        guard let mine = await working({ await peer.nearbyInventory(key: key) }) else {
            throw NearbyProtocolError.closed
        }
        var wanted: [String] = []
        var seen = Set<String>()
        for item in items where !asked.contains(item.name) && seen.insert(item.name).inserted {
            if let held = mine[item.name], held >= item.stamp { continue }
            wanted.append(item.name)
        }
        guard !wanted.isEmpty else {
            if unanswered == 0 { try await finishRound() }
            return
        }
        request(wanted)
    }

    private func request(_ names: [String]) {
        asked.formUnion(names)
        unanswered += 1
        for start in stride(from: 0, to: names.count, by: NearbyWire.maximumItemsPerFrame) {
            let end = min(start + NearbyWire.maximumItemsPerFrame, names.count)
            enqueue(.request(Array(names[start..<end]), final: end == names.count))
        }
    }

    /// Everything asked for was answered. A restored session's trim and details are asked
    /// for by name during its pull, as from the iCloud zone, unless already answered for
    /// that pull: the other side may have listed them before on this connection (it lists a
    /// version once), and an answer that came before the session did doesn't count. Then
    /// the round ends.
    private func finishRound() async throws {
        let pulls = await working { await peer.nearbyPulls(key: key) }
        let missing = pulls.filter { pullAnswered[$0.key] != $0.value && pullAsked[$0.key] != $0.value }
        guard missing.isEmpty else {
            pullAsked.merge(missing) { $1 }
            return request(missing.keys.sorted())
        }
        try await roundFinished()
    }

    private func applyBatch() async {
        guard !batch.isEmpty else { return }
        let records = batch
        batch = []
        batchBytes = 0
        await working { await peer.receivedFromPeer(records, key: key) }
    }

    private func roundFinished() async throws {
        let answered = pullAnswered
        pullAnswered = [:]
        pullAsked = [:]
        await working { await peer.peerExchangeFinished(key: key, answered: answered) }
        counts.rounds += 1
        if !finishedOnce {
            finishedOnce = true
            finishWaiters.forEach { $0.resume() }
            finishWaiters = []
        }
        onRound()
        // A scan, a pull or an edit here may have stamped versions the other side lacks.
        try await list(everything: false)
    }

    // MARK: Sending

    /// Lists this device's records: all of them first, then those changed since that the
    /// other side doesn't hold yet, each version once.
    private func list(everything: Bool) async throws {
        guard let mine = await working({ await peer.nearbyInventory(key: key) }) else {
            throw NearbyProtocolError.closed
        }
        var items: [NearbyItem] = []
        for (name, stamp) in mine.sorted(by: { $0.key < $1.key }) {
            if listed[name] == stamp { continue }
            if !everything, let held = peerHolds[name], held >= stamp { continue }
            items.append(NearbyItem(name: name, stamp: stamp))
            listed[name] = stamp
        }
        guard everything || !items.isEmpty else { return }
        if items.isEmpty {
            enqueue(.inventory([], final: true))
            return
        }
        for start in stride(from: 0, to: items.count, by: NearbyWire.maximumItemsPerFrame) {
            let end = min(start + NearbyWire.maximumItemsPerFrame, items.count)
            enqueue(.inventory(Array(items[start..<end]), final: end == items.count))
        }
    }

    /// Answers requests in order: each record, recordings first, then `served`.
    private func serve() async {
        while !closed, !toServe.isEmpty {
            let requested = toServe.removeFirst()
            let ordered = await working { await peer.orderForPeer(requested, key: key) }
            var answered = Set<String>()
            for name in ordered + requested where answered.insert(name).inserted {
                if closed || Task.isCancelled { return }
                await waitForRoom()
                // A record too large for one frame is answered as absent: the rest of the
                // exchange goes on (the other side doesn't wait for it or ask again on this
                // connection).
                if let sealed = await working({ await peer.sealForPeer(named: name, key: key) }),
                    sealed.envelope.count <= NearbyWire.maximumEnvelopeLength
                {
                    enqueue(.record(name: name, envelope: sealed.envelope))
                    counts.recordsSent += 1
                    if let stamp = listed[name], peerHolds[name].map({ $0 < stamp }) ?? true { peerHolds[name] = stamp }
                } else {
                    enqueue(.absent(name: name))
                }
            }
            enqueue(.served)
        }
        serving = nil
    }

    private func enqueue(_ frame: NearbyFrame) {
        guard !closed else { return }
        if let senderWaiting {
            self.senderWaiting = nil
            senderWaiting.resume(returning: frame)
            outboxBytes += Self.size(frame)
            return
        }
        outbox.append(frame)
        outboxBytes += Self.size(frame)
    }

    private func nextOutgoing() async -> NearbyFrame? {
        if closed { return nil }
        if !outbox.isEmpty { return outbox.removeFirst() }
        return await withCheckedContinuation { senderWaiting = $0 }
    }

    private func sent(_ frame: NearbyFrame) {
        outboxBytes -= Self.size(frame)
        if outboxBytes < Self.outboxLimit {
            roomWaiters.forEach { $0.resume() }
            roomWaiters = []
        }
    }

    private func waitForRoom() async {
        guard outboxBytes >= Self.outboxLimit, !closed else { return }
        await withCheckedContinuation { roomWaiters.append($0) }
    }

    private func sendLoop() async {
        while let frame = await nextOutgoing() {
            do {
                try await channel.send(frame)
            } catch {
                close()
                return
            }
            sent(frame)
        }
    }

    private static func size(_ frame: NearbyFrame) -> Int {
        if case .record(_, let envelope) = frame { return envelope.count }
        return 0
    }

    // MARK: Idle

    /// Runs `body` as local work: the idle timeout doesn't count it.
    private func working<T: Sendable>(_ body: () async -> T) async -> T {
        localWork += 1
        defer {
            localWork -= 1
            lastLocalWork = Date()
        }
        return await body()
    }

    private func watch() async {
        let step = idleTimeout / 4
        while !closed, !Task.isCancelled {
            try? await Task.sleep(for: step)
            guard !closed, localWork == 0, serving == nil, outbox.isEmpty else { continue }
            let last = max(channel.lastActivity, lastLocalWork)
            if Date().timeIntervalSince(last) >= idleTimeout.seconds { close() }
        }
    }
}

extension Duration {
    var seconds: Double {
        let parts = components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }
}
