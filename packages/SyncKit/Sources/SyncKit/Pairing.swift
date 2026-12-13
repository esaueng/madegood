import Foundation

#if canImport(CryptoKit)
    import CryptoKit
#else
    import Crypto
#endif

/// A one-time invitation to pair a device that has no copy of the sync key (docs/PLAN.md
/// §7, Nearby). The device that holds the key shows the invitation as a QR code; the new
/// device scans it, finds the inviting device on the local network under `service`, and
/// connects over TLS 1.3 with a pre-shared key derived from the invitation's secret. The
/// inviting device sends the sync key, sealed once more under the secret, and both screens
/// show the key's fingerprint so the person can check they match.
///
/// The QR code carries a random secret, not the sync key: a photo of it is useless once the
/// invitation expires or has been used, and the inviting device accepts one connection.
public struct PairingInvitation: Hashable, Sendable {
    /// How long the inviting device accepts a connection, in seconds.
    public static let lifetime: Double = 120
    static let scheme = "madegood-pair"
    static let version = 1
    static let secretByteCount = 32
    /// The longest Bonjour service instance name, in UTF-8 bytes.
    static let maximumServiceByteCount = 63

    let secret: Data
    /// The Bonjour service instance name the inviting device listens under.
    public let service: String

    /// A new invitation with a random secret.
    public init(service: String) throws {
        var generator = SystemRandomNumberGenerator()
        try self.init(secret: Data((0..<Self.secretByteCount).map { _ in generator.next() as UInt8 }), service: service)
    }

    init(secret: Data, service: String) throws {
        guard secret.count == Self.secretByteCount, !service.isEmpty,
            service.utf8.count <= Self.maximumServiceByteCount
        else { throw PairingError.invalidInvitation }
        self.secret = secret
        self.service = service
    }

    /// The QR code's text: `madegood-pair:1:<secret>:<service>`, both base64url.
    public var qrPayload: String {
        [Self.scheme, String(Self.version), secret.base64URL, Data(service.utf8).base64URL].joined(separator: ":")
    }

    public init(qrPayload: String) throws {
        let parts = qrPayload.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 4, parts[0] == Self.scheme else { throw PairingError.invalidInvitation }
        guard parts[1] == String(Self.version) else { throw PairingError.unsupportedVersion }
        guard let secret = Data(base64URL: parts[2]), let serviceData = Data(base64URL: parts[3]),
            let service = String(data: serviceData, encoding: .utf8)
        else { throw PairingError.invalidInvitation }
        try self.init(secret: secret, service: service)
    }

    /// The TLS 1.3 pre-shared key for the pairing connection.
    public var preSharedKey: Data { derive("pairing-psk").data }

    public var preSharedKeyIdentity: Data { Data("madegood-pair-v1".utf8) }

    /// The sync key sealed for the pairing connection (inside its TLS), so it is never
    /// sent with only one layer of protection.
    public func seal(_ key: SyncKey) throws -> Data {
        try AES.GCM.seal(key.rawRepresentation, using: derive("pairing-transfer"), authenticating: Self.transferAAD)
            .combined!
    }

    /// Opens what the inviting device sent. Throws unless it was sealed with this
    /// invitation's secret and holds a valid key.
    public func open(_ sealed: Data) throws -> SyncKey {
        do {
            let raw = try AES.GCM.open(
                AES.GCM.SealedBox(combined: sealed), using: derive("pairing-transfer"),
                authenticating: Self.transferAAD)
            return try SyncKey(rawRepresentation: raw)
        } catch {
            throw PairingError.authenticationFailed
        }
    }

    private static let transferAAD = Label.info("pairing-transfer")

    private func derive(_ use: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: secret), salt: Label.keySalt, info: Label.info(use),
            outputByteCount: 32)
    }
}

public enum PairingError: Error, Equatable, Sendable {
    case invalidInvitation
    case unsupportedVersion
    case authenticationFailed
}

extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    init?(base64URL: String) {
        guard base64URL.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) else {
            return nil
        }
        var text = base64URL.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        text += String(repeating: "=", count: (4 - text.count % 4) % 4)
        self.init(base64Encoded: text)
    }
}
