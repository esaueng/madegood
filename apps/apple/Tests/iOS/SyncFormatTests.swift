import CloudKit
import Foundation
import Security
import SyncKit
import WaterKit
import XCTest

@testable import MadeGood

/// What iCloud sync stores in CloudKit, and the bodies and container it seals.
final class CloudKitRecordMappingTests: XCTestCase {
    private var assets: URL!
    private let zone = CloudKitRecordMapping.zoneID()

    override func setUpWithError() throws {
        assets = FileManager.default.temporaryDirectory.appendingPathComponent("SyncAssets-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: assets)
    }

    private func sealed(bodySize: Int) throws -> SealedRecord {
        try SealedRecordFixture.seal(bodySize: bodySize)
    }

    /// A sealed record carries its opaque name and the envelope, and nothing else: no
    /// dates, sizes, kinds or IDs as fields.
    func testASmallRecordHoldsOnlyTheOpaqueNameAndTheEnvelopeBytes() throws {
        let sealed = try sealed(bodySize: 1000)
        let record = try CloudKitRecordMapping.record(
            for: sealed, zoneID: zone, systemFields: nil, assetDirectory: assets)

        XCTAssertEqual(record.recordType, "SealedRecord")
        XCTAssertEqual(record.recordID.recordName, sealed.name)
        XCTAssertTrue(SyncKey.isOpaqueName(record.recordID.recordName))
        XCTAssertEqual(record.recordID.zoneID, zone)
        XCTAssertEqual(Set(record.allKeys()), ["envelope"])
        XCTAssertEqual(record["envelope"] as? Data, sealed.envelope)
        XCTAssertEqual(
            CloudKitRecordMapping.transportRecord(from: record),
            TransportRecord(name: sealed.name, envelope: sealed.envelope))
    }

    func testALargeRecordHoldsTheEnvelopeAsAnAssetOnly() throws {
        let sealed = try sealed(bodySize: 600 * 1024)
        XCTAssertGreaterThan(sealed.envelope.count, CloudKitRecordMapping.inlineLimit)
        let record = try CloudKitRecordMapping.record(
            for: sealed, zoneID: zone, systemFields: nil, assetDirectory: assets)

        XCTAssertEqual(Set(record.allKeys()), ["envelopeAsset"])
        let asset = try XCTUnwrap(record["envelopeAsset"] as? CKAsset)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(asset.fileURL)), sealed.envelope)
        XCTAssertEqual(
            CloudKitRecordMapping.transportRecord(from: record),
            TransportRecord(name: sealed.name, envelope: sealed.envelope))
    }

    /// Saving again from the last server version keeps its identity and still has one field,
    /// even when the envelope moves between bytes and asset.
    func testASavedVersionKeepsItsIdentityAndOneField() throws {
        let large = try sealed(bodySize: 600 * 1024)
        let first = try CloudKitRecordMapping.record(for: large, zoneID: zone, systemFields: nil, assetDirectory: assets)
        let fields = CloudKitRecordMapping.systemFields(of: first)
        // The same record, sealed again with a small body.
        let small = try XCTUnwrap(SealedRecordFixture.resealed(large))
        XCTAssertEqual(small.name, large.name)
        XCTAssertLessThanOrEqual(small.envelope.count, CloudKitRecordMapping.inlineLimit)
        let again = try CloudKitRecordMapping.record(
            for: small, zoneID: zone, systemFields: fields, assetDirectory: assets)

        XCTAssertEqual(again.recordID, first.recordID)
        XCTAssertEqual(again.recordType, "SealedRecord")
        XCTAssertEqual(Set(again.allKeys()), ["envelope"])
    }

    func testTheKeyCheckRecordHoldsOnlyTheCheck() throws {
        let check = KeyCheck(key: SyncKey.generate()).serialized
        let record = CloudKitRecordMapping.keyCheckRecord(check, zoneID: zone)

        XCTAssertEqual(record.recordID.recordName, "key-check")
        XCTAssertEqual(record.recordType, "KeyCheck")
        XCTAssertEqual(Set(record.allKeys()), ["check"])
        XCTAssertEqual(CloudKitRecordMapping.keyCheck(of: record), check)
        XCTAssertNil(CloudKitRecordMapping.transportRecord(from: record), "never opened as a sealed record")
    }

    func testRecordsOfAnotherTypeOrNameAreIgnored() {
        let other = CKRecord(recordType: "Other", recordID: CKRecord.ID(recordName: String(repeating: "a", count: 64), zoneID: zone))
        other["envelope"] = Data([1]) as NSData
        XCTAssertNil(CloudKitRecordMapping.transportRecord(from: other))
        let badName = CKRecord(recordType: "SealedRecord", recordID: CKRecord.ID(recordName: "session", zoneID: zone))
        badName["envelope"] = Data([1]) as NSData
        XCTAssertNil(CloudKitRecordMapping.transportRecord(from: badName))
    }
}

