import Foundation

#if canImport(CryptoKit)
    import CryptoKit
#else
    import Crypto
#endif

/// A record sealed for a transport: the only form in which a record leaves the device.
public struct SealedRecord: Equatable, Sendable {
    /// The opaque name to store it under (`SyncKey.opaqueName(for:)`).
    public let name: String
    /// The key that sealed it (also in the envelope, in the clear).
    public let keyID: SyncKeyID
    public let envelope: Data
}

public enum EnvelopeError: Error, Equatable, Sendable {
    /// Not an envelope at all (wrong magic bytes).
    case notAnEnvelope
    /// An envelope format this build can't read.
    case unsupportedVersion(UInt8)
    /// Sealed under another sync key, named by its ID.
    case wrongKey(SyncKeyID)
    /// Shorter than its header says.
    case truncated
    /// Longer than its header says, or internally inconsistent.
    case malformed
    /// A header or chunk failed AES-GCM authentication: tampered, reordered, spliced from
    /// another envelope, or presented under another record's name.
    case authenticationFailed
    /// The envelope opened, but belongs to another record than the name it came under.
    case nameMismatch
    /// The record can't be sealed (a stamp with a negative revision or a device ID that is
    /// empty or longer than 255 bytes).
    case invalidRecord
}

/// The envelope format, version 1 (docs/formats.md, Sync envelope).
///
/// ```
/// "MGSE" | version (1) | key ID (16) | salt (32) | header length (u32) | header box | chunk boxes
/// ```
///
/// Every box is AES-256-GCM, written as nonce (12, random) | ciphertext | tag (16). The
/// header and chunks use their own keys, derived with HKDF-SHA256 from the sealing key and
/// the envelope's random salt, so each envelope is sealed under fresh keys.
///
/// - The **header** holds the logical ID, stamp, body kind, plaintext length, chunk size and
///   chunk count. Its authenticated data binds the format, key ID, salt and the record's
///   opaque name, so it can't be moved to another name or downgraded.
/// - **Chunks** hold the plaintext in 1 MiB pieces (the last may be shorter; an empty body
///   is one empty chunk). Each chunk's authenticated data binds the format, key ID, logical
///   ID, stamp, chunk index and final-chunk flag, so chunks can't be reordered, dropped,
///   replayed into another record or version, or spliced between envelopes.
///
/// The transport sees the key ID, the opaque name and the envelope's size: never the
/// logical ID, stamp, kind or content.
public enum Envelope {
    public static let version: UInt8 = 1
    /// Plaintext bytes per chunk.
    public static let chunkSize = 1 << 20

    static let magic = Data("MGSE".utf8)
    static let saltByteCount = 32
    static let boxOverhead = 12 + 16
    static let headerFormat: UInt8 = 1
    static let maximumHeaderBoxLength = 4096
    /// The fixed-size part before the header box: magic, version, key ID, salt, header length.
    static let prefixLength = 4 + 1 + SyncKeyID.byteCount + saltByteCount + 4

    private enum BodyKind: UInt8 {
        case data = 0
        case tombstone = 1
    }

    /// Seals `record` under `key`. Throws `EnvelopeError.invalidRecord` for a stamp that
    /// can't be encoded.
    public static func seal(_ record: SyncRecord, with key: SyncKey) throws -> SealedRecord {
        try seal(record, with: key, chunkSize: chunkSize)
    }

