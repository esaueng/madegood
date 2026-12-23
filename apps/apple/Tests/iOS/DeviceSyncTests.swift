import Foundation
import SyncKit
import WaterKit
import XCTest

@testable import MadeGood

/// Device sync end to end, with two (or three) simulated iPhones sharing an in-memory zone
/// in place of CloudKit (`FakeCloud`). Each phone has its own library, ledger and lock; they
/// share a key store when the test simulates the iCloud Keychain carrying the key.
final class DeviceSyncTests: XCTestCase {
    private var root: URL!
    private var cloud: FakeCloud!
    private var clock: TestClock!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("DeviceSync-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        cloud = FakeCloud()
        clock = TestClock(Date(timeIntervalSince1970: 1_750_000_000))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func phone(_ name: String, keys: MemorySyncKeyStore, retryBase: Duration = .seconds(3600)) -> Phone {
        Phone(directory: root.appendingPathComponent(name), cloud: cloud, keys: keys, clock: clock, retryBase: retryBase)
    }

    /// Two phones with one key store (the iCloud Keychain), both on and synced.
    private func twoSyncedPhones() async throws -> (Phone, Phone) {
        let keychain = MemorySyncKeyStore()
        let a = phone("A", keys: keychain)
        let b = phone("B", keys: keychain)
        await a.sync.turnOn()
        await b.sync.turnOn()
        return (a, b)
    }

    // MARK: Converging

    func testTwoPhonesConvergeOnCreateEditDeleteAndRecover() async throws {
        let keychain = MemorySyncKeyStore()
        let a = phone("A", keys: keychain)
        let b = phone("B", keys: keychain)
        let session = UUID()
        try a.addRecording(session, track: "first outing")

        // Turning on uploads what A has; B, with the key from the keychain, gets it.
        await a.sync.turnOn()
        let check = await cloud.keyCheck
        XCTAssertNotNil(check)
        await b.sync.turnOn()
        XCTAssertEqual(try b.rawFiles(session), try a.rawFiles(session), "B got A's recording")
        let statusA = await a.status
        let statusB = await b.status
        XCTAssertEqual(statusA.fingerprint, statusB.fingerprint)
        XCTAssertNotNil(statusA.fingerprint)
        guard case .upToDate = statusB.status else { return XCTFail("B is \(statusB.status)") }

        // Edit on A: name and notes reach B.
        clock.advance(10)
        try await a.editDetails(session, name: "Harbour loop", notes: "Light wind")
        await a.syncNow()
        await b.syncNow()
        XCTAssertEqual(try b.details(session), SessionDetails(name: "Harbour loop", notes: "Light wind"))

        // Trim on B reaches A.
        clock.advance(10)
        let trim = try SessionTrim(start: 10, end: 50)
        try await b.trim(session, trim)
        await b.syncNow()
        await a.syncNow()
        XCTAssertEqual(try a.trims.load(sessionId: session), trim)

        // Delete on A: B moves it to Recently Deleted, deleted at the same time.
        clock.advance(10)
        let deletedAt = try await a.delete(session)
        await a.syncNow()
        await b.syncNow()
        XCTAssertNil(b.storage.historyFolder(for: session))
        let onB = try XCTUnwrap(b.storage.deletedEntry(for: session))
        XCTAssertEqual(onB.deletedAt.timeIntervalSince1970, deletedAt.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(try b.details(session)?.name, "Harbour loop", "Recently Deleted keeps the name for undo")

        // Recover on B: it is back in History on A.
        clock.advance(10)
        try await b.recover(session)
        await b.syncNow()
        await a.syncNow()
        XCTAssertNotNil(a.storage.historyFolder(for: session))
        XCTAssertNil(a.storage.deletedEntry(for: session))
        XCTAssertEqual(try a.rawFiles(session), try b.rawFiles(session))

        let ledgerA = a.store.state.ledger.entries
        let ledgerB = b.store.state.ledger.entries
        XCTAssertEqual(ledgerA, ledgerB, "both phones hold the same newest versions")
        XCTAssertTrue(a.store.state.pending.isEmpty)
        XCTAssertTrue(b.store.state.pending.isEmpty)
    }

    func testARecordingThatArrivesWhileSyncingIsSent() async throws {
        let (a, b) = try await twoSyncedPhones()
        let session = UUID()
        try a.addRecording(session, track: "from the watch")
        await a.sync.scanNow()
        await a.syncNow()
        await b.syncNow()
        XCTAssertEqual(try b.rawFiles(session), try a.rawFiles(session))
    }

    func testADeletionMovesTheSessionToRecentlyDeletedOnTheOtherPhone() async throws {
        let (a, b) = try await twoSyncedPhones()
        let session = UUID()
        try a.addRecording(session, track: "to delete")
        await a.sync.scanNow()
        await a.syncNow()
        await b.syncNow()
        XCTAssertNotNil(b.storage.historyFolder(for: session))

        clock.advance(60)
        let deletedAt = try await b.delete(session)
        await b.syncNow()
        await a.syncNow()

        XCTAssertNil(a.storage.historyFolder(for: session))
        let entry = try XCTUnwrap(a.storage.deletedEntry(for: session))
        XCTAssertEqual(entry.deletedAt.timeIntervalSince1970, deletedAt.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(entry.daysLeft(now: deletedAt), RecentlyDeleted.retentionDays, "30 days to undo on A too")
        XCTAssertEqual(a.store.state.ledger.entry(for: .init(.sessionRecording, session))?.isTombstone, true)

        // Purged on A after 30 days: the tombstone stays, so an older copy can't come back.
        try a.storage.recentlyDeleted.remove(entry)
        let olderCopy = try XCTUnwrap(b.sealedRecordingVersionBeforeDeletion)
        await cloud.inject(name: olderCopy.name, envelope: olderCopy.envelope)
        await a.syncNow()
        XCTAssertNil(a.storage.historyFolder(for: session), "an older version never brings it back")
        XCTAssertNil(a.storage.deletedEntry(for: session))
    }

    /// A phone that never had a session gets only its tombstone: no recording to move, and
    /// no name, notes or trim left behind for it.
    func testASessionDeletedBeforeItArrivedLeavesNothingBehind() async throws {
        let (a, b) = try await twoSyncedPhones()
        let session = UUID()
        try a.addRecording(session, track: "short-lived")
        await a.sync.scanNow()
        try await a.editDetails(session, name: "Gone", notes: "")
        try await a.trim(session, SessionTrim(start: 1, end: 30))
        await a.syncNow()
        _ = try await a.delete(session)
        await a.syncNow()
        await b.syncNow()

        XCTAssertNil(b.storage.historyFolder(for: session))
        XCTAssertNil(b.storage.deletedEntry(for: session))
        XCTAssertNil(try b.details(session))
        XCTAssertNil(try b.trims.load(sessionId: session))
        XCTAssertEqual(b.store.state.ledger.entry(for: .init(.sessionRecording, session))?.isTombstone, true)
    }

    // MARK: Versions

    func testAnOlderVersionNeverOverwritesANewerOne() async throws {
        let (a, b) = try await twoSyncedPhones()
        let session = UUID()
        try a.addRecording(session, track: "edited twice")
        await a.sync.scanNow()
        await a.syncNow()
        await b.syncNow()

        // A edits first, B later; A's older edit reaches the zone after B's.
        clock.advance(10)
        try await a.editDetails(session, name: "Older", notes: "")
        clock.advance(10)
        try await b.editDetails(session, name: "Newer", notes: "")
        await b.syncNow()
        let detailsName = try XCTUnwrap(a.opaqueName(for: .init(.sessionDetails, session)))
        let newer = await cloud.records[detailsName]?.envelope
        // A sends without fetching first: CloudKit refuses the save (the zone moved on) and
        // hands back its copy, which is newer, so A applies it and drops its own.
        try await a.transport.sendChanges()
        XCTAssertEqual(try a.details(session)?.name, "Newer")
        let afterConflict = await cloud.records[detailsName]?.envelope
        XCTAssertEqual(afterConflict, newer, "A's older edit didn't replace the newer one")
        await a.syncNow()
        await b.syncNow()
        XCTAssertEqual(try a.details(session)?.name, "Newer")
        XCTAssertEqual(try b.details(session)?.name, "Newer")
        XCTAssertTrue(a.store.state.pending.isEmpty)

        // The zone replays an authentic but older envelope: refused, and the newer one is
        // sent again.
        let older = try XCTUnwrap(a.sealed(.init(.sessionDetails, session), name: "Oldest", revision: 1))
        await cloud.inject(name: older.name, envelope: older.envelope)
        await b.syncNow()
        XCTAssertEqual(try b.details(session)?.name, "Newer", "a rolled-back version is refused")
        await b.syncNow()
        let restored = await cloud.records[detailsName]?.envelope
        XCTAssertNotEqual(restored, older.envelope, "B sent its newer version again")
        XCTAssertNotNil(restored)
    }

    func testARecordingFolderIsNeverOverwritten() async throws {
        let keychain = MemorySyncKeyStore()
        let a = phone("A", keys: keychain)
        let b = phone("B", keys: keychain)
        let session = UUID()
        try a.addRecording(session, track: "A's recording")
        // B holds a different recording under the same ID (never possible from one device's
        // UUIDs, but a recording is never overwritten whatever arrives).
        try b.addRecording(session, track: "B's recording")
        let before = try b.rawFiles(session)

        await a.sync.turnOn()
        await b.sync.turnOn()
        await b.syncNow()

        XCTAssertEqual(try b.rawFiles(session), before, "B's recording is untouched")
        let skipped = await b.status.skipped
        XCTAssertGreaterThan(skipped, 0)
    }

    // MARK: Recordings from before raw format 2 (#371)

    /// A recording made before raw format 2 holds device-uptime readings. It reaches the
    /// other phone converted, as sharing sends it, the same body every time, and stays as
    /// recorded on the phone that has it.
    func testARecordingFromBeforeFormat2TravelsConverted() async throws {
        let (a, b) = try await twoSyncedPhones()
        let session = UUID()
        let folder = try a.addRecordingFromBeforeFormat2(session)
        let asRecorded = try RecordingContainer.files(in: folder)
        XCTAssertTrue(try Phone.text(in: folder).contains("uptime"), "the test recording has uptime readings")

        await a.sync.scanNow()
        await a.syncNow()
        await b.syncNow()
        await a.syncNow()

        let received = try XCTUnwrap(b.storage.historyFolder(for: session))
        XCTAssertFalse(try Phone.text(in: received).contains("uptime"), "no device-uptime reading leaves A")
        XCTAssertEqual(try RawSessionReader.readMeta(folder: received).sessionId, session)
        XCTAssertNotNil(
            FileManager.default.contents(atPath: received.appendingPathComponent(RecordingStore.trackFileName).path),
            "the track travels with it")
        XCTAssertEqual(try RecordingContainer.files(in: folder), asRecorded, "A's recording stays as recorded")
        let skippedOnA = await a.status.skipped
        let skippedOnB = await b.status.skipped
        XCTAssertEqual(skippedOnA, 0, "A takes its converted recording as the one it has")
        XCTAssertEqual(skippedOnB, 0)

        let id = SyncRecordID(.sessionRecording, session)
        let staged = { (try? FileManager.default.contentsOfDirectory(atPath: a.storage.staging.path)) ?? [] }
        // Review of #374, re-check 1: nearby measures the converted copy on disk, then seals
        // that same copy, so a recording is converted once and never read to be measured.
        let length = try a.storage.lock.withLock { try a.storage.recordingBodyLength(for: session) }
        XCTAssertEqual(staged().count, 1, "the measured copy waits for sealing")
        let first = try XCTUnwrap(try a.storage.lock.withLock { try a.storage.body(for: id) })
        XCTAssertEqual(length, first.count, "measured as sent")
        XCTAssertEqual(staged(), [], "sealing removes the copy")
        let second = try a.storage.lock.withLock { try a.storage.body(for: id) }
        XCTAssertEqual(first, second, "the same body every time")
        XCTAssertEqual(staged(), [], "the converted copy is removed")

        // A copy measured but not sealed (too large to send) is removed.
        _ = try a.storage.lock.withLock { try a.storage.recordingBodyLength(for: session) }
        a.storage.lock.withLock { a.storage.discardSentCopy(for: session) }
        XCTAssertEqual(staged(), [])
    }

    /// Review of #374, re-check 2: a watch retry lands in History while the copy in Recently
    /// Deleted is the converted one and the two can't be compared now (staging unwritable).
    /// It still leaves History: both copies stay in Recently Deleted, as for any other copy.
    func testAWatchRetryThatCannotBeComparedYetStillLeavesHistory() async throws {
        let (a, b) = try await twoSyncedPhones()
        let session = UUID()
        let asRecorded = try a.addRecordingFromBeforeFormat2(session)
        await a.sync.scanNow()
        await a.syncNow()
        await b.syncNow()
        let deletedAt = try await b.delete(session)
        XCTAssertNotNil(b.storage.deletedEntry(for: session), "B's converted copy in Recently Deleted")
        try FileManager.default.copyItem(
            at: asRecorded, to: b.storage.recordingsRoot.appendingPathComponent(session.uuidString.lowercased()))

        try FileManager.default.createDirectory(at: b.storage.staging, withIntermediateDirectories: true)
        try await b.withReadOnly(b.storage.staging) {
            let moved = try b.storage.lock.withLock {
                try b.storage.returnToRecentlyDeleted(session, deletedAt: deletedAt)
            }
            XCTAssertNotNil(moved)
        }
        XCTAssertNil(b.storage.historyFolder(for: session), "not left in History")
        let copies = b.storage.recentlyDeleted.list().filter { $0.meta?.sessionId == session }
        XCTAssertEqual(copies.count, 2, "both kept, as nothing could tell them apart")
    }

    /// Review of #374, re-check 2, finding 1: a `meta.json` from before raw format 2 with a
    /// field `JSONSerialization` can't read (a number out of range) still counts as one
    /// that holds uptime readings: it can't be converted, so it isn't sent at all.
    func testARecordingFromBeforeFormat2ThatCannotBeConvertedIsNotSent() async throws {
        let (a, b) = try await twoSyncedPhones()
        let session = UUID()
        let folder = try a.addRecordingFromBeforeFormat2(session)
        let metaURL = folder.appendingPathComponent(RawFormat.metaFileName)
        let meta = try String(contentsOf: metaURL, encoding: .utf8)
        let odd = try XCTUnwrap(meta.range(of: "{")).upperBound
        try (meta[..<odd] + "\"unused\": 1e999, " + meta[odd...]).write(to: metaURL, atomically: true, encoding: .utf8)
        XCTAssertEqual(try RawSessionReader.readMeta(folder: folder).sessionId, session, "still a recording")

        await a.sync.scanNow()
        await a.syncNow()
        await b.syncNow()
        XCTAssertNil(b.storage.historyFolder(for: session), "never sent with its uptime readings")
        let id = SyncRecordID(.sessionRecording, session)
        XCTAssertThrowsError(try a.storage.lock.withLock { try a.storage.body(for: id) })
    }

    /// Review of #374, re-check 3: a damaged recording from before raw format 2 whose clocks
    /// overflow when converted is a different recording, not one to retry forever.
    func testARecordingWhoseConversionOverflowsIsADifferentRecording() async throws {
        let a = phone("A", keys: MemorySyncKeyStore())
        let session = UUID()
        let folder = try a.addRecordingFromBeforeFormat2(session)
        // The motion timestamp moves by (1e308 − −1e308), which is infinite.
        let meta = try RawSessionReader.readMeta(folder: folder)
        try RawFormat.V1.encodeMeta(meta, clock: .init(unix: meta.startedAt, uptime: -1e308))
            .write(to: folder.appendingPathComponent(RawFormat.metaFileName))
        let motion = try RawFormat.line(
            RawFormat.MotionLine(
                ts: 1e308, userAcceleration: .zero, gravity: .zero, rotationRate: .zero, attitude: .identity))
        try Gzip.compress(motion).write(to: folder.appendingPathComponent("motion.ndjson.gz"))
        var other = try RecordingContainer.files(in: folder)
        let gps = try XCTUnwrap(other.firstIndex { $0.name == "gps.ndjson" })
        other[gps].data = Data("{\"note\":\"elsewhere\"}\n".utf8)

        XCTAssertFalse(try a.storage.lock.withLock { try a.storage.holdsRecording(folder, other) })
    }

    /// Undo on the phone that received the converted copy restores the recording on the phone
    /// that still holds it as recorded: the two are the same recording.
    func testUndoingADeletionOfARecordingFromBeforeFormat2ReachesThePhoneThatRecordedIt() async throws {
        let (a, b) = try await twoSyncedPhones()
        let session = UUID()
        let folder = try a.addRecordingFromBeforeFormat2(session)
        let asRecorded = try RecordingContainer.files(in: folder)
        await a.sync.scanNow()
        await a.syncNow()
        await b.syncNow()

        clock.advance(10)
        _ = try await a.delete(session)
        await a.syncNow()
        await b.syncNow()
        XCTAssertNotNil(b.storage.deletedEntry(for: session))

        clock.advance(10)
        try await b.recover(session)
        await b.syncNow()
        await a.syncNow()

        let restored = try XCTUnwrap(a.storage.historyFolder(for: session), "back in History on A")
        XCTAssertNil(a.storage.deletedEntry(for: session))
        XCTAssertEqual(try RecordingContainer.files(in: restored), asRecorded, "A's copy, as recorded")
        let skipped = await a.status.skipped
        XCTAssertEqual(skipped, 0)
    }

    /// Review of #374, finding 1: when the phone holding the recording as recorded can't
    /// convert it for the comparison (a full disk, say), the undo from the other phone is
    /// applied once storage recovers, not skipped as a different recording.
    func testAnUndoThatCannotBeComparedYetIsAppliedOnceStorageRecovers() async throws {
        let (a, b) = try await twoSyncedPhones()
        let session = UUID()
        try a.addRecordingFromBeforeFormat2(session)
        await a.sync.scanNow()
        await a.syncNow()
        await b.syncNow()
        clock.advance(10)
        _ = try await a.delete(session)
        await a.syncNow()
        await b.syncNow()
        clock.advance(10)
        try await b.recover(session)
        await b.syncNow()

        try FileManager.default.createDirectory(at: a.storage.staging, withIntermediateDirectories: true)
        try await a.withReadOnly(a.storage.staging) {
            await a.syncNow()
        }
        XCTAssertNil(a.storage.historyFolder(for: session), "not applied while A can't convert")
        let skipped = await a.status.skipped
        XCTAssertEqual(skipped, 0, "and not skipped as a different recording")

        await a.syncNow()
        XCTAssertNotNil(a.storage.historyFolder(for: session), "applied once storage recovers")
        XCTAssertNil(a.storage.deletedEntry(for: session))
    }

    /// Two phones can hold the same recording in different forms: as recorded (both restored
    /// from one backup) and converted, or converted here while a phone on an older version
    /// sent it as stored. Either way it is the same recording, never a different one.
    func testBothFormsOfARecordingFromBeforeFormat2AreTheSameRecording() async throws {
        let keychain = MemorySyncKeyStore()
        let a = phone("A", keys: keychain)
        let b = phone("B", keys: keychain)
        let c = phone("C", keys: keychain)
        let session = UUID()
        let folder = try a.addRecordingFromBeforeFormat2(session)
        let onB = b.storage.recordingsRoot.appendingPathComponent(session.uuidString.lowercased())
        try FileManager.default.createDirectory(at: b.storage.recordingsRoot, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: folder, to: onB)
        let asRecorded = try RecordingContainer.files(in: onB)

        await a.sync.turnOn()
        await b.sync.turnOn()
        await c.sync.turnOn()
        await a.syncNow()
        await b.syncNow()
        await c.syncNow()
        let skippedOnB = await b.status.skipped
        XCTAssertEqual(skippedOnB, 0, "B's copy as recorded is the recording A sent converted")
        XCTAssertEqual(try RecordingContainer.files(in: onB), asRecorded, "and stays as recorded")

        // A phone on an older version sends the recording as stored, with a newer stamp.
        let id = SyncRecordID(.sessionRecording, session)
        let key = try XCTUnwrap(try keychain.keys(preferring: a.store.state.pinnedKey).first)
        let stamp = try XCTUnwrap(a.store.state.ledger.entry(for: id)?.stamp)
        let asStored = RecordingContainer.pack(asRecorded)
        let newer = SyncStamp(revision: stamp.revision + 1, device: stamp.device)
        let older = try Envelope.seal(SyncRecord(id: id, stamp: newer, body: .data(asStored)), with: key)
        await cloud.inject(name: older.name, envelope: older.envelope)
        await c.syncNow()
        let skippedOnC = await c.status.skipped
        XCTAssertEqual(skippedOnC, 0, "C's converted copy is the recording the older version sent")
        XCTAssertFalse(try Phone.text(in: try XCTUnwrap(c.storage.historyFolder(for: session))).contains("uptime"))
    }

    // MARK: Keys

    func testTwoPhonesTurningOnAtOnceAgreeOnOneKey() async throws {
        // Separate key stores: neither keychain has the other's key yet.
        let keysA = MemorySyncKeyStore()
        let keysB = MemorySyncKeyStore()
        let a = phone("A", keys: keysA)
        let b = phone("B", keys: keysB)
        try a.addRecording(UUID(), track: "A")
        try b.addRecording(UUID(), track: "B")
        await cloud.holdKeyCheckCreations(until: 2)

        async let turnOnA: Void = a.sync.turnOn()
        async let turnOnB: Void = b.sync.turnOn()
        _ = await (turnOnA, turnOnB)

        let stored = await cloud.keyCheck
        let check = try KeyCheck(serialized: XCTUnwrap(stored))
        let generatedA = try XCTUnwrap(keysA.keys(preferring: nil).first)
        let generatedB = try XCTUnwrap(keysB.keys(preferring: nil).first)
        XCTAssertNotEqual(generatedA.id, generatedB.id, "both phones generated a key")
        let (winner, loser, loserKeys) =
            check.keyID == generatedA.id ? (a, b, keysB) : (b, a, keysA)
        let winnerKey = check.keyID == generatedA.id ? generatedA : generatedB
        XCTAssertTrue(check.verifies(winnerKey))
        let winnerStatus = await winner.status.status
        let loserStatus = await loser.status.status
        guard case .upToDate = winnerStatus else { return XCTFail("winner is \(winnerStatus)") }
        XCTAssertEqual(loserStatus, .waitingForKey)
        let loserSealed = await cloud.records.count
        XCTAssertEqual(loserSealed, 1, "only the winner's recording went up; the loser sealed nothing")

        // The iCloud Keychain brings the winning key: the loser syncs with it.
        try loserKeys.save(winnerKey)
        await loser.sync.refresh()
        let after = await loser.status
        guard case .upToDate = after.status else { return XCTFail("loser is \(after.status)") }
        XCTAssertEqual(after.fingerprint, winnerKey.fingerprint.description)
        await winner.syncNow()
        XCTAssertEqual(winner.storage.localSessions().count, 2)
        XCTAssertEqual(loser.storage.localSessions().count, 2)
    }

    /// Another phone removes the data from iCloud and a third starts over with a new key: the
    /// zone A synced is gone, so A stops (it never follows the new key on its own).
    func testAZoneRecreatedElsewhereWithAnotherKeyTurnsSyncOff() async throws {
        let (a, b) = try await twoSyncedPhones()
        let pinned = a.store.state.pinnedKey
        try await b.sync.removeFromICloud()
        let fresh = phone("C", keys: MemorySyncKeyStore())
        await fresh.sync.turnOn()
        let stored = await cloud.keyCheck
        let newCheck = try KeyCheck(serialized: XCTUnwrap(stored))
        XCTAssertNotEqual(newCheck.keyID, pinned)

        await a.syncNow()
        let status = await a.status.status
        XCTAssertEqual(status, .off)
        XCTAssertFalse(a.store.state.isEnabled)
        XCTAssertEqual(a.store.state.notice, .removedFromICloud)
    }

    func testAKeyChangedWhileSyncWasOffNeedsConfirmation() async throws {
        let keychain = MemorySyncKeyStore()
        let a = phone("A", keys: keychain)
        await a.sync.turnOn()
        let first = try XCTUnwrap(a.store.state.pinnedKey)
        await a.sync.turnOff()

        // The zone now names another key (another device started over while A was off).
        let other = SyncKey.generate()
        await cloud.deleteZone()
        await cloud.createZone()
        _ = try await cloud.createKeyCheck(KeyCheck(key: other).serialized)
        try keychain.save(other)

        await a.sync.turnOn()
        let changed = await a.status.status
        XCTAssertEqual(changed, .keyChanged)
        XCTAssertEqual(a.store.state.pinnedKey, first, "never switches keys on the zone's word alone")

        await a.sync.acceptKeyChange()
        XCTAssertEqual(a.store.state.pinnedKey, other.id)
        let accepted = await a.status
        guard case .upToDate = accepted.status else { return XCTFail("A is \(accepted.status)") }
        XCTAssertEqual(accepted.fingerprint, other.fingerprint.description)
    }

    // MARK: Zone removed

    func testAZoneRemovedElsewhereTurnsSyncOffAndKeepsTheRecordings() async throws {
        let (a, b) = try await twoSyncedPhones()
        let session = UUID()
        try a.addRecording(session, track: "kept")
        await a.sync.scanNow()
        await a.syncNow()
        await b.syncNow()

        try await b.sync.removeFromICloud()
        XCTAssertFalse(b.store.state.isEnabled)
        XCTAssertNil(b.store.state.notice, "removing it here needs no notice")
        let zoneExists = await cloud.zoneExists
        XCTAssertFalse(zoneExists)

        await a.syncNow()
        XCTAssertFalse(a.store.state.isEnabled)
        XCTAssertEqual(a.store.state.notice, .removedFromICloud)
        XCTAssertNil(a.store.state.pinnedKey, "turning it on again starts over")
        let status = await a.status.status
        XCTAssertEqual(status, .off)
        XCTAssertNotNil(a.storage.historyFolder(for: session))
        XCTAssertNotNil(b.storage.historyFolder(for: session))
        let stillThere = await cloud.zoneExists
        XCTAssertFalse(stillThere, "A didn't upload everything again")
    }

    func testTurningOnAfterTheZoneWasRemovedStopsInsteadOfRecreatingIt() async throws {
        let (a, b) = try await twoSyncedPhones()
        await a.sync.turnOff()
        try await b.sync.removeFromICloud()

        await a.sync.turnOn()
        XCTAssertFalse(a.store.state.isEnabled)
        XCTAssertEqual(a.store.state.notice, .removedFromICloud)
        let zoneExists = await cloud.zoneExists
        XCTAssertFalse(zoneExists)

        // Turning it on again starts over, with a new zone.
        await a.sync.turnOn()
        XCTAssertTrue(a.store.state.isEnabled)
        let recreated = await cloud.zoneExists
        XCTAssertTrue(recreated)
    }

    // MARK: Damaged and foreign records

    func testRecordsThatFailToOpenAreSkippedAndCounted() async throws {
        let (a, b) = try await twoSyncedPhones()
        let session = UUID()
        try a.addRecording(session, track: "good")
        await a.sync.scanNow()
        await a.syncNow()

        // Sealed with another key, under its own valid name.
        let foreign = SyncKey.generate()
        let other = try Envelope.seal(
            SyncRecord(
                id: .init(.sessionDetails, UUID()), stamp: SyncStamp(revision: 1, device: "x"),
                body: .data(Data("{}".utf8))), with: foreign)
        await cloud.inject(name: other.name, envelope: other.envelope)
        // Garbage under a name of the right form.
        await cloud.inject(name: String(repeating: "ab", count: 32), envelope: Data("not an envelope".utf8))
        // A real envelope moved under another record's name.
        let records = await cloud.records
        let realName = try XCTUnwrap(a.opaqueName(for: .init(.sessionRecording, session)))
        let moved = try XCTUnwrap(records[realName]).envelope
        await cloud.inject(name: String(repeating: "cd", count: 32), envelope: moved)
        // Truncated.
        await cloud.inject(name: String(repeating: "ef", count: 32), envelope: moved.prefix(moved.count / 2))

        await b.syncNow()
        let skipped = await b.status.skipped
        XCTAssertEqual(skipped, 4)
        XCTAssertNotNil(b.storage.historyFolder(for: session), "the good record still applied")
    }

    // MARK: What the zone holds

    func testNothingPlaintextReachesTheZone() async throws {
        let (a, b) = try await twoSyncedPhones()
        let session = UUID()
        let marker = "TRACK-MARKER-\(UUID().uuidString)"
        try a.addRecording(session, track: marker)
        await a.sync.scanNow()
        try await a.editDetails(session, name: "Secret Cove Run", notes: "Launched from the hidden beach")
        try await a.trim(session, SessionTrim(start: 5, end: 40))
        await a.syncNow()
        await b.syncNow()
        _ = try await a.delete(session)
        await a.syncNow()
        await b.syncNow()
        XCTAssertNotNil(b.storage.deletedEntry(for: session), "the test synced something")

        let stored = await cloud.storedBytes()
        XCTAssertFalse(stored.isEmpty)
        let needles = [
            session.uuidString, session.uuidString.lowercased(), "Secret Cove Run", "hidden beach", marker,
            "session.recording", "session.details", "session.trim", "sessionId", "MGRC", a.store.state.ledger.device,
        ]
        for needle in needles {
            let bytes = Data(needle.utf8)
            for data in stored {
                XCTAssertNil(data.range(of: bytes), "the zone holds \(needle) in the clear")
            }
        }
    }

    // MARK: Review findings (#340)

    /// Finding 1: B's newer edit arrives while A can't write it (a full disk, say). A must not
    /// then send its own older, offline edit over it with the zone's new change tag, and once
    /// storage recovers A applies B's edit, although the fetch has moved past it.
    func testAnEditThatFailedToApplyIsRetriedAndNeverLosesToAnOlderOne() async throws {
        let (a, b) = try await twoSyncedPhones()
        let session = UUID()
        try a.addRecording(session, track: "edited offline")
        await a.sync.scanNow()
        await a.syncNow()
        await b.syncNow()

        // A edits offline; B edits later and syncs.
        clock.advance(10)
        try await a.editDetails(session, name: "Older", notes: "")
        clock.advance(10)
        try await b.editDetails(session, name: "Newer", notes: "")
        await b.syncNow()
        let detailsName = try XCTUnwrap(a.opaqueName(for: .init(.sessionDetails, session)))
        let newer = await cloud.records[detailsName]?.envelope

        // A comes back online, but can't write B's edit.
        try await a.withReadOnly(a.detailsDirectory) {
            await a.syncNow()
        }
        let afterFailure = await cloud.records[detailsName]?.envelope
        XCTAssertEqual(afterFailure, newer, "A's older edit didn't replace the newer one in iCloud")
        XCTAssertEqual(try a.details(session)?.name, "Older", "nothing was written yet")
        let waiting = await a.status.status
        guard case .syncing = waiting else { return XCTFail("A is \(waiting)") }

        // Storage recovers: A applies B's edit without anything new to fetch.
        await a.syncNow()
        XCTAssertEqual(try a.details(session)?.name, "Newer")
        await b.syncNow()
        XCTAssertEqual(try b.details(session)?.name, "Newer")
        let final = await cloud.records[detailsName]?.envelope
        XCTAssertEqual(final, newer)
        XCTAssertTrue(a.store.state.pending.isEmpty)
        let status = await a.status.status
        guard case .upToDate = status else { return XCTFail("A is \(status)") }
    }

    /// Finding 1, without a local edit: a failed write isn't lost when the fetch moves on.
    func testAnUpdateThatFailedToApplyIsAppliedOnceStorageRecovers() async throws {
        let (a, b) = try await twoSyncedPhones()
        let session = UUID()
        try a.addRecording(session, track: "renamed elsewhere")
        await a.sync.scanNow()
        await a.syncNow()
        await b.syncNow()

        clock.advance(10)
        try await b.editDetails(session, name: "From B", notes: "")
        await b.syncNow()
        try FileManager.default.createDirectory(at: a.detailsDirectory, withIntermediateDirectories: true)
        try await a.withReadOnly(a.detailsDirectory) {
            await a.syncNow()
        }
        XCTAssertNil(try a.details(session))

        await a.syncNow()
        XCTAssertEqual(try a.details(session)?.name, "From B")
    }

    /// Finding 2: B first syncs after A deleted a named, trimmed session, so it drops the name
    /// and trim with the recording. When A undoes the deletion, B gets all three back.
    func testUndoingADeletionBringsBackTheTrimAndDetailsEverywhere() async throws {
        let (a, b) = try await twoSyncedPhones()
        let session = UUID()
        try a.addRecording(session, track: "named and trimmed")
        await a.sync.scanNow()
        try await a.editDetails(session, name: "Harbour loop", notes: "Wind 12 kn")
        try await a.trim(session, SessionTrim(start: 5, end: 40))
        await a.syncNow()
        clock.advance(10)
        _ = try await a.delete(session)
        await a.syncNow()
        await b.syncNow()
        XCTAssertNil(try b.details(session))

        clock.advance(10)
        try await a.recover(session)
        await a.syncNow()
        await b.syncNow()

        XCTAssertNotNil(b.storage.historyFolder(for: session))
        XCTAssertEqual(try b.details(session), SessionDetails(name: "Harbour loop", notes: "Wind 12 kn"))
        XCTAssertEqual(try b.trims.load(sessionId: session), try SessionTrim(start: 5, end: 40))
        XCTAssertEqual(a.store.state.ledger.entries, b.store.state.ledger.entries)
    }

    /// Finding 2, with the records split across fetches (as CKSyncEngine pages them): details
    /// that arrive before their restored recording are kept for it, not dropped.
    func testDetailsThatArriveBeforeTheirRestoredRecordingAreKept() async throws {
        let (a, b) = try await twoSyncedPhones()
        let session = UUID()
        try a.addRecording(session, track: "paged")
        await a.sync.scanNow()
        try await a.editDetails(session, name: "Paged", notes: "")
        try await a.trim(session, SessionTrim(start: 2, end: 20))
        await a.syncNow()
        clock.advance(10)
        _ = try await a.delete(session)
        await a.syncNow()
        await b.transport.setPageSize(1)
        await b.syncNow()

        clock.advance(10)
        try await a.recover(session)
        await a.syncNow()
        await b.syncNow()

        XCTAssertNotNil(b.storage.historyFolder(for: session))
        XCTAssertEqual(try b.details(session)?.name, "Paged")
        XCTAssertEqual(try b.trims.load(sessionId: session), try SessionTrim(start: 2, end: 20))
    }

    /// Finding 3: turning sync off while it is looking up the zone's key check leaves iCloud
    /// untouched: no key, no zone, no key check.
    func testTurningOffWhileTurningOnCreatesNothing() async throws {
        let keychain = MemorySyncKeyStore()
        let a = phone("A", keys: keychain)
        try a.addRecording(UUID(), track: "stays here")
        await a.transport.holdNextKeyCheckLookup()
        let turningOn = Task { await a.sync.turnOn() }
        await a.transport.waitUntilLookupHeld()
        await a.sync.turnOff()
        await a.transport.releaseLookup()
        await turningOn.value

        let zoneExists = await cloud.zoneExists
        let check = await cloud.keyCheck
        let records = await cloud.records
        XCTAssertFalse(zoneExists)
        XCTAssertNil(check)
        XCTAssertTrue(records.isEmpty)
        XCTAssertTrue(try keychain.keys(preferring: nil).isEmpty, "no key was generated")
        let status = await a.status.status
        XCTAssertEqual(status, .off)
    }

    /// Finding 3: "Remove from iCloud" while sync is turning on stays removed.
    func testRemovingFromICloudWhileTurningOnDoesNotRecreateTheZone() async throws {
        let (a, _) = try await twoSyncedPhones()
        await a.sync.turnOff()
        await a.transport.holdNextKeyCheckLookup()
        let turningOn = Task { await a.sync.turnOn() }
        await a.transport.waitUntilLookupHeld()
        try await a.sync.removeFromICloud()
        await a.transport.releaseLookup()
        await turningOn.value

        let zoneExists = await cloud.zoneExists
        let check = await cloud.keyCheck
        XCTAssertFalse(zoneExists)
        XCTAssertNil(check)
        XCTAssertFalse(a.store.state.isEnabled)
        let status = await a.status.status
        XCTAssertEqual(status, .off)
    }

    /// Finding 4: a recording that can't be read when it is sent stays pending, and goes up
    /// once it can be read.
    func testARecordingThatCannotBeReadYetStaysPending() async throws {
        let (a, b) = try await twoSyncedPhones()
        let session = UUID()
        try a.addRecording(session, track: "read later")
        let folder = try XCTUnwrap(a.storage.historyFolder(for: session))
        let id = SyncRecordID(.sessionRecording, session)
        try await a.withUnreadable(folder.appendingPathComponent("gps.ndjson")) {
            await a.sync.scanNow()
            await a.syncNow()
        }
        XCTAssertTrue(a.store.state.pending.contains(id), "still waiting to go up")
        let records = await cloud.records
        XCTAssertTrue(records.isEmpty)
        let waiting = await a.status.status
        guard case .syncing = waiting else { return XCTFail("A is \(waiting)") }

        await a.syncNow()
        await b.syncNow()
        XCTAssertEqual(try b.rawFiles(session), try a.rawFiles(session))
        XCTAssertFalse(a.store.state.pending.contains(id))
    }

    /// Finding 5: the watch sends a recording again (it missed the acknowledgment) after the
    /// session was deleted on another phone. It goes to Recently Deleted, as on every other
    /// device, instead of coming back in History here alone.
    func testAWatchRetryOfADeletedSessionGoesToRecentlyDeleted() async throws {
        let (a, b) = try await twoSyncedPhones()
        let session = UUID()
        try a.addRecording(session, track: "from the watch")
        let watchCopy = try a.copyOfRecording(session)
        await a.sync.scanNow()
        await a.syncNow()
        await b.syncNow()

        clock.advance(60)
        let deletedAt = try await b.delete(session)
        await b.syncNow()
        await a.syncNow()
        XCTAssertNotNil(a.storage.deletedEntry(for: session))

        // The watch's retry lands in History, as RecordingTransfer stores it.
        try a.receiveFromWatch(watchCopy, session: session)
        await a.sync.scanNow()
        await a.syncNow()
        XCTAssertNil(a.storage.historyFolder(for: session), "not back in History")
        let entries = a.storage.recentlyDeleted.list().filter { $0.meta?.sessionId == session }
        XCTAssertEqual(entries.count, 1, "one copy in Recently Deleted")
        XCTAssertEqual(a.store.state.ledger.entry(for: .init(.sessionRecording, session))?.isTombstone, true)

        // Purged here, then retried again: in Recently Deleted, deleted when B deleted it.
        try a.storage.recentlyDeleted.remove(XCTUnwrap(entries.first))
        try a.receiveFromWatch(watchCopy, session: session)
        await a.sync.scanNow()
        XCTAssertNil(a.storage.historyFolder(for: session))
        let again = try XCTUnwrap(a.storage.deletedEntry(for: session))
        XCTAssertEqual(again.deletedAt.timeIntervalSince1970, deletedAt.timeIntervalSince1970, accuracy: 0.001)

        await b.syncNow()
        XCTAssertNil(b.storage.historyFolder(for: session), "still deleted on B")
    }

    // MARK: Re-check findings (#340)

    /// Re-check 1: the transport's state (its fetch cursor) is never saved ahead of a sync
    /// state that failed to save, so what it fetched is fetched again after a relaunch.
    func testTheFetchCursorIsNotSavedAheadOfAFailedStateWrite() throws {
        let a = phone("A", keys: MemorySyncKeyStore())
        a.store.update { $0.lastSynced = clock.now }
        a.store.saveEngineState(Data("before".utf8))
        XCTAssertEqual(a.store.engineState, Data("before".utf8))

        // The state can't be written (a full disk leaves room for the small engine file but
        // not the larger state); the engine state stays where it was.
        let stateFile = a.store.directory.appendingPathComponent("state.json")
        try FileManager.default.removeItem(at: stateFile)
        try FileManager.default.createDirectory(
            at: stateFile.appendingPathComponent("blocker"), withIntermediateDirectories: true)
        clock.advance(10)
        a.store.update(persist: false) { $0.lastSynced = clock.now }
        a.store.saveEngineState(Data("after".utf8))
        XCTAssertEqual(a.store.engineState, Data("before".utf8), "the cursor didn't move past unsaved changes")

        // Once the state saves, the engine state follows.
        try FileManager.default.removeItem(at: stateFile)
        a.store.saveEngineState(Data("after".utf8))
        XCTAssertEqual(a.store.engineState, Data("after".utf8))
    }

    /// Re-check 2: A deletes offline, B renames the session, and A undoes the deletion before
    /// it reconnects. Nobody edited the name on A, so B's rename wins everywhere.
    func testUndoingADeletionNeverOverwritesANewerEditElsewhere() async throws {
        let (a, b) = try await twoSyncedPhones()
        let session = UUID()
        try a.addRecording(session, track: "renamed while deleted")
        await a.sync.scanNow()
        try await a.editDetails(session, name: "Original", notes: "")
        await a.syncNow()
        await b.syncNow()

        clock.advance(10)
        _ = try await a.delete(session)
        clock.advance(10)
        try await b.editDetails(session, name: "Renamed on B", notes: "")
        await b.syncNow()
        clock.advance(10)
        try await a.recover(session)
        await a.syncNow()
        await b.syncNow()

        XCTAssertNotNil(a.storage.historyFolder(for: session))
        XCTAssertEqual(try a.details(session)?.name, "Renamed on B")
        XCTAssertEqual(try b.details(session)?.name, "Renamed on B")
    }

    /// Re-check 2: a phone that deleted the session for good (or whose 30 days ran out) gets
    /// its name back when another phone undoes the deletion.
    func testUndoAfterAnotherPhonePurgedTheSessionBringsBackItsDetails() async throws {
        let (a, b) = try await twoSyncedPhones()
        let session = UUID()
        try a.addRecording(session, track: "purged on B")
        await a.sync.scanNow()
        try await a.editDetails(session, name: "Kept name", notes: "")
        await a.syncNow()
        await b.syncNow()
        clock.advance(10)
        _ = try await a.delete(session)
        await a.syncNow()
        await b.syncNow()
        try b.deleteForGood(session)
        XCTAssertNil(try b.details(session))
        try b.assertKeepsNothingOf(session)

        clock.advance(10)
        try await a.recover(session)
        await a.syncNow()
        await b.syncNow()
        XCTAssertNotNil(b.storage.historyFolder(for: session))
        XCTAssertEqual(try b.details(session)?.name, "Kept name")
    }

    /// Re-check 3: a version that failed to apply doesn't outlive the zone it came from.
    /// After "Remove from iCloud", turning on again sends this device's details to the new
    /// zone.
    func testStartingOverSendsWhatAFailedApplyHeldBack() async throws {
        let (a, b) = try await twoSyncedPhones()
        let session = UUID()
        try a.addRecording(session, track: "starting over")
        await a.sync.scanNow()
        await a.syncNow()
        await b.syncNow()
        clock.advance(10)
        try await a.editDetails(session, name: "Mine", notes: "")
        clock.advance(10)
        try await b.editDetails(session, name: "Theirs", notes: "")
        await b.syncNow()
        try await a.withReadOnly(a.detailsDirectory) {
            await a.syncNow()
        }

        try await a.sync.removeFromICloud()
        await b.sync.turnOff()
        await a.sync.turnOn()

        let name = try XCTUnwrap(a.opaqueName(for: .init(.sessionDetails, session)))
        let key = try XCTUnwrap(a.keys.keys(preferring: a.store.state.pinnedKey).first)
        let inZone = await cloud.records[name]?.envelope
        let stored = try XCTUnwrap(inZone, "A's details went to the new zone")
        let opened = try Envelope.open(stored, named: name, with: key)
        XCTAssertEqual(try SessionRecordBodies.decodeDetails(opened.body)?.name, "Mine")
        XCTAssertTrue(a.store.state.pending.isEmpty)
    }

    /// Re-check 4: a recording whose meta.json can't be read when it is sent stays pending.
    func testARecordingWhoseMetaCannotBeReadYetStaysPending() async throws {
        let (a, b) = try await twoSyncedPhones()
        let session = UUID()
        try a.addRecording(session, track: "meta read later")
        await a.sync.scanNow()
        let folder = try XCTUnwrap(a.storage.historyFolder(for: session))
        let id = SyncRecordID(.sessionRecording, session)
        try await a.withUnreadable(folder.appendingPathComponent(RawFormat.metaFileName)) {
            await a.syncNow()
        }
        XCTAssertTrue(a.store.state.pending.contains(id), "still waiting to go up")
        let records = await cloud.records
        XCTAssertTrue(records.isEmpty)

        await a.syncNow()
        await b.syncNow()
        XCTAssertEqual(try b.rawFiles(session), try a.rawFiles(session))
    }

    /// Re-check 5: a zone creation still in flight when "Remove from iCloud" starts lands
    /// before the zone is deleted, never after it.
    func testRemovingFromICloudWaitsForAZoneCreationInFlight() async throws {
        let a = phone("A", keys: MemorySyncKeyStore())
        try a.addRecording(UUID(), track: "in flight")
        await a.transport.holdNextZoneCreation()
        let turningOn = Task { await a.sync.turnOn() }
        await a.transport.waitUntilZoneCreationHeld()

        let removed = Flag()
        let removing = Task {
            try await a.sync.removeFromICloud()
            removed.set()
        }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(removed.isSet, "removal waits for the creation in flight")

        await a.transport.releaseZoneCreation()
        try await removing.value
        await turningOn.value
        XCTAssertTrue(removed.isSet)
        let zoneExists = await cloud.zoneExists
        let check = await cloud.keyCheck
        XCTAssertFalse(zoneExists, "the zone ends up deleted")
        XCTAssertNil(check)
        XCTAssertFalse(a.store.state.isEnabled)
    }

    // MARK: Second re-check findings (#340)

    /// Second re-check 1: "Delete Permanently" that fails partway (the details removed, the
    /// trim not) and then an undo never uploads empty details under the version that held
    /// the name; a new device gets the real details.
    func testAPartlyFailedDeleteForGoodNeverUploadsEmptyDetails() async throws {
        let keychain = MemorySyncKeyStore()
        let a = phone("A", keys: keychain)
        await a.sync.turnOn()
        let session = UUID()
        try a.addRecording(session, track: "partly deleted")
        await a.sync.scanNow()
        try await a.editDetails(session, name: "Kept", notes: "Real notes")
        try await a.trim(session, SessionTrim(start: 3, end: 30))
        await a.syncNow()
        clock.advance(10)
        _ = try await a.delete(session)
        await a.syncNow()

        var failed = false
        do {
            try await a.withReadOnly(a.trimsDirectory) { try a.deleteForGood(session) }
        } catch {
            failed = true
        }
        XCTAssertTrue(failed, "the trim couldn't be removed")
        XCTAssertNotNil(a.storage.deletedEntry(for: session), "still in Recently Deleted")

        clock.advance(10)
        try await a.recover(session)
        await a.syncNow()

        let name = try XCTUnwrap(a.opaqueName(for: .init(.sessionDetails, session)))
        let key = try XCTUnwrap(keychain.keys(preferring: a.store.state.pinnedKey).first)
        let inZone = await cloud.records[name]?.envelope
        let opened = try Envelope.open(XCTUnwrap(inZone), named: name, with: key)
        XCTAssertEqual(try SessionRecordBodies.decodeDetails(opened.body)?.name, "Kept", "no empty details in iCloud")

        let c = phone("C", keys: keychain)
        await c.sync.turnOn()
        XCTAssertEqual(try c.details(session), SessionDetails(name: "Kept", notes: "Real notes"))
    }

    /// Second re-check 2: coming to the foreground while "Remove from iCloud" runs starts
    /// nothing: the zone stays deleted.
    func testARefreshDuringRemovalDoesNotRecreateTheZone() async throws {
        let b = phone("B", keys: MemorySyncKeyStore())
        await b.sync.turnOn()
        // A waits for B's key, so it has no pinned key.
        let a = phone("A", keys: MemorySyncKeyStore())
        await a.sync.turnOn()
        let waiting = await a.status.status
        XCTAssertEqual(waiting, .waitingForKey)

        await a.transport.holdNextZoneDeletion()
        let removing = Task { try await a.sync.removeFromICloud() }
        await a.transport.waitUntilZoneDeletionHeld()
        await a.sync.refresh()
        await a.transport.releaseZoneDeletion()
        try await removing.value

        let zoneExists = await cloud.zoneExists
        let check = await cloud.keyCheck
        let creations = await a.transport.zoneCreations
        XCTAssertFalse(zoneExists, "the zone stays deleted")
        XCTAssertNil(check)
        XCTAssertEqual(creations, 0, "A asked for no zone")
        XCTAssertFalse(a.store.state.isEnabled)
    }

    /// Second re-check 3: B renames the session before it fetches A's deletion, then deletes
    /// it for good. A undoes the deletion offline, then fetches B's rename. B gets the
    /// recording back with its rename, although it fetched that rename long before.
    func testUndoRestoresARenameThePurgingPhoneMadeBeforeTheDeletion() async throws {
        let (a, b) = try await twoSyncedPhones()
        let session = UUID()
        try a.addRecording(session, track: "renamed then purged")
        await a.sync.scanNow()
        try await a.editDetails(session, name: "Original", notes: "")
        await a.syncNow()
        await b.syncNow()

        // A uploads its deletion and goes offline.
        clock.advance(10)
        _ = try await a.delete(session)
        await a.syncNow()
        // B renames and sends that before fetching the deletion, then fetches it.
        clock.advance(10)
        try await b.editDetails(session, name: "Renamed on B", notes: "")
        try await b.transport.sendChanges()
        await b.syncNow()
        XCTAssertNotNil(b.storage.deletedEntry(for: session))
        try b.deleteForGood(session)

        // A reconnects and sends before it fetches (CKSyncEngine may): its details save
        // conflicts with B's rename, which it applies.
        clock.advance(10)
        try await a.recover(session)
        try await a.transport.sendChanges()
        await a.syncNow()
        await b.syncNow()

        XCTAssertNotNil(b.storage.historyFolder(for: session))
        XCTAssertEqual(try a.details(session)?.name, "Renamed on B")
        XCTAssertEqual(try b.details(session)?.name, "Renamed on B")
    }

    /// Second re-check 4: when the engine state can't be written although the sync state
    /// was, the failure shows.
    func testAFailedEngineStateWriteCountsAsAFailure() throws {
        let a = phone("A", keys: MemorySyncKeyStore())
        a.store.update { $0.lastSynced = clock.now }
        let engineFile = a.store.directory.appendingPathComponent("engine-state.json")
        try FileManager.default.createDirectory(
            at: engineFile.appendingPathComponent("blocker"), withIntermediateDirectories: true)
        XCTAssertFalse(a.store.saveEngineState(Data("cursor".utf8)))
        XCTAssertTrue(a.store.lastWriteFailed)

        // The bytes are kept and saved once they can be.
        try FileManager.default.removeItem(at: engineFile)
        XCTAssertTrue(a.store.saveUnsavedEngineState())
        XCTAssertEqual(a.store.engineState, Data("cursor".utf8))
        XCTAssertFalse(a.store.lastWriteFailed)
    }

    // MARK: Third re-check: restores pull (#340)

    /// (a) "Delete Permanently" fails after removing the details but not the trim. After the
    /// undo, the surviving old trim never gets a fresh stamp that beats B's newer trim.
    func testAPartlyFailedDeleteForGoodNeverGivesTheSurvivingTrimAFreshStamp() async throws {
        let (a, b) = try await twoSyncedPhones()
        let session = UUID()
        try a.addRecording(session, track: "trim survives")
        await a.sync.scanNow()
        try await a.trim(session, SessionTrim(start: 1, end: 10))
        await a.syncNow()
        await b.syncNow()

        clock.advance(10)
        _ = try await a.delete(session)
        await a.syncNow()
        // B trims again before it fetches the deletion, then fetches it.
        clock.advance(10)
        try await b.trim(session, SessionTrim(start: 2, end: 20))
        try await b.transport.sendChanges()
        await b.syncNow()

        do {
            try await a.withReadOnly(a.trimsDirectory) { try a.deleteForGood(session) }
            XCTFail("the trim couldn't be removed")
        } catch {}

        clock.advance(10)
        try await a.recover(session)
        await a.sync.scanNow()
        await a.syncNow()
        await b.syncNow()

        XCTAssertEqual(try a.trims.load(sessionId: session), try SessionTrim(start: 2, end: 20))
        XCTAssertEqual(try b.trims.load(sessionId: session), try SessionTrim(start: 2, end: 20))
    }

    /// (b) A's "Delete Permanently" removes the details but fails on the trim; B deleted the
    /// session for good. A's undo brings the details back on both phones.
    func testAPartlyFailedPurgeAndAPurgeElsewhereStillRestoreTheDetails() async throws {
        let (a, b) = try await twoSyncedPhones()
        let session = UUID()
        try a.addRecording(session, track: "purged twice")
        await a.sync.scanNow()
        try await a.editDetails(session, name: "Named", notes: "Notes")
        try await a.trim(session, SessionTrim(start: 1, end: 10))
        await a.syncNow()
        await b.syncNow()
        clock.advance(10)
        _ = try await a.delete(session)
        await a.syncNow()
        await b.syncNow()
        try b.deleteForGood(session)
        do {
            try await a.withReadOnly(a.trimsDirectory) { try a.deleteForGood(session) }
            XCTFail("the trim couldn't be removed")
        } catch {}

        clock.advance(10)
        try await a.recover(session)
        await a.syncNow()
        await b.syncNow()

        let named = SessionDetails(name: "Named", notes: "Notes")
        XCTAssertEqual(try a.details(session), named)
        XCTAssertEqual(try b.details(session), named)
        XCTAssertEqual(try b.trims.load(sessionId: session), try SessionTrim(start: 1, end: 10))
    }

    /// (c) A deletes an unnamed session; B names it first, uploads that, then fetches the
    /// deletion and deletes it for good. A's undo brings B's name back on B.
    func testUndoRestoresAFirstNameThePurgingPhoneAdded() async throws {
        let (a, b) = try await twoSyncedPhones()
        let session = UUID()
        try a.addRecording(session, track: "unnamed")
        await a.sync.scanNow()
        await a.syncNow()
        await b.syncNow()

        clock.advance(10)
        _ = try await a.delete(session)
        await a.syncNow()
        clock.advance(10)
        try await b.editDetails(session, name: "B's name", notes: "")
        try await b.transport.sendChanges()
        await b.syncNow()
        try b.deleteForGood(session)

        clock.advance(10)
        try await a.recover(session)
        await a.syncNow()
        await b.syncNow()

        XCTAssertNotNil(b.storage.historyFolder(for: session))
        XCTAssertEqual(try a.details(session)?.name, "B's name")
        XCTAssertEqual(try b.details(session)?.name, "B's name")
    }

    /// (d) After a crash lost A's change tags, its saves after the undo conflict, some with
    /// the very version the zone holds. B, which deleted the session for good, still gets
    /// the name back with the recording.
    func testAConflictWithTheSameVersionDoesNotLoseTheRestore() async throws {
        let (a, b) = try await twoSyncedPhones()
        let session = UUID()
        try a.addRecording(session, track: "stale tags")
        await a.sync.scanNow()
        try await a.editDetails(session, name: "Named", notes: "")
        await a.syncNow()
        await b.syncNow()
        clock.advance(10)
        _ = try await a.delete(session)
        await a.syncNow()
        await b.syncNow()
        try b.deleteForGood(session)

        clock.advance(10)
        try await a.recover(session)
        await a.transport.forgetChangeTags()
        await a.syncNow()
        await a.syncNow()
        await b.syncNow()

        XCTAssertNotNil(b.storage.historyFolder(for: session))
        XCTAssertEqual(try b.details(session)?.name, "Named")
    }

    /// A phone that only ever saw the deletion (it turned sync on afterwards) keeps no trace
    /// of the name or trim, and gets both when the deletion is undone: it pulls them.
    func testUndoReachesAPhoneThatSawOnlyTheDeletion() async throws {
        let (a, b) = try await twoSyncedPhones()
        let session = UUID()
        try a.addRecording(session, track: "seen deleted")
        await a.sync.scanNow()
        try await a.editDetails(session, name: "Seen", notes: "Deleted first")
        try await a.trim(session, SessionTrim(start: 3, end: 30))
        await a.syncNow()
        await b.syncNow()
        clock.advance(10)
        _ = try await a.delete(session)
        await a.syncNow()
        let c = phone("C", keys: a.keys)
        await c.sync.turnOn()
        await c.syncNow()
        XCTAssertNil(c.storage.historyFolder(for: session))
        XCTAssertNil(try c.trims.load(sessionId: session))
        try c.assertKeepsNothingOf(session)

        clock.advance(10)
        try await a.recover(session)
        await a.syncNow()
        await c.syncNow()

        XCTAssertNotNil(c.storage.historyFolder(for: session))
        XCTAssertEqual(try c.details(session), SessionDetails(name: "Seen", notes: "Deleted first"))
        XCTAssertEqual(try c.trims.load(sessionId: session), try SessionTrim(start: 3, end: 30))
        XCTAssertTrue(c.store.state.toPull.isEmpty)
    }

    /// A pull that can't run (offline) stays to do, across a relaunch, and runs once it can.
    func testARestoreThatCannotPullYetPullsAfterARelaunch() async throws {
        let (a, b) = try await twoSyncedPhones()
        let session = UUID()
        try a.addRecording(session, track: "pulled later")
        await a.sync.scanNow()
        try await a.editDetails(session, name: "Pulled later", notes: "")
        await a.syncNow()
        await b.syncNow()
        clock.advance(10)
        _ = try await a.delete(session)
        await a.syncNow()
        await b.syncNow()
        try b.deleteForGood(session)

        clock.advance(10)
        try await a.recover(session)
        await a.syncNow()
        await b.transport.setFailPulls(true)
        await b.syncNow()
        XCTAssertNotNil(b.storage.historyFolder(for: session))
        XCTAssertNil(try b.details(session))
        XCTAssertEqual(b.store.state.toPull, [session])

        let relaunched = phone("B", keys: a.keys)
        XCTAssertEqual(relaunched.store.state.toPull, [session], "kept across a relaunch")
        await relaunched.sync.start()
        XCTAssertEqual(try relaunched.details(session)?.name, "Pulled later")
        XCTAssertTrue(relaunched.store.state.toPull.isEmpty)
    }

    /// A name here that the ledger doesn't know and the zone never had is this phone's own:
    /// it is sent after the pull, not dropped.
    func testALocalNameTheZoneNeverHadIsSentAfterThePull() async throws {
        let (a, b) = try await twoSyncedPhones()
        let session = UUID()
        try a.addRecording(session, track: "local only")
        await a.sync.scanNow()
        await a.syncNow()
        await b.syncNow()
        clock.advance(10)
        _ = try await a.delete(session)
        await a.syncNow()
        await b.syncNow()
        // Written without a ledger entry (as by an app version without sync).
        try a.storage.lock.withLock {
            try a.storage.details.save(SessionDetails(name: "Local only", notes: ""), sessionId: session)
        }

        clock.advance(10)
        try await a.recover(session)
        await a.syncNow()
        await b.syncNow()

        XCTAssertNotNil(a.store.state.ledger.entry(for: .init(.sessionDetails, session)))
        XCTAssertEqual(try a.details(session)?.name, "Local only")
        XCTAssertEqual(try b.details(session)?.name, "Local only")
    }

    /// (d), as a crash would leave it: the restored recording was saved, but the phone lost
    /// the save's acknowledgement and change tag. Sending it again comes back as a conflict
    /// with the same version, which ends it; the other phone still restores the name, as it
    /// pulls it rather than waiting for this phone to send it.
    func testASameVersionConflictAfterACrashStillRestoresEverywhere() async throws {
        let (a, b) = try await twoSyncedPhones()
        let session = UUID()
        try a.addRecording(session, track: "crash after save")
        await a.sync.scanNow()
        try await a.editDetails(session, name: "Named", notes: "")
        await a.syncNow()
        await b.syncNow()
        clock.advance(10)
        _ = try await a.delete(session)
        await a.syncNow()
        await b.syncNow()
        try b.deleteForGood(session)

        clock.advance(10)
        try await a.recover(session)
        try await a.transport.sendChanges()
        let recording = SyncRecordID(.sessionRecording, session)
        await a.transport.forgetChangeTags()
        a.store.update { _ = $0.pending.insert(recording) }
        await a.syncNow()
        XCTAssertFalse(a.store.state.pending.contains(recording), "the same version is already in iCloud")
        await b.syncNow()

        XCTAssertNotNil(b.storage.historyFolder(for: session))
        XCTAssertEqual(try b.details(session)?.name, "Named")
    }

    // MARK: Fourth re-check (#340)

    /// B purged a named session and A undid the deletion: B has it back in History, its name
    /// still to pull. Shared by the tests below.
    // MARK: Routes and waypoints

    /// A route through `count` waypoints in open water (synthetic positions), planned on
    /// `phone`.
    @discardableResult
    private func plannedRoute(on phone: Phone, name: String = "Passage", count: Int = 3) async throws -> Route {
        let now = clock.now
        return try await phone.editRoutes { store in
            let route = try store.createRoute(named: name, at: now)
            for index in 0..<count {
                try store.addWaypoint(to: route.id, latitude: 10, longitude: -30 + Double(index) * 0.01, date: now)
            }
            return try XCTUnwrap(store.route(route.id))
        }
    }

    /// Syncs every phone in turn, `rounds` times.
    private func syncAll(_ phones: [Phone], rounds: Int = 2) async {
        for _ in 0..<rounds {
            for phone in phones { await phone.syncNow() }
        }
    }

    private func assertSameRoutes(_ a: Phone, _ b: Phone, file: StaticString = #filePath, line: UInt = #line) throws {
        let (libraryA, libraryB) = (try a.routeLibrary, try b.routeLibrary)
        XCTAssertEqual(Set(libraryA.routes), Set(libraryB.routes), "routes", file: file, line: line)
        XCTAssertEqual(Set(libraryA.waypoints), Set(libraryB.waypoints), "waypoints", file: file, line: line)
        XCTAssertEqual(a.store.state.ledger.entries, b.store.state.ledger.entries, "ledgers", file: file, line: line)
        XCTAssertTrue(a.store.state.pending.isEmpty, "A sent everything", file: file, line: line)
        XCTAssertTrue(b.store.state.pending.isEmpty, "B sent everything", file: file, line: line)
        XCTAssertTrue(a.store.state.unapplied.isEmpty && b.store.state.unapplied.isEmpty, file: file, line: line)
    }

    func testRoutesAndWaypointsSyncEditsAndDeletions() async throws {
        let (a, b) = try await twoSyncedPhones()
        let route = try await plannedRoute(on: a)
        await syncAll([a, b])
        try assertSameRoutes(a, b)
        XCTAssertEqual(try b.routeLibrary.waypoints(of: route.id)?.map(\.name), ["WP1", "WP2", "WP3"])
        XCTAssertEqual(try b.routeLibrary.route(route.id)?.name, "Passage")

        // Renamed and a waypoint moved on B.
        clock.advance(10)
        let moved = try XCTUnwrap(try b.routeLibrary.waypoints(of: route.id)?[1])
        let now = clock.now
        try await b.editRoutes { store in
            try store.renameRoute(route.id, to: "Harbor run", at: now)
            try store.moveWaypoint(moved.id, in: route.id, latitude: 10.02, longitude: -29.99, date: now)
        }
        await syncAll([b, a])
        try assertSameRoutes(a, b)
        XCTAssertEqual(try a.routeLibrary.route(route.id)?.name, "Harbor run")
        XCTAssertEqual(try a.routeLibrary.waypoints(of: route.id)?[1].latitude, 10.02)

        // A waypoint removed on A goes on B too, with its record.
        clock.advance(10)
        let removed = try XCTUnwrap(try a.routeLibrary.waypoints(of: route.id)?.first)
        try await a.editRoutes { try $0.removeWaypoint(at: 0, from: route.id, date: now) }
        await syncAll([a, b])
        try assertSameRoutes(a, b)
        XCTAssertFalse(try b.routeLibrary.waypoints.contains { $0.id == removed.id })
        XCTAssertEqual(b.store.state.ledger.entry(for: .init(.waypoint, removed.id))?.isTombstone, true)

        // The route deleted on A: nothing of it stays on B.
        clock.advance(10)
        try await a.editRoutes { try $0.deleteRoute(route.id) }
        await syncAll([a, b])
        try assertSameRoutes(a, b)
        XCTAssertTrue(try b.routeLibrary.routes.isEmpty)
        XCTAssertTrue(try b.routeLibrary.waypoints.isEmpty)
    }

    /// #386: edits the app wrote but didn't record before it stopped (a crash between the
    /// write and the ledger) are recorded after a relaunch, before anything is fetched, and
    /// reach the other phone: a session's name, a session's deletion and a route edit.
    func testEditsWrittenButNotRecordedBeforeACrashAreSentAfterARelaunch() async throws {
        let keychain = MemorySyncKeyStore()
        let a = phone("A", keys: keychain)
        let b = phone("B", keys: keychain)
        let (named, deleted) = (UUID(), UUID())
        try a.addRecording(named, track: "first")
        try a.addRecording(deleted, track: "second")
        await a.sync.turnOn()
        await b.sync.turnOn()
        clock.advance(10)
        try await a.editDetails(named, name: "Before", notes: "")
        let route = try await plannedRoute(on: a)
        await syncAll([a, b])
        XCTAssertEqual(try b.details(named), SessionDetails(name: "Before", notes: ""))
        XCTAssertEqual(try b.routeLibrary.route(route.id)?.name, "Passage")

        // Each write happens with its note written down first; the app stops before the
        // ledger records any of them.
        clock.advance(10)
        let details = SyncRecordID(.sessionDetails, named)
        let recording = SyncRecordID(.sessionRecording, deleted)
        try a.intend(details)
        try a.storage.lock.withLock {
            try a.storage.details.save(SessionDetails(name: "After", notes: ""), sessionId: named)
        }
        try a.intend(recording)
        try a.storage.lock.withLock {
            let folder = try XCTUnwrap(a.storage.historyFolder(for: deleted))
            _ = try a.storage.recentlyDeleted.moveIn(folder, now: clock.now)
        }
        try a.store.beginRouteEdit(RouteLibrarySnapshot(try a.routeLibrary), at: clock.now)
        var written = try RouteStore(root: a.storage.routes.root)
        try written.renameRoute(route.id, to: "Renamed", at: clock.now)
        let before = a.store.state.ledger
        XCTAssertEqual(before.entry(for: recording)?.isTombstone, false, "not recorded")

        let relaunched = phone("A", keys: keychain)
        await relaunched.sync.start()
        let state = relaunched.store.state
        XCTAssertTrue(state.intents.isEmpty)
        XCTAssertNil(state.routeEdit)
        XCTAssertEqual(state.ledger.entry(for: recording)?.isTombstone, true)
        XCTAssertGreaterThan(
            try XCTUnwrap(state.ledger.entry(for: details)).stamp, try XCTUnwrap(before.entry(for: details)).stamp)
        await syncAll([relaunched, b])
        XCTAssertEqual(try b.details(named), SessionDetails(name: "After", notes: ""))
        XCTAssertNotNil(b.storage.deletedEntry(for: deleted), "in Recently Deleted on B too")
        try assertSameRoutes(relaunched, b)
        XCTAssertEqual(try b.routeLibrary.route(route.id)?.name, "Renamed")
    }

    /// #386: a note written down for an edit that never wrote (the app stopped first) only
    /// gives what is there a newer stamp; a recording still in History isn't deleted.
    func testANoteForAnEditThatNeverWroteChangesNothing() async throws {
        let (a, b) = try await twoSyncedPhones()
        let session = UUID()
        try a.addRecording(session, track: "kept")
        await a.sync.scanNow()
        await syncAll([a, b])
        let recording = SyncRecordID(.sessionRecording, session)
        XCTAssertEqual(a.store.state.ledger.entry(for: recording)?.isTombstone, false)
        try a.intend(recording)
        try a.store.beginRouteEdit(RouteLibrarySnapshot(try a.routeLibrary), at: clock.now)
        let before = a.store.state.ledger

        let relaunched = phone("A", keys: a.keys)
        await relaunched.sync.start()
        XCTAssertTrue(relaunched.store.state.intents.isEmpty)
        XCTAssertNil(relaunched.store.state.routeEdit)
        XCTAssertEqual(relaunched.store.state.ledger.entries, before.entries)
        await syncAll([relaunched, b])
        XCTAssertNotNil(try b.storage.lock.withLock { b.storage.historyFolder(for: session) })
    }

    /// #386: a note for a name change that never wrote doesn't give the old name a new
    /// stamp at the relaunch, which would win over a newer name from another phone.
    func testANoteForADetailsEditThatNeverWroteKeepsANewerEditFromElsewhere() async throws {
        let (a, b) = try await twoSyncedPhones()
        let session = UUID()
        try a.addRecording(session, track: "named")
        await a.sync.scanNow()
        try await a.editDetails(session, name: "Same", notes: "")
        await syncAll([a, b])
        XCTAssertEqual(try b.details(session), SessionDetails(name: "Same", notes: ""))

        // B renames it; A, not synced since, starts its own rename and stops before saving.
        clock.advance(10)
        try await b.editDetails(session, name: "From B", notes: "")
        await syncAll([b])
        let details = SyncRecordID(.sessionDetails, session)
        try a.intend(details)
        let before = try XCTUnwrap(a.store.state.ledger.entry(for: details))

        clock.advance(100)
        let relaunched = phone("A", keys: a.keys)
        await relaunched.sync.start()
        XCTAssertTrue(relaunched.store.state.intents.isEmpty)
        await syncAll([relaunched, b])
        XCTAssertEqual(try relaunched.details(session), SessionDetails(name: "From B", notes: ""))
        XCTAssertEqual(try b.details(session), SessionDetails(name: "From B", notes: ""))
        XCTAssertGreaterThan(try XCTUnwrap(relaunched.store.state.ledger.entry(for: details)).stamp, before.stamp)
    }

    func testConflictingEditsOfARouteEndWithTheNewerOneEverywhere() async throws {
        let (a, b) = try await twoSyncedPhones()
        let route = try await plannedRoute(on: a)
        await syncAll([a, b])

        // Both rename it before hearing of the other; B's is newer.
        clock.advance(10)
        let first = clock.now
        try await a.editRoutes { try $0.renameRoute(route.id, to: "From A", at: first) }
        clock.advance(10)
        let second = clock.now
        try await b.editRoutes { try $0.renameRoute(route.id, to: "From B", at: second) }
        await syncAll([a, b])
        try assertSameRoutes(a, b)
        XCTAssertEqual(try a.routeLibrary.route(route.id)?.name, "From B")
    }

    /// A waypoint removed on A while B, later, moved another one of the same route: B's
    /// version of the route wins, so the removed waypoint comes back everywhere rather than
    /// leaving a route that names a deleted waypoint.
    func testAWaypointDeletedWhileANewerEditStillUsesItComesBack() async throws {
        let (a, b) = try await twoSyncedPhones()
        let route = try await plannedRoute(on: a)
        await syncAll([a, b])
        let points = try XCTUnwrap(try a.routeLibrary.waypoints(of: route.id))

        clock.advance(10)
        let first = clock.now
        try await a.editRoutes { try $0.removeWaypoint(at: 0, from: route.id, date: first) }
        clock.advance(10)
        let second = clock.now
        try await b.editRoutes {
            try $0.moveWaypoint(points[1].id, in: route.id, latitude: 10.03, longitude: -29.99, date: second)
        }
        await syncAll([a, b], rounds: 3)
        try assertSameRoutes(a, b)
        XCTAssertEqual(try a.routeLibrary.route(route.id)?.waypointIDs, points.map(\.id))
        XCTAssertEqual(try a.routeLibrary.waypoints(of: route.id)?[1].latitude, 10.03)
        XCTAssertEqual(a.store.state.ledger.entry(for: .init(.waypoint, points[0].id))?.isTombstone, false)
    }

    func testADeletedRouteStaysDeletedOverAnOlderEditAndComesBackForANewerOne() async throws {
        let (a, b) = try await twoSyncedPhones()
        let route = try await plannedRoute(on: a, name: "Older edit")
        await syncAll([a, b])

        // B's move is older than A's deletion: the route is gone everywhere.
        clock.advance(10)
        let moveTime = clock.now
        let point = try XCTUnwrap(try b.routeLibrary.waypoints(of: route.id)?[1])
        try await b.editRoutes {
            try $0.moveWaypoint(point.id, in: route.id, latitude: 10.05, longitude: -29.99, date: moveTime)
        }
        clock.advance(10)
        try await a.editRoutes { try $0.deleteRoute(route.id) }
        await syncAll([a, b], rounds: 3)
        try assertSameRoutes(a, b)
        XCTAssertTrue(try b.routeLibrary.routes.isEmpty)
        XCTAssertTrue(try b.routeLibrary.waypoints.isEmpty)

        // Deleted on A, then renamed on B later: B's edit brings it back, whole, on A.
        let kept = try await plannedRoute(on: a, name: "Newer edit")
        await syncAll([a, b])
        clock.advance(10)
        try await a.editRoutes { try $0.deleteRoute(kept.id) }
        clock.advance(10)
        let renameTime = clock.now
        try await b.editRoutes { try $0.renameRoute(kept.id, to: "Kept", at: renameTime) }
        await syncAll([a, b], rounds: 3)
        try assertSameRoutes(a, b)
        XCTAssertEqual(try a.routeLibrary.route(kept.id)?.name, "Kept")
        XCTAssertEqual(try a.routeLibrary.waypoints(of: kept.id)?.count, 3)
        for waypoint in kept.waypointIDs {
            let entry = a.store.state.ledger.entry(for: .init(.waypoint, waypoint))
            XCTAssertEqual(entry?.isTombstone, false, "live again")
        }
    }

    func testRoutesPlannedBeforeSyncWasSetUpAreSent() async throws {
        let keychain = MemorySyncKeyStore()
        let a = phone("A", keys: keychain)
        let b = phone("B", keys: keychain)
        let route = try await plannedRoute(on: a)
        XCTAssertNil(a.store.state.ledger.entry(for: .init(.route, route.id)), "no ledger before sync")
        await a.sync.turnOn()
        await b.sync.turnOn()
        await syncAll([a, b])
        try assertSameRoutes(a, b)
        XCTAssertEqual(try b.routeLibrary.waypoints(of: route.id)?.count, 3)
    }

    func testNoRouteOrWaypointReachesTheZoneInTheClear() async throws {
        let (a, b) = try await twoSyncedPhones()
        let route = try await plannedRoute(on: a, name: "Secret Anchorage Run")
        await syncAll([a, b])
        XCTAssertEqual(try b.routeLibrary.route(route.id)?.name, "Secret Anchorage Run", "the test synced something")
        let waypoint = try XCTUnwrap(try a.routeLibrary.waypoints(of: route.id)?.first)
        let stored = await cloud.storedBytes()
        let needles = [
            route.id.uuidString, route.id.uuidString.lowercased(), waypoint.id.uuidString.lowercased(),
            "Secret Anchorage Run", "WP1", "route/", "waypoint", "latitude", "waypointIDs",
        ]
        for needle in needles {
            for data in stored {
                XCTAssertNil(data.range(of: Data(needle.utf8)), "the zone holds \(needle) in the clear")
            }
        }
    }

    private func purgedOnBThenRecoveredOnA(name: String = "Named") async throws -> (Phone, Phone, UUID) {
        let (a, b) = try await twoSyncedPhones()
        let session = UUID()
        try a.addRecording(session, track: "purged on B")
        await a.sync.scanNow()
        try await a.editDetails(session, name: name, notes: "")
        await a.syncNow()
        await b.syncNow()
        clock.advance(10)
        _ = try await a.delete(session)
        await a.syncNow()
        await b.syncNow()
        try b.deleteForGood(session)
        clock.advance(10)
        try await a.recover(session)
        await a.syncNow()
        return (a, b, session)
    }

    /// Re-check 4, finding 1: a pull doesn't hand a send already sealed the zone's current
    /// change tag, so a stale version sealed before the pull conflicts instead of replacing
    /// a newer one in iCloud.
    func testASaveSealedBeforeAPullNeverOverwritesANewerVersion() async throws {
        let (a, b) = try await twoSyncedPhones()
        let session = UUID()
        try a.addRecording(session, track: "sealed before the pull")
        await a.sync.scanNow()
        await a.syncNow()
        await b.syncNow()
        // A trims first and hasn't sent it; B trims later and sends.
        try await a.trim(session, SessionTrim(start: 1, end: 10))
        clock.advance(10)
        try await b.trim(session, SessionTrim(start: 2, end: 20))
        await b.syncNow()
        let trim = SyncRecordID(.sessionTrim, session)
        let newest = try XCTUnwrap(b.store.state.ledger.entry(for: trim)?.stamp)

        // A seals its older trim, and pulls the session's records before the save lands.
        await a.transport.holdNextSaveAfterSealing()
        let sending = Task { try await a.transport.sendChanges() }
        await a.transport.waitUntilSaveHeld()
        a.store.update { _ = $0.toPull.insert(session) }
        await a.sync.localChangesRecorded()
        await a.transport.releaseSave()
        try await sending.value

        let name = try XCTUnwrap(try a.opaqueName(for: trim))
        let key = try XCTUnwrap(try a.keys.keys(preferring: a.store.state.pinnedKey).first)
        let records = await cloud.records
        let stored = try XCTUnwrap(records[name])
        XCTAssertEqual(try Envelope.open(stored.envelope, named: name, with: key).stamp, newest)
        await a.syncNow()
        await b.syncNow()
        XCTAssertEqual(try a.trims.load(sessionId: session), try SessionTrim(start: 2, end: 20))
        XCTAssertEqual(try b.trims.load(sessionId: session), try SessionTrim(start: 2, end: 20))
    }

    /// Re-check 4, finding 2: B's "Delete Permanently" removed the details but failed on the
    /// trim, so the session stayed in Recently Deleted. A's undo restores it from there, and
    /// B still pulls the name it dropped.
    func testARestoreFromAPartlyPurgedSessionStillPulls() async throws {
        let (a, b) = try await twoSyncedPhones()
        let session = UUID()
        try a.addRecording(session, track: "partly purged on B")
        await a.sync.scanNow()
        try await a.editDetails(session, name: "Named", notes: "")
        try await a.trim(session, SessionTrim(start: 1, end: 10))
        await a.syncNow()
        await b.syncNow()
        clock.advance(10)
        _ = try await a.delete(session)
        await a.syncNow()
        await b.syncNow()
        do {
            try await b.withReadOnly(b.trimsDirectory) { try b.deleteForGood(session) }
            XCTFail("the trim couldn't be removed")
        } catch {}
        XCTAssertNotNil(b.storage.deletedEntry(for: session))
        XCTAssertNil(try b.details(session))

        clock.advance(10)
        try await a.recover(session)
        await a.syncNow()
        await b.syncNow()

        XCTAssertNotNil(b.storage.historyFolder(for: session))
        XCTAssertEqual(try b.details(session)?.name, "Named")
        XCTAssertEqual(try b.trims.load(sessionId: session), try SessionTrim(start: 1, end: 10))
    }

    /// Re-check 4, finding 2: B wrote the revived recording into History, then stopped before
    /// its state was saved. The fetch replays the recording, already there, and B still
    /// pulls the name.
    func testACrashAfterARestoredRecordingWasWrittenStillPulls() async throws {
        let (a, b, session) = try await purgedOnBThenRecoveredOnA()
        let saved = root.appendingPathComponent("B-sync-before")
        try FileManager.default.copyItem(at: b.store.directory, to: saved)
        await b.transport.setFailPulls(true)
        await b.syncNow()
        XCTAssertNotNil(b.storage.historyFolder(for: session))

        // The state (and fetch cursor) as they were on disk before that pass.
        try FileManager.default.removeItem(at: b.store.directory)
        try FileManager.default.copyItem(at: saved, to: b.store.directory)
        let relaunched = phone("B", keys: a.keys)
        await relaunched.sync.start()

        XCTAssertNotNil(relaunched.storage.historyFolder(for: session))
        XCTAssertEqual(try relaunched.details(session)?.name, "Named")
        XCTAssertTrue(relaunched.store.state.toPull.isEmpty)
    }

    /// Re-check 4, finding 3: a version that failed to apply is dropped with the session's
    /// metadata, so a session deleted for good keeps no sealed copy of its name either.
    func testDeletingForGoodDropsAVersionThatFailedToApply() async throws {
        let (_, b, session) = try await purgedOnBThenRecoveredOnA(name: "Secret name")
        try await b.withReadOnly(b.detailsDirectory) { await b.syncNow() }
        XCTAssertNotNil(b.storage.historyFolder(for: session))
        XCTAssertFalse(b.store.state.unapplied.isEmpty, "the pulled name couldn't be written")

        await b.sync.turnOff()
        _ = try await b.delete(session)
        try b.deleteForGood(session)

        try b.assertKeepsNothingOf(session)
        XCTAssertTrue(b.store.state.unapplied.isEmpty)
        XCTAssertFalse(b.store.state.toPull.contains(session))
    }

    /// Re-check 4, finding 4: a pull still in flight when the person removes sync from
    /// iCloud and turns it on again (a new zone) can't turn the new sync off when it comes
    /// back saying the old zone is missing.
    func testAPullFromBeforeRemovalCannotTurnTheNewSyncOff() async throws {
        let (_, b, _) = try await purgedOnBThenRecoveredOnA()
        await b.transport.holdNextPull()
        let syncing = Task { await b.syncNow() }
        await b.transport.waitUntilPullHeld()
        try await b.sync.removeFromICloud()
        await b.sync.turnOn()
        XCTAssertTrue(b.store.state.isEnabled)

        await b.transport.releasePull(failing: .zoneMissing)
        await syncing.value

        XCTAssertTrue(b.store.state.isEnabled, "sync stays on")
        XCTAssertNil(b.store.state.notice)
        let status = await b.status
        XCTAssertTrue(status.isEnabled)
    }

    /// Re-check 4, finding 5: a state written before `unapplied` and `toPull` existed still
    /// loads, with its ledger.
    func testAStateWithoutTheNewerFieldsStillLoads() throws {
        let a = phone("A", keys: MemorySyncKeyStore())
        let session = UUID()
        a.store.update { state in
            state.isEnabled = true
            state.ledger.recordLocalChange(to: .init(.sessionRecording, session), now: clock.now.timeIntervalSince1970)
            state.pending.insert(.init(.sessionRecording, session))
        }
        a.store.flush()
        let ledger = a.store.state.ledger
        let file = a.store.directory.appendingPathComponent("state.json")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        json["unapplied"] = nil
        json["toPull"] = nil
        try JSONSerialization.data(withJSONObject: json).write(to: file)

        let loaded = SyncStateStore(directory: a.store.directory)
        XCTAssertTrue(loaded.exists)
        XCTAssertEqual(loaded.state.ledger, ledger)
        XCTAssertTrue(loaded.state.isEnabled)
        XCTAssertEqual(loaded.state.pending, [.init(.sessionRecording, session)])
        XCTAssertTrue(loaded.state.unapplied.isEmpty)
        XCTAssertTrue(loaded.state.toPull.isEmpty)
    }

    /// A trim cleared back to the original and a name cleared to nothing sync like any edit.
    func testClearingATrimOrNameSyncs() async throws {
        let (a, b) = try await twoSyncedPhones()
        let session = UUID()
        try a.addRecording(session, track: "cleared")
        await a.sync.scanNow()
        try await a.editDetails(session, name: "Named", notes: "Notes")
        try await a.trim(session, SessionTrim(start: 1, end: 10))
        await a.syncNow()
        await b.syncNow()
        XCTAssertNotNil(try b.details(session))

        clock.advance(10)
        try await a.editDetails(session, name: "", notes: "")
        try await a.clearTrim(session)
        await a.syncNow()
        await b.syncNow()
        XCTAssertNil(try b.details(session))
        XCTAssertNil(try b.trims.load(sessionId: session))
    }

    /// (e) The engine state fails to save again on the first retry: the retries go on, with
    /// backoff, until it is saved.
    func testAnEngineStateThatFailsTwiceIsStillSaved() async throws {
        let a = phone("A", keys: MemorySyncKeyStore(), retryBase: .milliseconds(20))
        await a.sync.turnOn()
        let engineFile = a.store.directory.appendingPathComponent("engine-state.json")
        try? FileManager.default.removeItem(at: engineFile)
        try FileManager.default.createDirectory(
            at: engineFile.appendingPathComponent("blocker"), withIntermediateDirectories: true)
        try a.addRecording(UUID(), track: "moves the cursor")
        await a.sync.scanNow()
        await a.syncNow()
        XCTAssertTrue(a.store.lastWriteFailed)
        // The first retries fail too.
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(a.store.lastWriteFailed)

        try FileManager.default.removeItem(at: engineFile)
        for _ in 0..<100 where a.store.lastWriteFailed {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertFalse(a.store.lastWriteFailed, "a later retry saved it")
        XCTAssertNotNil(a.store.engineState)
    }
}

/// A flag a task sets and the test reads.
final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

/// A clock the test moves on.
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date

    init(_ start: Date) { value = start }

    var now: Date { lock.withLock { value } }

    func advance(_ seconds: TimeInterval) { lock.withLock { value += seconds } }
}

/// A simulated iPhone: its own library, ledger, lock and connection to the shared zone.
final class Phone: @unchecked Sendable {
    let storage: SessionSyncStorage
    let store: SyncStateStore
    let keys: MemorySyncKeyStore
    let transport: FakeTransport
    let sync: SessionSync
    let clock: TestClock
    var trims: SessionTrimStore { storage.trims }
    let detailsDirectory: URL
    let trimsDirectory: URL
    /// The last data version of a recording this phone sealed before deleting it.
    private(set) var sealedRecordingVersionBeforeDeletion: SealedRecord?

    init(
        directory: URL, cloud: FakeCloud, keys: MemorySyncKeyStore, clock: TestClock, retryBase: Duration,
        voyages: Bool = true, lock: NSLock = NSLock()
    ) {
        store = SyncStateStore(directory: directory.appendingPathComponent("Sync"))
        var storage = SessionSyncStorage(
            recordingsRoot: directory.appendingPathComponent("Recordings"),
            recentlyDeleted: RecentlyDeleted(directory: directory.appendingPathComponent("RecentlyDeleted")),
            trims: SessionTrimStore(directory: directory.appendingPathComponent("Trims")),
            details: SessionDetailsStore(directory: directory.appendingPathComponent("Details")),
            staging: directory.appendingPathComponent("Sync/Incoming"), lock: lock,
            routes: RouteRepository(root: directory.appendingPathComponent("Routes"), sync: store))
        if voyages {
            storage.voyages = VoyageRepository(root: directory.appendingPathComponent("Voyages"), sync: store)
        }
        self.storage = storage
        detailsDirectory = directory.appendingPathComponent("Details")
        trimsDirectory = directory.appendingPathComponent("Trims")
        self.keys = keys
        self.clock = clock
        transport = FakeTransport(cloud: cloud)
        sync = SessionSync(
            store: store, storage: storage, keyStore: keys, transport: transport, now: { clock.now },
            retryBase: retryBase)
    }

    var status: SyncSnapshot {
        get async { await sync.snapshot() }
    }

    func syncNow() async { await sync.refresh() }

    /// A finished recording in History: `meta.json` and a GPS stream holding `track`.
    func addRecording(_ session: UUID, track: String) throws {
        let folder = storage.recordingsRoot.appendingPathComponent(session.uuidString.lowercased())
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let start = clock.now.timeIntervalSince1970 - 3600
        let meta = RawFormat.Meta(
            sessionId: session, sport: .kayak, startedAt: start, endedAt: start + 60,
            device: .init(kind: "phone", model: "iPhone0,0", os: "iOS 26.0"), app: .init(version: "0", build: "0"))
        try RawFormat.encodeMeta(meta).write(to: folder.appendingPathComponent(RawFormat.metaFileName))
        try Data("{\"note\":\"\(track)\"}\n".utf8).write(to: folder.appendingPathComponent("gps.ndjson"))
        try Data([0x1f, 0x8b, 1, 2, 3]).write(to: folder.appendingPathComponent(RecordingStore.trackFileName))
    }

    /// A finished recording made before raw format 2: device uptime in its clocks and motion,
    /// as `ExportFilesTests` builds one, with a derived track. Returns its folder.
    @discardableResult
    func addRecordingFromBeforeFormat2(_ session: UUID) throws -> URL {
        let folder = storage.recordingsRoot.appendingPathComponent(session.uuidString.lowercased())
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let start = clock.now.timeIntervalSince1970 - 3600
        let meta = RawFormat.Meta(
            sessionId: session, sport: .kayak, startedAt: start, endedAt: start + 60,
            device: .init(kind: "watch", model: "Watch0,0", os: "watchOS 26.0"), app: .init(version: "0", build: "0"))
        try RawFormat.V1.encodeMeta(meta, clock: .init(unix: start, uptime: 5_000))
            .write(to: folder.appendingPathComponent(RawFormat.metaFileName))
        let motion = try RawFormat.line(
            RawFormat.MotionLine(
                ts: 5_000.5, userAcceleration: .zero, gravity: .zero, rotationRate: .zero, attitude: .identity))
        try Gzip.compress(motion).write(to: folder.appendingPathComponent("motion.ndjson.gz"))
        try Gzip.compress(RawFormat.line(RawFormat.V1.ClockAnchor(unix: start + 1, uptime: 5_001)))
            .write(to: folder.appendingPathComponent("clock.ndjson.gz"))
        try Data("{\"note\":\"recorded\"}\n".utf8).write(to: folder.appendingPathComponent("gps.ndjson"))
        try Data([0x1f, 0x8b, 1, 2, 3]).write(to: folder.appendingPathComponent(RecordingStore.trackFileName))
        return folder
    }

    /// The text of a recording's files, gzipped ones decompressed (the derived track left out).
    static func text(in folder: URL) throws -> String {
        try RecordingContainer.files(in: folder).filter { RecordingContainer.isRaw($0.name) }.map { file in
            String(decoding: Gzip.isGzipped(file.data) ? try Gzip.decompress(file.data) : file.data, as: UTF8.self)
        }.joined()
    }

    func rawFiles(_ session: UUID) throws -> [RecordingContainer.File] {
        let folder = try XCTUnwrap(storage.historyFolder(for: session))
        return try RecordingContainer.files(in: folder).filter { RecordingContainer.isRaw($0.name) }
    }

    func details(_ session: UUID) throws -> SessionDetails? {
        try storage.details.load(sessionId: session)
    }

    func opaqueName(for id: SyncRecordID) throws -> String? {
        try keys.keys(preferring: store.state.pinnedKey).first?.opaqueName(for: id)
    }

    /// An authentic details envelope with an old stamp, as a zone could replay.
    func sealed(_ id: SyncRecordID, name: String, revision: Int64) throws -> SealedRecord? {
        guard let key = try keys.keys(preferring: store.state.pinnedKey).first else { return nil }
        let body = try SessionRecordBodies.encode(SessionDetails(name: name))
        return try Envelope.seal(
            SyncRecord(id: id, stamp: SyncStamp(revision: revision, device: store.state.ledger.device), body: .data(body)),
            with: key)
    }

    // The library's write paths: write under the lock, record the change, queue it.

    /// The route library as it is now.
    var routeLibrary: RouteStore {
        get throws { try storage.routes.current() }
    }

    /// A route edit, as `RouteLibrary` makes one: through the repository, which records it.
    @discardableResult
    func editRoutes<T>(_ body: (inout RouteStore) throws -> T) async throws -> T {
        let result = try storage.routes.edit(at: clock.now, body)
        await sync.localChangesRecorded()
        return result
    }

    var voyageLibrary: VoyageStore {
        get throws { try XCTUnwrap(storage.voyages).current() }
    }

    /// A voyage edit that syncs, as `VoyageRecorder` makes one: through the repository,
    /// which records it.
    @discardableResult
    func editVoyages<T>(intending: [SyncRecordID] = [], _ body: (inout VoyageStore) throws -> T) async throws -> T {
        let result = try XCTUnwrap(storage.voyages).edit(intending: intending, at: clock.now, body)
        await sync.localChangesRecorded()
        return result
    }

    /// A voyage change that doesn't sync (a leg starting, a fix), as `VoyageRecorder` makes one.
    @discardableResult
    func updateVoyages<T>(_ body: (inout VoyageStore) throws -> T) throws -> T {
        try XCTUnwrap(storage.voyages).update(body)
    }

    /// Writes down an edit about to change `id`, as `SessionLibrary.journalingSyncChange`
    /// does before its write.
    func intend(_ id: SyncRecordID, deletes: Bool? = nil) throws {
        let body: Data? = try id.kind == .sessionRecording ? nil : storage.lock.withLock { try storage.body(for: id) }
        XCTAssertTrue(try store.intend(id, at: clock.now, bodyBefore: body, deletes: deletes))
    }

    func editDetails(_ session: UUID, name: String, notes: String) async throws {
        try storage.lock.withLock {
            try storage.details.save(SessionDetails(name: name, notes: notes), sessionId: session)
            store.recordLocalChange(to: .init(.sessionDetails, session), now: clock.now)
        }
        await sync.localChangesRecorded()
    }

    /// Back to the original recording, as `SessionLibrary.updateTrim(nil)`.
    func clearTrim(_ session: UUID) async throws {
        try storage.lock.withLock {
            try storage.trims.restoreOriginal(sessionId: session)
            store.recordLocalChange(to: .init(.sessionTrim, session), now: clock.now)
        }
        await sync.localChangesRecorded()
    }

    func trim(_ session: UUID, _ trim: SessionTrim) async throws {
        try storage.lock.withLock {
            try storage.trims.save(trim, sessionId: session)
            store.recordLocalChange(to: .init(.sessionTrim, session), now: clock.now)
        }
        await sync.localChangesRecorded()
    }

    func delete(_ session: UUID) async throws -> Date {
        let id = SyncRecordID(.sessionRecording, session)
        if let key = try keys.keys(preferring: store.state.pinnedKey).first,
            let entry = store.state.ledger.entry(for: id), !entry.isTombstone,
            let body = try storage.lock.withLock({ try storage.body(for: id) })
        {
            sealedRecordingVersionBeforeDeletion = try Envelope.seal(
                SyncRecord(id: id, stamp: entry.stamp, body: .data(body)), with: key)
        }
        let deletedAt = try storage.lock.withLock {
            let folder = try XCTUnwrap(storage.historyFolder(for: session))
            let moved = try storage.recentlyDeleted.moveIn(folder, now: clock.now)
            store.recordLocalChange(to: id, isTombstone: true, now: moved.deletedAt)
            return moved.deletedAt
        }
        await sync.localChangesRecorded()
        return deletedAt
    }

    /// Runs `body` with `directory` read-only, as a full or failing disk would leave it.
    func withReadOnly(_ directory: URL, _ body: () async throws -> Void) async throws {
        try await withPermissions(0o555, at: directory, restore: 0o755, body)
    }

    /// Runs `body` with `file` unreadable.
    func withUnreadable(_ file: URL, _ body: () async throws -> Void) async throws {
        try await withPermissions(0o000, at: file, restore: 0o644, body)
    }

    private func withPermissions(
        _ mode: Int, at url: URL, restore: Int, _ body: () async throws -> Void
    ) async throws {
        let fm = FileManager.default
        try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        do {
            try await body()
        } catch {
            try? fm.setAttributes([.posixPermissions: restore], ofItemAtPath: url.path)
            throw error
        }
        try fm.setAttributes([.posixPermissions: restore], ofItemAtPath: url.path)
    }

    /// A copy of a recording's folder, as the watch keeps it until acknowledged.
    func copyOfRecording(_ session: UUID) throws -> URL {
        let folder = try XCTUnwrap(storage.historyFolder(for: session))
        let copy = storage.staging.deletingLastPathComponent().appendingPathComponent("Watch-\(session.uuidString)")
        try FileManager.default.createDirectory(
            at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: folder, to: copy)
        return copy
    }

    /// The watch sends a recording again: it lands in History under the transfer's lock.
    func receiveFromWatch(_ copy: URL, session: UUID) throws {
        try storage.lock.withLock {
            let destination = storage.recordingsRoot.appendingPathComponent(session.uuidString.lowercased())
            try FileManager.default.createDirectory(at: storage.recordingsRoot, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: copy, to: destination)
        }
    }

    /// Neither the ledger nor any record kept to apply later mentions the session's trim or
    /// details: a session deleted for good keeps no name or notes here.
    func assertKeepsNothingOf(_ session: UUID, file: StaticString = #filePath, line: UInt = #line) throws {
        store.flush()
        let state = try String(decoding: Data(contentsOf: store.directory.appendingPathComponent("state.json")), as: UTF8.self)
        for kind in [SyncRecordID.Kind.sessionTrim, .sessionDetails] {
            let id = SyncRecordID(kind, session)
            XCTAssertFalse(state.contains(id.rawValue), "the ledger still has \(kind)", file: file, line: line)
            if let name = try opaqueName(for: id) {
                XCTAssertFalse(state.contains(name), "a sealed \(kind) is kept", file: file, line: line)
            }
        }
        XCTAssertNil(try details(session), file: file, line: line)
    }

    /// Deletes a session from Recently Deleted for good, as `SessionLibrary.removePermanently`
    /// does: its name, notes and trim, then the recording.
    func deleteForGood(_ session: UUID) throws {
        try storage.lock.withLock {
            let entry = try XCTUnwrap(storage.deletedEntry(for: session))
            // As `SessionLibrary.removePermanently`: each forgotten right after its removal.
            try storage.dropMetadata(of: session) { store.forgetDropped($0) }
            try storage.recentlyDeleted.remove(entry)
        }
    }

    func recover(_ session: UUID) async throws {
        try storage.lock.withLock {
            let entry = try XCTUnwrap(storage.deletedEntry(for: session))
            try storage.recentlyDeleted.restore(entry, to: storage.recordingsRoot)
            store.recordRecovery(of: session, now: clock.now)
        }
        await sync.localChangesRecorded()
    }
}