/// Sealed records of a chosen size, under one key, so a record can be sealed again.
private enum SealedRecordFixture {
    static let key = SyncKey.generate()
    static let id = SyncRecordID(.sessionRecording, UUID())

    static func seal(bodySize: Int) throws -> SealedRecord {
        try Envelope.seal(
            SyncRecord(
                id: id, stamp: SyncStamp(revision: 1_750_000_000_000, device: "device"),
                body: .data(Data((0..<bodySize).map { UInt8(truncatingIfNeeded: $0) }))),
            with: key)
    }

    static func resealed(_ sealed: SealedRecord) throws -> SealedRecord? {
        guard sealed.keyID == key.id else { return nil }
        return try seal(bodySize: 100)
    }
}

final class SyncBodiesTests: XCTestCase {
    private func files(_ track: String) -> [RecordingContainer.File] {
        [
            .init(name: "meta.json", data: Data("{\"v\":1}".utf8)),
            .init(name: "gps.ndjson", data: Data(track.utf8)),
            .init(name: RecordingStore.trackFileName, data: Data([0x1f, 0x8b])),
        ]
    }

    func testTheContainerIsDeterministicAndRoundTrips() throws {
        let packed = RecordingContainer.pack(files("a"))
        XCTAssertEqual(packed, RecordingContainer.pack(Array(files("a").reversed())), "file order doesn't matter")
        XCTAssertEqual(packed.prefix(5), Data("MGRC".utf8) + Data([1]))
        let unpacked = try RecordingContainer.unpack(packed)
        XCTAssertEqual(unpacked.map(\.name), ["gps.ndjson", "meta.json", "track.json.gz"])
        XCTAssertEqual(Set(unpacked.map(\.data)), Set(files("a").map(\.data)))
    }

    func testTheContainerRejectsWhatARecordingCantHold() throws {
        let packed = RecordingContainer.pack(files("a"))
        XCTAssertThrowsError(try RecordingContainer.unpack(packed + Data([0])))
        XCTAssertThrowsError(try RecordingContainer.unpack(packed.dropLast()))
        var wrongVersion = packed
        wrongVersion[4] = 2
        XCTAssertThrowsError(try RecordingContainer.unpack(wrongVersion)) { error in
            XCTAssertEqual(error as? RecordingContainer.Error, .unsupportedVersion(2))
        }
        // A name that could leave the folder, written by hand.
        var escape = Data("MGRC".utf8) + Data([1, 0, 1])
        let name = Data("../meta.json".utf8)
        escape += Data([UInt8(name.count)]) + name + Data(count: 8)
        XCTAssertThrowsError(try RecordingContainer.unpack(escape)) { error in
            XCTAssertEqual(error as? RecordingContainer.Error, .unexpectedFile)
        }
        // No meta.json.
        let noMeta = RecordingContainer.pack([.init(name: "gps.ndjson", data: Data())])
        XCTAssertThrowsError(try RecordingContainer.unpack(noMeta))
    }

    func testTheDerivedTrackIsNotPartOfTheRecordingsIdentity() {
        var other = files("a")
        other[2].data = Data([9, 9])
        XCTAssertTrue(RecordingContainer.sameRecording(files("a"), other))
        XCTAssertFalse(RecordingContainer.sameRecording(files("a"), files("b")))
    }

    func testTrimAndDetailsBodiesRoundTrip() throws {
        let trim = try SessionTrim(start: 1.25, end: 99.5, removing: [10...20])
        XCTAssertEqual(try SessionRecordBodies.decodeTrim(.data(SessionRecordBodies.encode(trim))), trim)
        XCTAssertEqual(try SessionRecordBodies.encode(nil as SessionTrim?), Data())
        XCTAssertNil(try SessionRecordBodies.decodeTrim(.data(Data())))
        XCTAssertNil(try SessionRecordBodies.decodeTrim(.tombstone))

        let details = SessionDetails(name: "Evening", notes: "Calm", windFromDegreesTrue: 270)
        XCTAssertEqual(try SessionRecordBodies.decodeDetails(.data(SessionRecordBodies.encode(details))), details)
        XCTAssertEqual(try SessionRecordBodies.encode(SessionDetails()), Data())
        XCTAssertNil(try SessionRecordBodies.decodeDetails(.data(Data())))

        XCTAssertThrowsError(try SessionRecordBodies.decodeDetails(.data(Data("{\"version\":2}".utf8))))
    }

