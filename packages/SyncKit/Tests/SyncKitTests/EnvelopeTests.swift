import Foundation
import Testing

@testable import SyncKit

/// The sealed envelope (docs/PLAN.md §7, Encryption): round trips, and every way a transport
/// could alter what it stores being detected.
@Suite struct EnvelopeTests {
    let key = Fixture.key
    let session = UUID(uuidString: "6F1C1D52-3C2B-4D7E-9A51-0B8E3F6C2A10")!
    let other = UUID(uuidString: "0B7A9E44-8F12-4C63-B5D1-7A2E9C4F8B33")!

    func record(_ body: SyncRecord.Body, revision: Int64 = 1_700_000_000_000, device: String = "device-a")
        -> SyncRecord
    {
        SyncRecord(
            id: SyncRecordID(.sessionDetails, session), stamp: .init(revision: revision, device: device), body: body)
    }

    // MARK: Round trips

    @Test(arguments: [
        0, 1, 1000, Envelope.chunkSize - 1, Envelope.chunkSize, Envelope.chunkSize + 1,
        2 * Envelope.chunkSize + 512 * 1024,
    ])
    func roundTripsAcrossChunkBoundaries(length: Int) throws {
        let body = Fixture.bytes(length)
        let original = record(.data(body))
        let sealed = try Envelope.seal(original, with: key)
        #expect(sealed.name == key.opaqueName(for: original.id))
        #expect(sealed.keyID == key.id)
        let chunks = max(1, (length + Envelope.chunkSize - 1) / Envelope.chunkSize)
        #expect(sealed.envelope.count == Envelope.prefixLength + headerBoxLength(sealed) + chunks * 28 + length)
        #expect(try Envelope.open(sealed.envelope, named: sealed.name, with: key) == original)
    }

