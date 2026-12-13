import Foundation
import Network
import SyncKit

/// Pairing a device that has no copy of the sync key (docs/device-sync.md, Pairing): the
/// device with the key shows a `PairingInvitation` as a QR code and listens for one
/// connection with the invitation's pre-shared key; the new device scans it, connects, and
/// gets the key sealed once more under the invitation's secret. Neither side logs the key,
/// the secret or the QR code.
enum NearbyPairing {
    /// The Bonjour service type a pairing invitation listens under, apart from sync's, so
    /// devices looking for each other to sync never try a pairing listener.
    static let serviceType = "_madegood-pair._tcp"

    enum Outcome: Equatable, Sendable {
        /// The key went to the device that scanned the code.
        case sent
        /// Nobody connected with the secret in time.
        case expired
        /// Listening failed (no local network access, say).
        case failed
    }

    enum JoinError: Error, Equatable, Sendable {
        /// Couldn't connect with the code's secret: the code expired, was used, or the
        /// device isn't on this network.
        case unreachable
        /// The other side sent something that isn't this invitation's key.
        case invalidKey
    }

    /// A random Bonjour instance name for an invitation: nothing about the person or device.
    static func randomServiceName() -> String {
        "pair-" + (0..<12).map { _ in String("0123456789abcdefghijklmnopqrstuvwxyz".randomElement()!) }.joined()
    }
}

/// The inviting side: listens for `PairingInvitation.lifetime` seconds, sends the key over
/// the first connection that completes the handshake (only a device with the secret can),
/// and stops listening then or at expiry, whichever comes first. The key is sent at most
/// once.
actor PairingInviter {
    let invitation: PairingInvitation
    /// The fingerprint of the key it sends, for the person to compare afterwards.
    nonisolated let fingerprint: String
    private let key: SyncKey
    private let lifetime: Duration
    private let advertise: Bool
    private var listener: NearbyListener?
    private var used = false
    private var done = false
    private var outcome: NearbyPairing.Outcome?
    private var waiters: [CheckedContinuation<NearbyPairing.Outcome, Never>] = []
    private var expiry: Task<Void, Never>?
    private var connections: [NWFrameChannel] = []

    /// `advertise`: listen under the invitation's Bonjour name (the app); false listens on a
    /// loopback port (tests).
    init(key: SyncKey, invitation: PairingInvitation, lifetime: Duration = .seconds(PairingInvitation.lifetime), advertise: Bool = true) {
        self.key = key
        self.fingerprint = key.fingerprint.description
        self.invitation = invitation
        self.lifetime = lifetime
        self.advertise = advertise
    }

    /// Starts listening. Returns the port (for loopback tests).
    @discardableResult
    func start() async throws -> UInt16 {
        let service = advertise ? NWListener.Service(name: invitation.service, type: NearbyPairing.serviceType) : nil
        let listener = try NearbyListener(parameters: NearbyTLS.parameters(for: invitation), service: service)
        self.listener = listener
        expiry = Task { [lifetime] in
            try? await Task.sleep(for: lifetime)
            guard !Task.isCancelled else { return }
            self.finish(.expired)
        }
        do {
            return try await listener.start(accept: { connection in
                Task { await self.accept(connection) }
            }, failed: { _ in
                Task { await self.finish(.failed) }
            })
        } catch {
            finish(.failed)
            throw error
        }
    }

    /// Returns once the key was sent, the invitation expired, or listening failed.
    func result() async -> NearbyPairing.Outcome {
        if let outcome { return outcome }
        return await withCheckedContinuation { waiters.append($0) }
    }

    func cancel() { finish(.expired) }

    private func accept(_ connection: NWConnection) async {
        guard !done, !used else { return connection.cancel() }
        let channel = NWFrameChannel(connection: connection)
        connections.append(channel)
        do {
            try await channel.open()
        } catch {
            // The wrong secret, or not TLS at all: it never counted as the one connection.
            return
        }
        // The one connection: only a device with the secret gets here.
        guard !done, !used else { return channel.close() }
        used = true
        listener?.stop()
        do {
            guard case .pairingRequest(let version) = try await channel.receive(within: .seconds(10)),
                version == NearbyWire.version
            else { throw NearbyProtocolError.unexpected }
            try await channel.send(.pairingKey(try invitation.seal(key)))
            // Wait for the other side to close after taking the key (or a short while).
            _ = try? await channel.receive(within: .seconds(5))
            channel.close()
            finish(.sent)
        } catch {
            channel.close()
            finish(.failed)
        }
    }

    private func finish(_ result: NearbyPairing.Outcome) {
        guard !done else { return }
        done = true
        outcome = result
        expiry?.cancel()
        listener?.stop()
        listener = nil
        if result != .sent { connections.forEach { $0.close() } }
        connections = []
        waiters.forEach { $0.resume(returning: result) }
        waiters = []
    }
}

/// The joining side: connects to the invitation's service with its pre-shared key, asks for
/// the key and opens it. Throws unless the inviting device sent this invitation's key.
enum PairingJoiner {
    static func join(_ invitation: PairingInvitation, endpoint: NWEndpoint? = nil, timeout: Duration = .seconds(15)) async throws -> SyncKey {
        let target = endpoint ?? .service(name: invitation.service, type: NearbyPairing.serviceType, domain: "local.", interface: nil)
        let channel = NWFrameChannel(connection: NWConnection(to: target, using: NearbyTLS.parameters(for: invitation)))
        defer { channel.close() }
        do {
            try await channel.open(timeout: timeout)
        } catch {
            throw NearbyPairing.JoinError.unreachable
        }
        do {
            try await channel.send(.pairingRequest(version: NearbyWire.version))
            guard case .pairingKey(let sealed) = try await channel.receive(within: timeout) else {
                throw NearbyPairing.JoinError.invalidKey
            }
            return try invitation.open(sealed)
        } catch is PairingError {
            throw NearbyPairing.JoinError.invalidKey
        } catch let error as NearbyPairing.JoinError {
            throw error
        } catch {
            throw NearbyPairing.JoinError.unreachable
        }
    }
}

extension NWFrameChannel {
    /// The next frame, closing the channel if none arrives within `timeout`.
    func receive(within timeout: Duration) async throws -> NearbyFrame {
        let timer = Task {
            try await Task.sleep(for: timeout)
            self.close()
        }
        defer { timer.cancel() }
        return try await receive()
    }
}