    /// An incoming trim or details file the app can't read is skipped, never committed, and
    /// leaves what is there.
    func testAnUnreadableBodyIsSkipped() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SyncBodies-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = SessionSyncStorage(
            recordingsRoot: root.appendingPathComponent("Recordings"),
            recentlyDeleted: RecentlyDeleted(directory: root.appendingPathComponent("RecentlyDeleted")),
            trims: SessionTrimStore(directory: root.appendingPathComponent("Trims")),
            details: SessionDetailsStore(directory: root.appendingPathComponent("Details")),
            staging: root.appendingPathComponent("Incoming"), lock: NSLock())
        let session = UUID()
        try storage.details.save(SessionDetails(name: "Mine"), sessionId: session)
        let record = SyncRecord(
            id: .init(.sessionDetails, session), stamp: SyncStamp(revision: 5, device: "d"),
            body: .data(Data("{\"version\":2,\"name\":\"Theirs\"}".utf8)))
        XCTAssertEqual(try storage.apply(record, recordingIsGone: false), .skipped)
        XCTAssertEqual(try storage.details.load(sessionId: session)?.name, "Mine")
    }
}

final class SyncSettingsTests: XCTestCase {
    /// `-demoSync` only exists in Debug builds: a Release launch never shows a demo state.
    func testDemoSyncIsDebugOnly() {
        #if DEBUG
            XCTAssertEqual(SyncDemo.snapshot(arguments: ["MadeGood", "-demoSync", "waitingForKey"])?.status, .waitingForKey)
            XCTAssertEqual(SyncDemo.snapshot(arguments: ["MadeGood", "-demoSync", "removed"])?.notice, .removedFromICloud)
            XCTAssertFalse(SyncModel.syncs(arguments: ["MadeGood", "-demoSession"]))
            XCTAssertFalse(SyncModel.syncs(arguments: ["MadeGood", "-demoSync", "upToDate"]))
        #else
            XCTAssertNil(SyncDemo.snapshot(arguments: ["MadeGood", "-demoSync", "waitingForKey"]))
        #endif
        XCTAssertNil(SyncDemo.snapshot(arguments: ["MadeGood"]))
    }

    func testStatusText() {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        XCTAssertEqual(SyncText.status(.off, now: now), "Off")
        XCTAssertEqual(SyncText.status(.syncing(remaining: 1), now: now), "Syncing 1 change…")
        XCTAssertEqual(SyncText.status(.syncing(remaining: 4), now: now), "Syncing 4 changes…")
        XCTAssertEqual(
            SyncText.status(.waitingForKey, now: now), "Waiting for your sync key from iCloud Keychain")
        XCTAssertTrue(SyncText.status(.upToDate(lastSynced: now), now: now).hasPrefix("Up to date · synced "))
        XCTAssertEqual(SyncText.status(.problem(.quotaExceeded), now: now), "iCloud storage is full")
    }

    /// The fingerprint shown is 6 groups of 4 digits.
    func testTheFingerprintIsSixGroupsOfFourDigits() throws {
        let fingerprint = try XCTUnwrap(SyncDemo.fingerprint)
        let groups = fingerprint.split(separator: " ")
        XCTAssertEqual(groups.count, 6)
        XCTAssertTrue(groups.allSatisfy { $0.count == 4 && $0.allSatisfy(\.isNumber) })
    }
}

/// The sync key in the Keychain, under a test-only service. Skipped where the simulator's
/// test host can't use a synchronizable item (no keychain entitlement when ad hoc signed).
final class KeychainSyncKeyStoreTests: XCTestCase {
    private let store = KeychainSyncKeyStore(service: "app.madegood.sync-key.tests")

    override func tearDown() {
        store.removeAll()
    }

    func testKeysAreStoredByIDAndThePreferredComesFirst() throws {
        let first = SyncKey.generate()
        let second = SyncKey.generate()
        do {
            try store.save(first)
        } catch SyncKeyStoreError.keychain(let status) where status == errSecMissingEntitlement {
            throw XCTSkip("The test host has no keychain entitlement")
        }
        try store.save(second)
        try store.save(second)

        let all = try store.keys(preferring: first.id)
        XCTAssertEqual(all.map(\.id), [first.id, second.id])
        XCTAssertEqual(try store.keys(preferring: second.id).first?.id, second.id)
        XCTAssertEqual(all.first?.rawRepresentation, first.rawRepresentation)
    }

    func testMemoryStoreOrdersByPreferenceThenRecency() throws {
        let a = SyncKey.generate()
        let b = SyncKey.generate()
        let memory = MemorySyncKeyStore([a, b])
        XCTAssertEqual(try memory.keys(preferring: nil).map(\.id), [b.id, a.id])
        XCTAssertEqual(try memory.keys(preferring: a.id).map(\.id), [a.id, b.id])
    }
}
