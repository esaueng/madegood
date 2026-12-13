import Foundation

#if canImport(CryptoKit)
    import CryptoKit
#else
    import Crypto
#endif

/// The key-check record: one per sync zone, naming the key everything in the zone is sealed
/// with and proving it was made by a holder of that key. It reveals only the key ID.
///
/// The first device to turn sync on creates it with a conditional save (create only if
/// absent). When two devices turn sync on at once with different new keys, exactly one
/// save succeeds; the other device finds the winner's check, stops using its own key, and
/// waits for the winning key to arrive through the iCloud Keychain or pairing
/// (`KeyCheck.resolve`).
public struct KeyCheck: Hashable, Sendable {
    /// The fixed name the check is stored under in a zone. It is not an opaque record name
    /// (those are 64 hex characters), so the two never collide.
    public static let recordName = "key-check"

    static let magic = Data("MGSK".utf8)
    static let version: UInt8 = 1

    public let keyID: SyncKeyID
    let verifier: Data

    public init(key: SyncKey) {
        keyID = key.id
        verifier = Self.verifier(for: key)
    }

    /// The stored form: "MGSK" | version | key ID (16) | HMAC-SHA256 verifier (32).
    public var serialized: Data {
        var writer = ByteWriter()
        writer.raw(Self.magic)
        writer.u8(Self.version)
        writer.raw(keyID.bytes)
        writer.raw(verifier)
        return writer.data
    }

    public init(serialized data: Data) throws {
        var reader = ByteReader(data)
        guard try reader.raw(Self.magic.count) == Self.magic else { throw EnvelopeError.notAnEnvelope }
        let version = try reader.u8()
        guard version == Self.version else { throw EnvelopeError.unsupportedVersion(version) }
        keyID = SyncKeyID(bytes: try reader.raw(SyncKeyID.byteCount))!
        verifier = try reader.raw(32)
        guard reader.remaining == 0 else { throw EnvelopeError.malformed }
    }

    /// Whether `key` is the key this check names and the check was made with it.
    public func verifies(_ key: SyncKey) -> Bool {
        guard key.id == keyID else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(
            verifier, authenticating: Self.message(keyID), using: key.checkKey)
    }

    private static func verifier(for key: SyncKey) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: message(key.id), using: key.checkKey))
    }

    private static func message(_ id: SyncKeyID) -> Data { Label.info("key-check") + id.bytes }

    /// What a device should do, given the keys it holds (most preferred first: the one it
    /// last used, then any others the iCloud Keychain holds) and the zone's check, if any.
    public static func resolve(available keys: [SyncKey], zone check: KeyCheck?) -> KeyResolution {
        guard let check else {
            guard let key = keys.first else { return .generate }
            return .publish(key.id)
        }
        guard let key = keys.first(where: { $0.id == check.keyID }) else { return .waitForKey(check.keyID) }
        return check.verifies(key) ? .use(key.id) : .invalidCheck
    }
}

public enum KeyResolution: Hashable, Sendable {
    /// No key on this device and no check in the zone: generate a key, store it in the
    /// iCloud Keychain, then publish its check.
    case generate
    /// The zone has no check: publish this key's check with a conditional save. If the
    /// save finds a check already there, resolve again with it.
    case publish(SyncKeyID)
    /// The zone's check names this key and verifies: sync with it.
    case use(SyncKeyID)
    /// The zone is sealed with a key this device doesn't hold. Seal nothing until it
    /// arrives through the iCloud Keychain or pairing.
    case waitForKey(SyncKeyID)
    /// The zone's check names a key this device holds but doesn't verify under it: the
    /// zone was altered. Seal nothing and tell the person.
    case invalidCheck
}
