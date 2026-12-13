import Foundation

#if canImport(CryptoKit)
    import CryptoKit
#else
    import Crypto
#endif

/// A sync key's public identifier: 16 bytes derived from the key, so it names the key
/// without revealing it. Envelopes and the key-check record carry it in the clear.
public struct SyncKeyID: Hashable, Sendable, Codable, CustomStringConvertible {
    public static let byteCount = 16
    public let bytes: Data

    public init?(bytes: some DataProtocol) {
        guard bytes.count == Self.byteCount else { return nil }
        self.bytes = Data(bytes)
    }

    public init?(hex: String) {
        guard let data = Data(hex: hex) else { return nil }
        self.init(bytes: data)
    }

    public var hex: String { bytes.hexString }
    public var description: String { hex }

    public init(from decoder: any Decoder) throws {
        let hex = try decoder.singleValueContainer().decode(String.self)
        guard let id = SyncKeyID(hex: hex) else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "Not a sync key ID"))
        }
        self = id
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(hex)
    }
}

/// The person's 256-bit sync key (docs/PLAN.md §7, Encryption). It is generated on the first
/// device that turns sync on and kept in the iCloud Keychain. It never seals anything
/// itself: HKDF-SHA256 derives a separate key for each use, so a weakness in one use can't
/// reach another.
public struct SyncKey: Sendable {
    public static let byteCount = 32

    private let material: SymmetricKey
    /// Seals record envelopes (through a per-envelope subkey, see `Envelope`).
    let sealingKey: SymmetricKey
    /// Names records for the transport (`opaqueName(for:)`).
    let namingKey: SymmetricKey
    /// Authenticates the key-check record.
    let checkKey: SymmetricKey
    /// The pre-shared key for nearby connections.
    let nearbyKey: SymmetricKey
    public let id: SyncKeyID
    public let fingerprint: KeyFingerprint

    /// A new random key.
    public static func generate() -> SyncKey {
        SyncKey(material: SymmetricKey(size: .bits256))
    }

    /// The key as stored in the Keychain or received when pairing. Throws unless it is
    /// exactly 32 bytes.
    public init(rawRepresentation: some ContiguousBytes) throws {
        let material = SymmetricKey(data: rawRepresentation)
        guard material.bitCount == Self.byteCount * 8 else { throw SyncKeyError.invalidKeyLength }
        self.init(material: material)
    }

    private init(material: SymmetricKey) {
        self.material = material
        func derive(_ label: String) -> SymmetricKey {
            HKDF<SHA256>.deriveKey(
                inputKeyMaterial: material, salt: Label.keySalt, info: Label.info(label), outputByteCount: 32)
        }
        sealingKey = derive("seal")
        namingKey = derive("name")
        checkKey = derive("key-check")
        nearbyKey = derive("nearby-psk")
        let identity = derive("fingerprint").data
        id = SyncKeyID(bytes: identity.prefix(SyncKeyID.byteCount))!
        fingerprint = KeyFingerprint(material: identity.suffix(from: SyncKeyID.byteCount))
    }

    /// The raw key, for the Keychain and for pairing. Handle with care.
    public var rawRepresentation: Data { material.data }

    /// The name a transport stores this record under: HMAC-SHA256 of its logical ID under
    /// the naming key, as 64 lowercase hex characters. The same record has the same name on
    /// every device with this key; the name reveals nothing about the record.
    public func opaqueName(for id: SyncRecordID) -> String {
        HMAC<SHA256>.authenticationCode(for: Label.info("name") + Data(id.rawValue.utf8), using: namingKey)
            .hexString
    }

    /// Whether `name` has the form of an opaque name: 64 lowercase hex characters.
    public static func isOpaqueName(_ name: String) -> Bool {
        name.utf8.count == 64
            && name.utf8.allSatisfy {
                (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0)
                    || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains($0)
            }
    }

    /// The TLS 1.3 pre-shared key for nearby connections between devices with this key.
    public var nearbyPreSharedKey: Data { nearbyKey.data }

    /// The PSK identity, which TLS sends in the clear when connecting: the same for every
    /// key, so it names neither the person nor the device (the key ID would let anyone on
    /// the network follow one person's devices from place to place). The key itself
    /// decides who can connect.
    public var nearbyPreSharedKeyIdentity: Data { Data("madegood-sync-v1".utf8) }
}

extension SyncKey: Equatable {
    /// Keys are equal when their IDs are: the ID is a 128-bit hash of the key.
    public static func == (a: SyncKey, b: SyncKey) -> Bool { a.id == b.id }
}

public enum SyncKeyError: Error, Equatable, Sendable {
    case invalidKeyLength
}

/// What both screens show when pairing, so the person can check both devices hold the same
/// key: 24 digits in groups of four. Derived from the key; reveals nothing usable about it.
public struct KeyFingerprint: Hashable, Sendable, CustomStringConvertible {
    public let groups: [String]

    init(material: Data) {
        // Two 48-bit halves, each shown as 12 decimal digits (a slight bias toward low
        // digits, irrelevant for a visual check of about 80 bits).
        let bytes = [UInt8](material.prefix(12))
        func digits(_ slice: ArraySlice<UInt8>) -> String {
            let value = slice.reduce(UInt64(0)) { $0 << 8 | UInt64($1) } % 1_000_000_000_000
            let text = String(value)
            return String(repeating: "0", count: 12 - text.count) + text
        }
        let all = digits(bytes[0..<6]) + digits(bytes[6..<12])
        groups = stride(from: 0, to: all.count, by: 4).map { offset in
            let start = all.index(all.startIndex, offsetBy: offset)
            return String(all[start..<all.index(start, offsetBy: 4)])
        }
    }

    public var description: String { groups.joined(separator: " ") }
}

/// Domain-separation labels. Changing any of them changes every derived key: that is a new
/// envelope version, not an edit.
enum Label {
    static let keySalt = Data("MadeGood sync v1".utf8)

    static func info(_ use: String) -> Data { Data("madegood.sync.v1.\(use)".utf8) }
}

extension SymmetricKey {
    var data: Data { withUnsafeBytes { Data($0) } }
}

extension Sequence where Element == UInt8 {
    var hexString: String {
        let digits = Array("0123456789abcdef".utf8)
        var out = [UInt8]()
        for byte in self {
            out.append(digits[Int(byte >> 4)])
            out.append(digits[Int(byte & 0x0f)])
        }
        return String(decoding: out, as: UTF8.self)
    }
}

extension Data {
    /// Parses lowercase or uppercase hex with an even number of digits.
    init?(hex: String) {
        let utf8 = Array(hex.utf8)
        guard utf8.count.isMultiple(of: 2) else { return nil }
        func nibble(_ c: UInt8) -> UInt8? {
            switch c {
            case UInt8(ascii: "0")...UInt8(ascii: "9"): c - UInt8(ascii: "0")
            case UInt8(ascii: "a")...UInt8(ascii: "f"): c - UInt8(ascii: "a") + 10
            case UInt8(ascii: "A")...UInt8(ascii: "F"): c - UInt8(ascii: "A") + 10
            default: nil
            }
        }
        var bytes = [UInt8]()
        bytes.reserveCapacity(utf8.count / 2)
        for i in stride(from: 0, to: utf8.count, by: 2) {
            guard let high = nibble(utf8[i]), let low = nibble(utf8[i + 1]) else { return nil }
            bytes.append(high << 4 | low)
        }
        self.init(bytes)
    }
}
