import Foundation
import Testing

@testable import SyncKit

/// The sync key, its derived keys, the key-check record and pairing (docs/PLAN.md §7).
@Suite struct KeyTests {
    let key = Fixture.key

    @Test func derivationsAreStableAcrossPlatforms() {
        // Known answers for the fixed test key. CryptoKit (macOS) and swift-crypto (Linux)
        // must agree, or devices couldn't read each other's records.
        #expect(key.id.hex == Fixture.keyIDHex)
        #expect(key.fingerprint.description == Fixture.fingerprint)
        #expect(key.opaqueName(for: .settings) == Fixture.settingsName)
        #expect(key.nearbyPreSharedKey.hexString == Fixture.nearbyPSKHex)
    }

    @Test func derivedKeysAreSeparate() {
        let derived = [key.sealingKey.data, key.namingKey.data, key.checkKey.data, key.nearbyKey.data]
        #expect(Set(derived).count == 4)
        #expect(!derived.contains(key.rawRepresentation))
        #expect(derived.allSatisfy { $0.count == 32 })
    }

    @Test func keysRoundTripAndRejectWrongLengths() throws {
        let fresh = SyncKey.generate()
        let restored = try SyncKey(rawRepresentation: fresh.rawRepresentation)
        #expect(restored == fresh)
        #expect(restored.fingerprint == fresh.fingerprint)
        #expect(fresh != key)
        for length in [0, 16, 31, 33, 64] {
            #expect(throws: SyncKeyError.invalidKeyLength) { try SyncKey(rawRepresentation: Data(count: length)) }
        }
    }

    @Test func fingerprintsAreSixGroupsOfFourDigits() {
        for candidate in [key, SyncKey.generate(), SyncKey.generate()] {
            #expect(candidate.fingerprint.groups.count == 6)
            #expect(candidate.fingerprint.groups.allSatisfy { $0.count == 4 && $0.allSatisfy(\.isNumber) })
        }
        #expect(SyncKey.generate().fingerprint != SyncKey.generate().fingerprint)
    }

    @Test func opaqueNamesDependOnRecordAndKey() {
        let a = SyncRecordID(.sessionTrim, UUID())
        let b = SyncRecordID(.sessionDetails, a.entity!)
        #expect(key.opaqueName(for: a) == key.opaqueName(for: a))
        #expect(key.opaqueName(for: a) != key.opaqueName(for: b))
        #expect(key.opaqueName(for: a) != SyncKey.generate().opaqueName(for: a))
        #expect(key.opaqueName(for: a) != KeyCheck.recordName)
    }

    @Test func nearbyPSKIdentityNamesNeitherTheKeyNorTheDevice() {
        #expect(String(decoding: key.nearbyPreSharedKeyIdentity, as: UTF8.self) == "madegood-sync-v1")
        #expect(key.nearbyPreSharedKeyIdentity == SyncKey.generate().nearbyPreSharedKeyIdentity)
        #expect(key.nearbyPreSharedKey != SyncKey.generate().nearbyPreSharedKey)
    }

    // MARK: Key check

    @Test func theKeyCheckVerifiesOnlyItsKey() throws {
        let check = KeyCheck(key: key)
        #expect(check.keyID == key.id)
        #expect(check.verifies(key))
        #expect(!check.verifies(SyncKey.generate()))
        let restored = try KeyCheck(serialized: check.serialized)
        #expect(restored == check)
        #expect(check.serialized.count == 4 + 1 + 16 + 32)
        #expect(check.serialized.range(of: key.rawRepresentation) == nil)

        var tampered = check.serialized
        tampered[tampered.count - 1] ^= 1
        #expect(!(try KeyCheck(serialized: tampered)).verifies(key))
        #expect(throws: (any Error).self) { try KeyCheck(serialized: check.serialized + Data([0])) }
        #expect(throws: (any Error).self) { try KeyCheck(serialized: check.serialized.prefix(20)) }
    }

