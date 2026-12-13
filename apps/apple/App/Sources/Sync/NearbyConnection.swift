import Foundation
import Network
import Security
import SyncKit

/// TLS for nearby connections (docs/device-sync.md, Nearby): TCP and TLS with a pre-shared
/// key and no certificates, so only a device holding the same key (or, when pairing, the
/// same invitation secret) can finish the handshake.
///
/// TLS 1.2 with `TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256`: an ephemeral key exchange
/// authenticated by the pre-shared key, so traffic recorded today can't be read later even
/// with the key. Network framework refuses a pre-shared key under TLS 1.3 (the handshake
/// fails), so 1.3 waits until it accepts one; the version and suite are pinned and checked
/// after every handshake (`isAcceptable`), never negotiated down.
enum NearbyTLS {
    /// `TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256` (RFC 7905).
    static let cipherSuite: UInt16 = 0xCCAC
    static let version = tls_protocol_version_t.TLSv12

    static func parameters(preSharedKey: Data, identity: Data) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        let key = preSharedKey.withUnsafeBytes { DispatchData(bytes: $0) }
        let name = identity.withUnsafeBytes { DispatchData(bytes: $0) }
        sec_protocol_options_add_pre_shared_key(options, key as __DispatchData, name as __DispatchData)
        if let suite = tls_ciphersuite_t(rawValue: cipherSuite) {
            sec_protocol_options_append_tls_ciphersuite(options, suite)
        }
        sec_protocol_options_set_min_tls_protocol_version(options, version)
        sec_protocol_options_set_max_tls_protocol_version(options, version)
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = 10
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 15
        let parameters = NWParameters(tls: tls, tcp: tcp)
        // The same network only: no peer-to-peer Wi-Fi, no cellular.
        parameters.includePeerToPeer = false
        parameters.prohibitedInterfaceTypes = [.cellular]
        return parameters
    }

    static func parameters(for key: SyncKey) -> NWParameters {
        parameters(preSharedKey: key.nearbyPreSharedKey, identity: key.nearbyPreSharedKeyIdentity)
    }

    static func parameters(for invitation: PairingInvitation) -> NWParameters {
        parameters(preSharedKey: invitation.preSharedKey, identity: invitation.preSharedKeyIdentity)
    }

    /// Whether a ready connection negotiated exactly the pinned version and suite.
    static func isAcceptable(_ connection: NWConnection) -> Bool {
        guard let metadata = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata
        else { return false }
        let security = metadata.securityProtocolMetadata
        return sec_protocol_metadata_get_negotiated_tls_protocol_version(security) == version
            && sec_protocol_metadata_get_negotiated_tls_ciphersuite(security).rawValue == cipherSuite
    }
}

/// Frames over a TLS `NWConnection`. Thread-safe; the connection runs on its own queue.
final class NWFrameChannel: NearbyChannel, @unchecked Sendable {
    let connection: NWConnection
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var activity = Date()
    private var isClosed = false
    private var readyWaiter: CheckedContinuation<Void, any Error>?

    init(connection: NWConnection) {
        self.connection = connection
        queue = DispatchQueue(label: "app.madegood.nearby.connection")
    }

    var lastActivity: Date { lock.withLock { activity } }

    private func touch() { lock.withLock { activity = Date() } }