    /// The length known before sealing is the length sealing writes.
    @Test(arguments: [0, 1, 1000, Envelope.chunkSize, Envelope.chunkSize + 1, 2 * Envelope.chunkSize + 7])
    func sealedLengthIsKnownBeforeSealing(bodyLength: Int) throws {
        let data = record(.data(Data(repeating: 9, count: bodyLength)), device: "device-é")
        #expect(
            try Envelope.seal(data, with: key).envelope.count
                == Envelope.sealedLength(id: data.id, stamp: data.stamp, bodyLength: bodyLength))
        let tombstone = record(.tombstone)
        #expect(
            try Envelope.seal(tombstone, with: key).envelope.count
                == Envelope.sealedLength(id: tombstone.id, stamp: tombstone.stamp, bodyLength: 0))
    }

    @Test func roundTripsATombstone() throws {
        let tombstone = record(.tombstone)
        let sealed = try Envelope.seal(tombstone, with: key)
        let opened = try Envelope.open(sealed.envelope, named: sealed.name, with: key)
        #expect(opened == tombstone)
        #expect(opened.isTombstone)
        // An empty data record is not a tombstone.
        let empty = try Envelope.seal(record(.data(Data())), with: key)
        #expect(try Envelope.open(empty.envelope, named: empty.name, with: key).body == .data(Data()))
    }

    @Test func sealingTwiceGivesDifferentCiphertext() throws {
        let original = record(.data(Fixture.bytes(300)))
        let a = try Envelope.seal(original, with: key)
        let b = try Envelope.seal(original, with: key)
        #expect(a.name == b.name)
        #expect(a.envelope != b.envelope)
    }

    @Test func revealsNothingButTheKeyIDAndSize() throws {
        let marker = Data("Sunset paddle with Alex near the harbour".utf8)
        let device = "phone-of-a-very-identifiable-person"
        let sealed = try Envelope.seal(record(.data(marker), device: device), with: key)
        let id = SyncRecordID(.sessionDetails, session)
        for secret in [marker, Data(device.utf8), Data(id.rawValue.utf8), Data(session.uuidString.utf8)] {
            #expect(sealed.envelope.range(of: secret) == nil)
            #expect(sealed.name.range(of: String(decoding: secret, as: UTF8.self)) == nil)
        }
        #expect(sealed.name.count == 64)
        #expect(sealed.name.allSatisfy { $0.isHexDigit && !$0.isUppercase })
    }

    @Test func sealedEnvelopeFromAnotherPlatformStillOpens() throws {
        // Sealed once on macOS (CryptoKit). Linux CI opens it with swift-crypto, so a format
        // or derivation difference between the two fails here.
        let envelope = Data(hex: Fixture.portableEnvelopeHex)!
        let opened = try Envelope.open(envelope, named: Fixture.portableEnvelopeName, with: key)
        #expect(opened.id == SyncRecordID(.sessionTrim, Fixture.portableSession))
        #expect(opened.stamp == SyncStamp(revision: 1_765_000_000_123, device: "device-a"))
        #expect(opened.body == .data(Data("portable".utf8)))
    }

    // MARK: Tampering

    @Test func everyAlteredByteIsDetected() throws {
        // Small chunks so the envelope has several, and every byte can be tried.
        let sealed = try Envelope.seal(record(.data(Fixture.bytes(200))), with: key, chunkSize: 64)
        for offset in 0..<sealed.envelope.count {
            var altered = sealed.envelope
            altered[offset] ^= 0x01
            #expect(throws: (any Error).self, "byte \(offset)") {
                try Envelope.open(altered, named: sealed.name, with: key)
            }
        }
    }

    @Test func tamperedHeaderOrChunkFailsAuthentication() throws {
        let sealed = try Envelope.seal(record(.data(Fixture.bytes(2000))), with: key)
        let headerByte = Envelope.prefixLength + 20
        let chunkByte = sealed.envelope.count - 100
        let tagByte = sealed.envelope.count - 1
        for offset in [headerByte, chunkByte, tagByte] {
            var altered = sealed.envelope
            altered[offset] ^= 0x80
            #expect(throws: EnvelopeError.authenticationFailed) {
                try Envelope.open(altered, named: sealed.name, with: key)
            }
        }
    }

    // MARK: Truncation and extension

    @Test func truncationIsDetected() throws {
        let sealed = try Envelope.seal(record(.data(Fixture.bytes(200))), with: key, chunkSize: 64)
        let chunks = 4  // 64 + 64 + 64 + 8
        let lastChunk = 8 + 28
        // Drop the final chunk: the header's chunk count no longer matches.
        let withoutLast = sealed.envelope.prefix(sealed.envelope.count - lastChunk)
        #expect(throws: EnvelopeError.truncated) { try Envelope.open(withoutLast, named: sealed.name, with: key) }
        // Cut anywhere.
        for cut in [1, 5, 27, 28, 29, sealed.envelope.count - Envelope.prefixLength - 1] {
            #expect(throws: (any Error).self) {
                try Envelope.open(sealed.envelope.prefix(sealed.envelope.count - cut), named: sealed.name, with: key)
            }
        }
        #expect(chunks == 4)
    }

    @Test func droppingAChunkAndMarkingTheRestFinalFails() throws {
        // Make a 2-chunk envelope look like a 1-chunk one by re-sealing nothing: the header
        // still says 2 chunks, and the first chunk's AAD says "not final".
        let sealed = try Envelope.seal(record(.data(Fixture.bytes(100))), with: key, chunkSize: 64)
        let firstChunkEnd = Envelope.prefixLength + headerBoxLength(sealed) + 64 + 28
        #expect(throws: EnvelopeError.truncated) {
            try Envelope.open(sealed.envelope.prefix(firstChunkEnd), named: sealed.name, with: key)
        }
    }

    @Test func extraBytesAreRejected() throws {
        let sealed = try Envelope.seal(record(.data(Fixture.bytes(100))), with: key)
        #expect(throws: EnvelopeError.malformed) {
            try Envelope.open(sealed.envelope + Data([0]), named: sealed.name, with: key)
        }
        // Appending a whole extra chunk from another envelope of the same record.
        let other = try Envelope.seal(record(.data(Fixture.bytes(100))), with: key)
        #expect(throws: EnvelopeError.malformed) {
            try Envelope.open(sealed.envelope + other.envelope.suffix(128), named: sealed.name, with: key)
        }
    }

    // MARK: Reordering and splicing

    @Test func reorderedChunksFail() throws {
        let sealed = try Envelope.seal(record(.data(Fixture.bytes(192))), with: key, chunkSize: 64)
        let start = Envelope.prefixLength + headerBoxLength(sealed)
        let box = 64 + 28
        var chunks = (0..<3).map { sealed.envelope[(start + $0 * box)..<(start + ($0 + 1) * box)] }
        chunks.swapAt(0, 1)
        let swapped = sealed.envelope.prefix(start) + chunks.reduce(Data(), +)
        #expect(swapped.count == sealed.envelope.count)
        #expect(throws: EnvelopeError.authenticationFailed) {
            try Envelope.open(swapped, named: sealed.name, with: key)
        }
    }

    @Test func chunksFromAnotherVersionOfTheSameRecordFail() throws {
        let v1 = try Envelope.seal(record(.data(Fixture.bytes(128)), revision: 1), with: key, chunkSize: 64)
        let v2 = try Envelope.seal(record(.data(Fixture.bytes(128)), revision: 2), with: key, chunkSize: 64)
        let start1 = Envelope.prefixLength + headerBoxLength(v1)
        let start2 = Envelope.prefixLength + headerBoxLength(v2)
        // v2's header with v1's chunks.
        let spliced = v2.envelope.prefix(start2) + v1.envelope.suffix(from: start1)
        #expect(throws: EnvelopeError.authenticationFailed) {
            try Envelope.open(spliced, named: v2.name, with: key)
        }
    }

    @Test func anEnvelopeReplayedUnderAnotherRecordsNameFails() throws {
        let a = try Envelope.seal(record(.data(Fixture.bytes(50))), with: key)
        let bName = key.opaqueName(for: SyncRecordID(.sessionDetails, other))
        #expect(throws: EnvelopeError.authenticationFailed) {
            try Envelope.open(a.envelope, named: bName, with: key)
        }
    }

    @Test func aHeaderBoxCanNotPassAsAChunk() throws {
        // The header and chunk keys differ, and their AAD carries a different role byte.
        let sealed = try Envelope.seal(record(.data(Data())), with: key)
        let headerLength = headerBoxLength(sealed)
        let header = sealed.envelope[Envelope.prefixLength..<(Envelope.prefixLength + headerLength)]
        let forged = sealed.envelope.prefix(Envelope.prefixLength + headerLength) + header
        #expect(throws: (any Error).self) { try Envelope.open(forged, named: sealed.name, with: key) }
    }

    // MARK: Rollback

    @Test func anOlderVersionIsRefusedByTheLedger() throws {
        var ledger = SyncLedger(device: "device-b")
        let id = SyncRecordID(.sessionDetails, session)
        let new = try Envelope.seal(record(.data(Data("new".utf8)), revision: 2000), with: key)
        let old = try Envelope.seal(record(.data(Data("old".utf8)), revision: 1000), with: key)
        let opened = try Envelope.open(new.envelope, named: new.name, with: key)
        #expect(ledger.decide(incoming: opened.stamp, for: id, now: T) == .apply)
        ledger.commit(opened.stamp, isTombstone: false, for: id, now: T)
        // The transport serves the older envelope again: authentic, but refused.
        let rolledBack = try Envelope.open(old.envelope, named: old.name, with: key)
        #expect(ledger.decide(incoming: rolledBack.stamp, for: id, now: T) == .keepLocal)
        ledger.commit(rolledBack.stamp, isTombstone: false, for: id, now: T)
        #expect(ledger.entry(for: id)?.stamp.revision == 2000)
    }

    @Test func aDeletedRecordCanNotBeRolledBackToLife() throws {
        var ledger = SyncLedger(device: "device-b")
        let id = SyncRecordID(.sessionDetails, session)
        let alive = try Envelope.open(
            try Envelope.seal(record(.data(Data("x".utf8)), revision: 1000), with: key).envelope,
            named: key.opaqueName(for: id), with: key)
        let deleted = try Envelope.open(
            try Envelope.seal(record(.tombstone, revision: 2000), with: key).envelope,
            named: key.opaqueName(for: id), with: key)
        #expect(ledger.decide(incoming: deleted.stamp, for: id, now: T) == .apply)
        ledger.commit(deleted.stamp, isTombstone: true, for: id, now: T)
        #expect(ledger.decide(incoming: alive.stamp, for: id, now: T) == .keepLocal)
    }

    // MARK: Keys

    @Test func theWrongKeyIsNamedNotTried() throws {
        let sealed = try Envelope.seal(record(.data(Fixture.bytes(10))), with: key)
        let otherKey = SyncKey.generate()
        #expect(throws: EnvelopeError.wrongKey(key.id)) {
            try Envelope.open(sealed.envelope, named: sealed.name, with: otherKey)
        }
        #expect(try Envelope.keyID(of: sealed.envelope) == key.id)
    }

    @Test func aForgedKeyIDStillFailsAuthentication() throws {
        let otherKey = SyncKey.generate()
        var forged = try Envelope.seal(record(.data(Fixture.bytes(10))), with: key).envelope
        forged.replaceSubrange(5..<21, with: otherKey.id.bytes)
        #expect(throws: EnvelopeError.authenticationFailed) {
            try Envelope.open(
                forged, named: otherKey.opaqueName(for: SyncRecordID(.sessionDetails, session)), with: otherKey)
        }
    }

    @Test func formatErrorsAreReported() throws {
        let sealed = try Envelope.seal(record(.data(Data())), with: key)
        #expect(throws: EnvelopeError.notAnEnvelope) {
            try Envelope.open(Data("nope".utf8), named: sealed.name, with: key)
        }
        #expect(throws: EnvelopeError.notAnEnvelope) { try Envelope.open(Data(), named: sealed.name, with: key) }
        var future = sealed.envelope
        future[4] = 2
        #expect(throws: EnvelopeError.unsupportedVersion(2)) {
            try Envelope.open(future, named: sealed.name, with: key)
        }
        #expect(throws: EnvelopeError.truncated) {
            try Envelope.open(sealed.envelope.prefix(Envelope.prefixLength - 1), named: sealed.name, with: key)
        }
        var hugeHeader = sealed.envelope
        hugeHeader.replaceSubrange(53..<57, with: [0xff, 0xff, 0xff, 0xff])
        #expect(throws: EnvelopeError.malformed) { try Envelope.open(hugeHeader, named: sealed.name, with: key) }
    }

    /// Review of #338: a name from the transport longer than a 16-bit length crashed while
    /// building the header's AAD. Any name not in opaque-name form is now refused first.
    @Test func malformedNamesFromTheTransportAreRefused() throws {
        let sealed = try Envelope.seal(record(.data(Data())), with: key)
        for name in [String(repeating: "a", count: 70_000), "", sealed.name.uppercased(), KeyCheck.recordName] {
            #expect(throws: EnvelopeError.nameMismatch) { try Envelope.open(sealed.envelope, named: name, with: key) }
        }
    }

    @Test func unencodableStampsAreRefused() {
        for stamp in [
            SyncStamp(revision: -1, device: "a"), SyncStamp(revision: 1, device: ""),
            SyncStamp(revision: 1, device: String(repeating: "x", count: 256)),
        ] {
            #expect(throws: EnvelopeError.invalidRecord) {
                try Envelope.seal(SyncRecord(id: .settings, stamp: stamp, body: .tombstone), with: key)
            }
        }
    }

    private func headerBoxLength(_ sealed: SealedRecord) -> Int {
        let bytes = sealed.envelope
        let at = bytes.startIndex + Envelope.prefixLength - 4
        return bytes[at..<at + 4].reduce(0) { $0 << 8 | Int($1) }
    }
}

/// Regression: `ByteReader.u8()` indexed its slice at 0, so reading a byte anywhere past the
/// start of the buffer crashed instead of returning it.
@Suite struct ByteReaderTests {
    @Test func readsEveryFieldAtAnyOffset() throws {
        var writer = ByteWriter()
        writer.u8(7)
        writer.u16(0x0102)
        writer.u8(9)
        writer.i64(-2)
        writer.string("héllo")
        writer.u8(0xff)
        var reader = ByteReader(writer.data)
        #expect(try reader.u8() == 7)
        #expect(try reader.u16() == 0x0102)
        #expect(try reader.u8() == 9)
        #expect(try reader.i64() == -2)
        #expect(try reader.string() == "héllo")
        #expect(try reader.u8() == 0xff)
        #expect(reader.remaining == 0)
        #expect(throws: EnvelopeError.truncated) { try reader.u8() }
    }

    @Test func invalidUTF8IsMalformed() {
        var reader = ByteReader(Data([0, 2, 0xc3, 0x28]))
        #expect(throws: EnvelopeError.malformed) { try reader.string() }
    }
}