    @Test func resolvingWhichKeyWins() throws {
        let mine = SyncKey.generate()
        let theirs = SyncKey.generate()
        #expect(KeyCheck.resolve(available: [], zone: nil, pinned: nil) == .generate)
        #expect(KeyCheck.resolve(available: [mine], zone: nil, pinned: nil) == .publish(mine.id))
        #expect(KeyCheck.resolve(available: [mine], zone: KeyCheck(key: mine), pinned: nil) == .use(mine.id))
        // Two devices turned sync on at once and the other one's conditional save won.
        #expect(KeyCheck.resolve(available: [mine], zone: KeyCheck(key: theirs), pinned: nil) == .waitForKey(theirs.id))
        // The winner's key arrived through the iCloud Keychain beside ours.
        #expect(
            KeyCheck.resolve(available: [mine, theirs], zone: KeyCheck(key: theirs), pinned: nil) == .use(theirs.id))
        // A check naming our key but not made with it.
        var forged = KeyCheck(key: mine).serialized
        forged[forged.count - 3] ^= 0x40
        #expect(
            KeyCheck.resolve(available: [mine], zone: try KeyCheck(serialized: forged), pinned: nil) == .invalidCheck)
    }

    /// Review of #338: the transport saw a losing contender's check (a failed conditional
    /// save) and serves it later to a device that now holds both keys. The device stays on
    /// the key it synced with.
    @Test func aPinnedKeyIsNotReplacedOnTheZonesWord() {
        let winner = SyncKey.generate()
        let loser = SyncKey.generate()
        let both = [winner, loser]
        #expect(KeyCheck.resolve(available: both, zone: KeyCheck(key: winner), pinned: winner.id) == .use(winner.id))
        #expect(
            KeyCheck.resolve(available: both, zone: KeyCheck(key: loser), pinned: winner.id)
                == .keyChanged(from: winner.id, to: loser.id))
        // Without a pin (never synced yet) the zone decides.
        #expect(KeyCheck.resolve(available: both, zone: KeyCheck(key: loser), pinned: nil) == .use(loser.id))
        // Re-check of #338: confirming the change pins the confirmed key, so a third key
        // served afterwards needs confirming too.
        let third = SyncKey.generate()
        #expect(
            KeyCheck.resolve(available: both + [third], zone: KeyCheck(key: third), pinned: loser.id)
                == .keyChanged(from: loser.id, to: third.id))
        // The zone disappears: report it rather than upload everything again.
        #expect(KeyCheck.resolve(available: both, zone: nil, pinned: winner.id) == .zoneRemoved(winner.id))
    }

    @Test func opaqueNamesHaveOneForm() {
        #expect(SyncKey.isOpaqueName(key.opaqueName(for: .settings)))
        for bad in [
            "", KeyCheck.recordName, String(repeating: "A", count: 64), String(repeating: "a", count: 63),
            String(repeating: "a", count: 65), String(repeating: "g", count: 64),
        ] {
            #expect(!SyncKey.isOpaqueName(bad), "\(bad)")
        }
    }

    // MARK: Pairing

    @Test func pairingInvitationsRoundTripThroughTheQRCode() throws {
        let invitation = try PairingInvitation(service: "MadeGood pairing 7F3A")
        let payload = invitation.qrPayload
        #expect(payload.hasPrefix("madegood-pair:1:"))
        let scanned = try PairingInvitation(qrPayload: payload)
        #expect(scanned == invitation)
        #expect(scanned.preSharedKey == invitation.preSharedKey)
        // The QR code never contains the sync key or anything derived from it.
        #expect(payload.range(of: key.rawRepresentation.base64URL) == nil)
        #expect(try PairingInvitation(service: "x").preSharedKey != invitation.preSharedKey)
    }

    @Test func pairingTransfersTheKeyOnlyToTheInvitedDevice() throws {
        let invitation = try PairingInvitation(service: "MadeGood pairing")
        let sealed = try invitation.seal(key)
        let received = try PairingInvitation(qrPayload: invitation.qrPayload).open(sealed)
        #expect(received == key)
        #expect(received.fingerprint == key.fingerprint)
        #expect(sealed.range(of: key.rawRepresentation) == nil)

        let stranger = try PairingInvitation(service: "MadeGood pairing")
        #expect(throws: PairingError.authenticationFailed) { try stranger.open(sealed) }
        var tampered = sealed
        tampered[20] ^= 1
        #expect(throws: PairingError.authenticationFailed) { try invitation.open(tampered) }
    }

    @Test func malformedInvitationsAreRejected() {
        let secret = Data(count: 32).base64URL
        let service = Data("svc".utf8).base64URL
        for (payload, error) in [
            ("madegood-pair:2:\(secret):\(service)", PairingError.unsupportedVersion),
            ("madegood-pair:1:\(secret)", .invalidInvitation),
            ("other:1:\(secret):\(service)", .invalidInvitation),
            ("madegood-pair:1:\(Data(count: 16).base64URL):\(service)", .invalidInvitation),
            ("madegood-pair:1:\(secret):", .invalidInvitation),
            ("madegood-pair:1:\(secret):\(Data(String(repeating: "x", count: 64).utf8).base64URL)", .invalidInvitation),
            ("madegood-pair:1:\(secret)+:\(service)", .invalidInvitation),
        ] {
            #expect(throws: error, "\(payload)") { try PairingInvitation(qrPayload: payload) }
        }
    }
}

enum Fixture {
    /// A fixed key for known-answer tests: bytes 0x00 through 0x1f. Never a real key.
    static let key = try! SyncKey(rawRepresentation: Data(0..<32))

    static let keyIDHex = "1b9d72ebe49cc4e103db7d47b53df9ab"
    static let fingerprint = "2299 6151 8811 4642 2989 7380"
    static let settingsName = "5fe8128c62203ca5eb6efb788f2b8d18b19f4790b6baee6758a623214089b31c"
    static let nearbyPSKHex = "68fca1861722dbcb3b7477ec812d9b435c369625ff570a4145366671a4bbd165"

    static let portableSession = UUID(uuidString: "3D2C1B0A-0000-4000-8000-00000000C0DE")!
    static let portableEnvelopeName = "7131286e1b7cd8ed0f95c2b677e503d7436572696d71dcc87592acb648c53609"
    static let portableEnvelopeHex = """
        4d475345011b9d72ebe49cc4e103db7d47b53df9abc7c8a123a86d264faa8d600c9b1c7ee730a56a0813e315e4cfbb3e\
        09ac552480000000732dd70644eca2991294fecedba261e24a35885d7d6e58797efaead1460c17253093fb542113858b\
        ebdd347cf8a2d921a3a9f941cce0d4ab4a5fa6b931f6da29c2ce1e95144b1fc6346cc13767eefe1d3902d57f2b14f491\
        6e9d2537b0c33fb205afcf59fb5ed6bab47c28ece71889625ae15cc3112ae67d5060ee937749f8a388cebdbec38e79c0\
        377e304c2565cfb637055db940b9d5d9
        """

    /// Deterministic, non-repeating-looking bytes.
    static func bytes(_ count: Int) -> Data {
        var generator = SeededGenerator(seed: UInt64(count))
        return Data((0..<count).map { _ in UInt8(truncatingIfNeeded: generator.next()) })
    }
}