    /// Starts the connection and returns once its TLS handshake finished with the pinned
    /// version and suite. Throws (and closes) when it fails, isn't acceptable, or takes
    /// longer than `timeout`.
    func open(timeout: Duration = .seconds(10)) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            lock.withLock { readyWaiter = continuation }
            connection.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    if NearbyTLS.isAcceptable(self.connection) {
                        self.touch()
                        self.resumeReady(nil)
                    } else {
                        self.resumeReady(NearbyProtocolError.unexpected)
                        self.close()
                    }
                case .failed, .cancelled:
                    self.resumeReady(NearbyProtocolError.closed)
                    self.close()
                case .waiting:
                    // A failed handshake (another key) or no route: don't wait for a retry.
                    self.resumeReady(NearbyProtocolError.closed)
                    self.close()
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout.seconds) { [weak self] in
                guard let self else { return }
                if self.lock.withLock({ self.readyWaiter != nil }) {
                    self.resumeReady(NearbyProtocolError.closed)
                    self.close()
                }
            }
        }
    }

    private func resumeReady(_ error: (any Error)?) {
        let waiter: CheckedContinuation<Void, any Error>? = lock.withLock {
            defer { readyWaiter = nil }
            return readyWaiter
        }
        if let error { waiter?.resume(throwing: error) } else { waiter?.resume() }
    }

    func send(_ frame: NearbyFrame) async throws {
        let data = try NearbyWire.encode(frame)
        guard !lock.withLock({ isClosed }) else { throw NearbyProtocolError.closed }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            connection.send(
                content: data,
                completion: .contentProcessed { [weak self] error in
                    if error != nil {
                        continuation.resume(throwing: NearbyProtocolError.closed)
                    } else {
                        self?.touch()
                        continuation.resume()
                    }
                })
        }
    }

    func receive() async throws -> NearbyFrame {
        do {
            let header = try await read(5)
            let length = try NearbyWire.bodyLength(header: header)
            let rest = try await read(length - 1)
            return try NearbyWire.decode(body: header.suffix(1) + rest)
        } catch {
            close()
            throw error as? NearbyProtocolError ?? .closed
        }
    }

    /// Reads exactly `count` bytes. Memory grows with what arrives, not what a length
    /// announced.
    private func read(_ count: Int) async throws -> Data {
        var data = Data()
        data.reserveCapacity(min(count, 1 << 20))
        while data.count < count {
            data.append(try await receiveChunk(maximum: min(count - data.count, 1 << 20)))
        }
        return data
    }

    private func receiveChunk(maximum: Int) async throws -> Data {
        guard !lock.withLock({ isClosed }) else { throw NearbyProtocolError.closed }
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, any Error>) in
            connection.receive(minimumIncompleteLength: 1, maximumLength: maximum) { [weak self] content, _, isComplete, error in
                if let content, !content.isEmpty {
                    self?.touch()
                    continuation.resume(returning: content)
                } else if error != nil || isComplete {
                    continuation.resume(throwing: NearbyProtocolError.closed)
                } else {
                    continuation.resume(returning: Data())
                }
            }
        }
    }

    func close() {
        let first: Bool = lock.withLock {
            defer { isClosed = true }
            return !isClosed
        }
        guard first else { return }
        connection.cancel()
    }
}

/// A listener for nearby connections under one key or pairing invitation: on loopback for
/// tests, or advertised with Bonjour in the app.
final class NearbyListener: @unchecked Sendable {
    let listener: NWListener
    private let queue = DispatchQueue(label: "app.madegood.nearby.listener")
    private let lock = NSLock()
    private var readyWaiter: CheckedContinuation<UInt16, any Error>?

    /// `service`: the Bonjour name and type to advertise under (no TXT record); nil listens
    /// on a loopback port only.
    init(parameters: NWParameters, service: NWListener.Service?) throws {
        if service == nil {
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        }
        listener = try NWListener(using: parameters)
        listener.service = service
    }

    /// Starts listening; `accept` gets each new connection, not started yet. Returns the
    /// port once listening.
    func start(
        accept: @escaping @Sendable (NWConnection) -> Void, failed: @escaping @Sendable (NWError) -> Void = { _ in }
    ) async throws -> UInt16 {
        listener.newConnectionHandler = accept
        return try await withCheckedThrowingContinuation { continuation in
            lock.withLock { readyWaiter = continuation }
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.resume(.success(self.listener.port?.rawValue ?? 0))
                case .failed(let error):
                    self.resume(.failure(error))
                    failed(error)
                case .waiting(let error):
                    self.resume(.failure(error))
                    failed(error)
                case .cancelled:
                    self.resume(.failure(NearbyProtocolError.closed))
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    private func resume(_ result: Result<UInt16, any Error>) {
        let waiter: CheckedContinuation<UInt16, any Error>? = lock.withLock {
            defer { readyWaiter = nil }
            return readyWaiter
        }
        waiter?.resume(with: result)
    }

    func stop() {
        listener.newConnectionHandler = nil
        listener.cancel()
    }
}