    /// `chunkSize` is a parameter so tests can exercise many chunks cheaply. Version 1
    /// writers always use `Envelope.chunkSize`.
    static func seal(_ record: SyncRecord, with key: SyncKey, chunkSize: Int) throws -> SealedRecord {
        guard record.stamp.isEncodable, chunkSize > 0, chunkSize <= Self.chunkSize else {
            throw EnvelopeError.invalidRecord
        }
        let body: Data
        let kind: BodyKind
        switch record.body {
        case .data(let data): (body, kind) = (data, .data)
        case .tombstone: (body, kind) = (Data(), .tombstone)
        }
        let chunkCount = max(1, (body.count + chunkSize - 1) / chunkSize)
        guard chunkCount <= Int(UInt32.max) else { throw EnvelopeError.invalidRecord }

        let name = key.opaqueName(for: record.id)
        var salt = [UInt8](repeating: 0, count: saltByteCount)
        var generator = SystemRandomNumberGenerator()
        for i in salt.indices { salt[i] = generator.next() }
        let keys = EnvelopeKeys(key: key, salt: salt)

        var header = ByteWriter()
        header.u8(headerFormat)
        header.string(record.id.rawValue)
        header.i64(record.stamp.revision)
        header.string(record.stamp.device)
        header.u8(kind.rawValue)
        header.u64(UInt64(body.count))
        header.u32(UInt32(chunkSize))
        header.u32(UInt32(chunkCount))
        let headerBox = try box(
            header.data, key: keys.header, authenticating: headerAAD(keyID: key.id, salt: salt, name: name))

        var out = Data(capacity: prefixLength + headerBox.count + body.count + chunkCount * boxOverhead)
        out.append(magic)
        out.append(version)
        out.append(key.id.bytes)
        out.append(contentsOf: salt)
        var length = ByteWriter()
        length.u32(UInt32(headerBox.count))
        out.append(length.data)
        out.append(headerBox)

        let chunkPrefix = chunkAADPrefix(keyID: key.id, record: record.id, stamp: record.stamp)
        for index in 0..<chunkCount {
            let start = body.startIndex + index * chunkSize
            let piece = body[start..<min(start + chunkSize, body.endIndex)]
            let aad = chunkAAD(prefix: chunkPrefix, index: index, isFinal: index == chunkCount - 1)
            out.append(try box(piece, key: keys.chunk, authenticating: aad))
        }
        return SealedRecord(name: name, keyID: key.id, envelope: out)
    }

    /// The length of the envelope `seal` writes for a record with this ID and stamp and a body
    /// of `bodyLength` bytes (0 for a tombstone). The layout fixes it, so a transport can tell
    /// a record is too large for it before reading the body.
    public static func sealedLength(id: SyncRecordID, stamp: SyncStamp, bodyLength: Int) -> Int {
        let chunkCount = max(1, (bodyLength + chunkSize - 1) / chunkSize)
        // Format, record ID, revision, device, body kind, plaintext length, chunk size and count.
        let header = 1 + 2 + id.rawValue.utf8.count + 8 + 2 + stamp.device.utf8.count + 1 + 8 + 4 + 4
        return prefixLength + header + boxOverhead + bodyLength + chunkCount * boxOverhead
    }

    /// The ID of the key that sealed `envelope`, to pick the key to open it with.
    public static func keyID(of envelope: Data) throws -> SyncKeyID {
        var reader = ByteReader(envelope.prefix(prefixLength))
        return try readPrefix(&reader).keyID
    }

    /// Opens an envelope that the transport delivered under `name`. Checks, in order: the
    /// format, the key, the header's authenticity (bound to `name`), that the envelope is
    /// exactly as long as the header says, every chunk's authenticity and position, and that
    /// the record inside really has that name.
    ///
    /// Opening proves the record is authentic, not that it is current: merge its stamp with
    /// `SyncLedger.decide`, which refuses older (rolled-back) versions.
    public static func open(_ envelope: Data, named name: String, with key: SyncKey) throws -> SyncRecord {
        // The name comes from the transport: check its form before it goes into any AAD.
        guard SyncKey.isOpaqueName(name) else { throw EnvelopeError.nameMismatch }
        var reader = ByteReader(envelope.prefix(prefixLength))
        let prefix = try readPrefix(&reader)
        guard prefix.keyID == key.id else { throw EnvelopeError.wrongKey(prefix.keyID) }
        guard prefix.headerLength >= boxOverhead, prefix.headerLength <= maximumHeaderBoxLength else {
            throw EnvelopeError.malformed
        }
        let headerStart = envelope.startIndex + prefixLength
        guard envelope.count >= prefixLength + prefix.headerLength else { throw EnvelopeError.truncated }
        let keys = EnvelopeKeys(key: key, salt: prefix.salt)
        let headerPlain = try unbox(
            envelope[headerStart..<headerStart + prefix.headerLength], key: keys.header,
            authenticating: headerAAD(keyID: key.id, salt: prefix.salt, name: name))

        // The header is authentic from here on: only a holder of the key could have made it.
        var header = ByteReader(headerPlain)
        guard try header.u8() == headerFormat else { throw EnvelopeError.malformed }
        guard let id = SyncRecordID(rawValue: try header.string()) else { throw EnvelopeError.malformed }
        let stamp = SyncStamp(revision: try header.i64(), device: try header.string())
        guard stamp.isEncodable, let kind = BodyKind(rawValue: try header.u8()) else {
            throw EnvelopeError.malformed
        }
        let plainLength = try header.u64()
        let chunkSize = Int(try header.u32())
        let chunkCount = Int(try header.u32())
        guard header.remaining == 0, chunkSize > 0, chunkSize <= Self.chunkSize,
            plainLength <= UInt64(Int.max / 2),
            chunkCount == max(1, (Int(plainLength) + chunkSize - 1) / chunkSize),
            kind == .data || plainLength == 0
        else { throw EnvelopeError.malformed }
        guard key.opaqueName(for: id) == name else { throw EnvelopeError.nameMismatch }

        // Every chunk is full except the last, so the exact length is known before decrypting.
        let lastLength = Int(plainLength) - (chunkCount - 1) * chunkSize
        let expected = prefixLength + prefix.headerLength + chunkCount * boxOverhead + Int(plainLength)
        guard envelope.count >= expected else { throw EnvelopeError.truncated }
        guard envelope.count == expected else { throw EnvelopeError.malformed }

        var body = Data(capacity: Int(plainLength))
        let chunkPrefix = chunkAADPrefix(keyID: key.id, record: id, stamp: stamp)
        var offset = headerStart + prefix.headerLength
        for index in 0..<chunkCount {
            let isFinal = index == chunkCount - 1
            let boxLength = (isFinal ? lastLength : chunkSize) + boxOverhead
            body.append(
                try unbox(
                    envelope[offset..<offset + boxLength], key: keys.chunk,
                    authenticating: chunkAAD(prefix: chunkPrefix, index: index, isFinal: isFinal)))
            offset += boxLength
        }
        return SyncRecord(id: id, stamp: stamp, body: kind == .tombstone ? .tombstone : .data(body))
    }

