import Foundation
import Network
import SyncKit
import dnssd

/// What Settings shows about sync with nearby devices.
enum NearbyStatus: Equatable, Sendable {
    case off
    /// There is no key to sync with yet: iCloud sync is still setting up, or the key this
    /// device synced with isn't in the keychain (pairing brings it).
    case waitingForKey
    /// Looking for the person's devices on this network.
    case looking(lastSynced: Date?)
    case connected(devices: Int, lastSynced: Date?)
    case problem(NearbyProblem)
}

enum NearbyProblem: Equatable, Sendable {
    /// The person turned off Local Network access for MadeGood.
    case localNetworkDenied
    /// Listening or looking failed otherwise; retrying.
    case failed
}

struct NearbySnapshot: Equatable, Sendable {
    var isEnabled = false
    var status = NearbyStatus.off
    /// The key nearby sync uses, as 6 groups of 4 digits.
    var fingerprint: String?
    /// A key is ready here, so this device can show a pairing code.
    var canInvite = false
}

/// Sync with the person's devices on the same network (docs/device-sync.md, Nearby): each
/// device advertises a Bonjour service under a random name that changes every time it starts
/// listening and every `rotation`, with no TXT record, and looks for the others. Connections
/// are TLS with the pre-shared key derived from the sync key (`NearbyTLS`), so only devices
/// holding the same key finish the handshake; each runs a `NearbyExchange` against
/// `SessionSync`. It runs while the app is in the foreground.
actor NearbyService {
    static let serviceType = "_madegood-sync._tcp"
    /// How often the advertised name changes while listening.
    static let rotation: Duration = .seconds(15 * 60)
    /// How long a device that failed the handshake (another person's, most likely) is left
    /// alone, by its advertised name.
    static let failureBackoff: TimeInterval = 10 * 60
    static let maximumConnections = 8

    let sync: SessionSync
    private var onChange: @Sendable (NearbySnapshot) -> Void = { _ in }
    private var enabled = false
    private var foreground = false
    private var key: SyncKey?
    private var listener: NearbyListener?
    private var browser: NWBrowser?
    private let browserQueue = DispatchQueue(label: "app.madegood.nearby.browser")
    private var instanceName = ""
    private var exchanges: [ObjectIdentifier: NearbyExchange] = [:]
    /// Advertised names this device has an outgoing connection to.
    private var outgoing: [String: ObjectIdentifier] = [:]
    private var failures: [String: Date] = [:]
    private var found: Set<String> = []
    private var problem: NearbyProblem?
    private var rotationTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var lastSynced: Date?
    /// Counts starts and stops: a listener or connection from an older start is dropped.
    private var generation = 0

    init(sync: SessionSync) {
        self.sync = sync
    }

    func observe(_ onChange: @escaping @Sendable (NearbySnapshot) -> Void) async {
        self.onChange = onChange
        await sync.observeNearbyKey { [weak self] in
            Task { await self?.keyChanged() }
        }
        enabled = sync.store.exists && sync.store.state.nearbyEnabled
        lastSynced = await sync.nearbyLastSynced
        publish()
    }

    // MARK: Turning it on and off

    func setEnabled(_ on: Bool) async {
        enabled = on
        await sync.setNearbyEnabled(on)
        if on {
            await activate()
        } else {
            stopNetworking()
            problem = nil
            key = nil
        }
        publish()
    }

    /// The app came to the foreground: start (with a new advertised name) and catch up.
    func enteredForeground() async {
        if foreground, key != nil, listener != nil {
            // Already running (back from a glance at Control Center, say): catch up.
            await localChange()
            return
        }
        foreground = true
        stopNetworking()
        await activate()
    }

    /// The app left the foreground: nearby sync stops until it comes back.
    func enteredBackground() async {
        foreground = false
        stopNetworking()
        await sync.deactivateNearby()
        publish()
    }

    /// Something changed in the library: tell connected devices, or connect to them.
    func localChange() async {
        guard enabled, foreground, key != nil else { return }
        if exchanges.isEmpty {
            for name in found.sorted() { connect(to: name, initiatorOnly: false) }
        } else {
            for exchange in exchanges.values { await exchange.localChange() }
        }
    }

    /// The key changed (pairing, or iCloud sync began with another key): start over with it.
    func keyChanged() async {
        stopNetworking()
        key = nil
        enabled = sync.store.state.nearbyEnabled
        await activate()
    }

    private func activate() async {
        guard enabled, foreground else { return publish() }
        guard let key = await sync.activateNearby() else {
            self.key = nil
            publish()
            return
        }
        if self.key != key {
            stopNetworking()
            self.key = key
        }
        if listener == nil { await startListening(with: key) }
        if browser == nil { startBrowsing() }
        publish()
    }

    private func stopNetworking() {
        generation += 1
        rotationTask?.cancel()
        rotationTask = nil
        retryTask?.cancel()
        retryTask = nil
        listener?.stop()
        listener = nil
        browser?.cancel()
        browser = nil
        found = []
        outgoing = [:]
        for exchange in exchanges.values { Task { await exchange.close() } }
        exchanges = [:]
    }

    // MARK: Listening and looking

    /// A random advertised name: nothing about the person or the device.
    static func randomInstanceName() -> String {
        "mg-" + (0..<16).map { _ in String("0123456789abcdefghijklmnopqrstuvwxyz".randomElement()!) }.joined()
    }

    private func startListening(with key: SyncKey) async {
        let mine = generation
        instanceName = Self.randomInstanceName()
        do {
            let listener = try NearbyListener(
                parameters: NearbyTLS.parameters(for: key),
                service: NWListener.Service(name: instanceName, type: Self.serviceType))
            self.listener = listener
            _ = try await listener.start(accept: { [weak self] connection in
                Task { await self?.accepted(connection, generation: mine) }
            }, failed: { [weak self] error in
                Task { await self?.failed(error, generation: mine) }
            })
            guard mine == generation else { return }
            problem = nil
            rotationTask = Task { [weak self] in
                try? await Task.sleep(for: Self.rotation)
                guard !Task.isCancelled else { return }
                await self?.rotate(generation: mine)
            }
        } catch {
            if mine == generation { failed(error as? NWError, generation: mine) }
        }
        publish()
    }

    /// A new advertised name: the listener starts again; connections stay open.
    private func rotate(generation mine: Int) async {
        guard mine == generation, let key else { return }
        listener?.stop()
        listener = nil
        await startListening(with: key)
    }

    private func startBrowsing() {
        let mine = generation
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = false
        let browser = NWBrowser(for: .bonjour(type: Self.serviceType, domain: nil), using: parameters)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            let names = Set(results.compactMap { result -> String? in
                if case .service(let name, _, _, _) = result.endpoint { return name }
                return nil
            })
            Task { await self?.browsed(names, generation: mine) }
        }
        browser.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed(let error), .waiting(let error):
                Task { await self?.failed(error, generation: mine) }
            default:
                break
            }
        }
        self.browser = browser
        browser.start(queue: browserQueue)
    }

    private func failed(_ error: NWError?, generation mine: Int) {
        guard mine == generation else { return }
        if case .dns(let code) = error, code == DNSServiceErrorType(kDNSServiceErr_PolicyDenied) {
            problem = .localNetworkDenied
        } else {
            problem = .failed
        }
        publish()
        // Try again in a minute (and whenever the app comes forward).
        retryTask?.cancel()
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(60))
            guard !Task.isCancelled else { return }
            await self?.retryAfterFailure(generation: mine)
        }
    }

    private func retryAfterFailure(generation mine: Int) async {
        guard mine == generation else { return }
        stopNetworking()
        await activate()
    }

    private func browsed(_ names: Set<String>, generation mine: Int) {
        guard mine == generation else { return }
        if problem != nil, !names.isEmpty {
            problem = nil
            publish()
        }
        let added = names.subtracting(found)
        found = names
        found.remove(instanceName)
        for name in added.sorted() where name != instanceName {
            connect(to: name, initiatorOnly: true)
        }
    }

    /// Connects to a device advertising `name`. On discovery only one of two devices
    /// connects (the one with the lower name); after a local change either may.
    private func connect(to name: String, initiatorOnly: Bool) {
        guard let key, outgoing[name] == nil, exchanges.count < Self.maximumConnections else { return }
        if initiatorOnly, instanceName >= name { return }
        failures = failures.filter { Date().timeIntervalSince($0.value) < Self.failureBackoff }
        if failures[name] != nil { return }
        let mine = generation
        let connection = NWConnection(
            to: .service(name: name, type: Self.serviceType, domain: "local.", interface: nil),
            using: NearbyTLS.parameters(for: key))
        let channel = NWFrameChannel(connection: connection)
        let exchange = NearbyExchange(channel: channel, key: key, peer: sync) { [weak self] in
            Task { await self?.roundFinished() }
        }
        let id = ObjectIdentifier(exchange)
        outgoing[name] = id
        Task {
            do {
                try await channel.open()
            } catch {
                self.connectionFailed(name: name, id: id, generation: mine)
                return
            }
            await self.run(exchange, generation: mine, outgoingName: name)
        }
    }

    private func connectionFailed(name: String, id: ObjectIdentifier, generation mine: Int) {
        guard mine == generation else { return }
        if outgoing[name] == id { outgoing[name] = nil }
        failures[name] = Date()
    }

    private func accepted(_ connection: NWConnection, generation mine: Int) async {
        guard mine == generation, let key, exchanges.count < Self.maximumConnections else {
            return connection.cancel()
        }
        let channel = NWFrameChannel(connection: connection)
        do {
            try await channel.open()
        } catch {
            return
        }
        let exchange = NearbyExchange(channel: channel, key: key, peer: sync) { [weak self] in
            Task { await self?.roundFinished() }
        }
        await run(exchange, generation: mine, outgoingName: nil)
    }

    private func run(_ exchange: NearbyExchange, generation mine: Int, outgoingName: String?) async {
        guard mine == generation else { return await exchange.close() }
        let id = ObjectIdentifier(exchange)
        exchanges[id] = exchange
        publish()
        await exchange.run()
        exchanges[id] = nil
        if let outgoingName, outgoing[outgoingName] == id { outgoing[outgoingName] = nil }
        publish()
    }

    private func roundFinished() async {
        lastSynced = await sync.nearbyLastSynced
        publish()
    }

    // MARK: Status

    func snapshot() -> NearbySnapshot {
        var snapshot = NearbySnapshot()
        snapshot.isEnabled = enabled
        guard enabled else { return snapshot }
        snapshot.fingerprint = key?.fingerprint.description
        snapshot.canInvite = key != nil
        if let problem {
            snapshot.status = .problem(problem)
        } else if key == nil, foreground {
            snapshot.status = .waitingForKey
        } else if !exchanges.isEmpty {
            snapshot.status = .connected(devices: exchanges.count, lastSynced: lastSynced)
        } else {
            snapshot.status = .looking(lastSynced: lastSynced)
        }
        return snapshot
    }

    private func publish() {
        onChange(snapshot())
    }

    /// The key nearby sync uses now, for a pairing invitation.
    var currentKey: SyncKey? { key }
}