    // MARK: Parts

    private struct EnvelopeKeys {
        let header: SymmetricKey
        let chunk: SymmetricKey

        init(key: SyncKey, salt: [UInt8]) {
            func derive(_ use: String) -> SymmetricKey {
                HKDF<SHA256>.deriveKey(
                    inputKeyMaterial: key.sealingKey, salt: salt, info: Label.info(use), outputByteCount: 32)
            }
            header = derive("envelope.header")
            chunk = derive("envelope.chunk")
        }
    }

    private static func readPrefix(
        _ reader: inout ByteReader
    ) throws -> (keyID: SyncKeyID, salt: [UInt8], headerLength: Int) {
        guard reader.remaining >= magic.count, try reader.raw(magic.count) == magic else {
            throw EnvelopeError.notAnEnvelope
        }
        let version = try reader.u8()
        guard version == Self.version else { throw EnvelopeError.unsupportedVersion(version) }
        let keyID = SyncKeyID(bytes: try reader.raw(SyncKeyID.byteCount))!
        let salt = [UInt8](try reader.raw(saltByteCount))
        return (keyID, salt, Int(try reader.u32()))
    }

    private static func headerAAD(keyID: SyncKeyID, salt: [UInt8], name: String) -> Data {
        var aad = ByteWriter()
        aad.raw(magic)
        aad.u8(version)
        aad.u8(0)  // 0: header, so a header box can never pass as a chunk
        aad.raw(keyID.bytes)
        aad.raw(salt)
        aad.string(name)
        return aad.data
    }

    private static func chunkAADPrefix(keyID: SyncKeyID, record: SyncRecordID, stamp: SyncStamp) -> Data {
        var aad = ByteWriter()
        aad.raw(magic)
        aad.u8(version)
        aad.u8(1)  // 1: chunk
        aad.raw(keyID.bytes)
        aad.string(record.rawValue)
        aad.i64(stamp.revision)
        aad.string(stamp.device)
        return aad.data
    }

    private static func chunkAAD(prefix: Data, index: Int, isFinal: Bool) -> Data {
        var aad = ByteWriter()
        aad.raw(prefix)
        aad.u32(UInt32(index))
        aad.u8(isFinal ? 1 : 0)
        return aad.data
    }

    private static func box(_ plaintext: Data, key: SymmetricKey, authenticating aad: Data) throws -> Data {
        // A 12-byte random nonce always has a combined representation.
        try AES.GCM.seal(plaintext, using: key, nonce: AES.GCM.Nonce(), authenticating: aad).combined!
    }

    private static func unbox(_ combined: Data, key: SymmetricKey, authenticating aad: Data) throws -> Data {
        do {
            return try AES.GCM.open(AES.GCM.SealedBox(combined: combined), using: key, authenticating: aad)
        } catch {
            throw EnvelopeError.authenticationFailed
        }
    }
}
