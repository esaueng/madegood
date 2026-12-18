import Foundation
import SyncKit
import WaterKit
import XCTest

@testable import MadeGood

/// Voyages, finished legs and log entries over device sync (#123; docs/formats.md, "Voyage
/// records"): end to end between simulated iPhones sharing an in-memory zone, as
/// `DeviceSyncTests` runs sessions and routes, and the repository's merge rules one record
/// at a time. Synthetic positions in open water near 10°N 30°W.
final class VoyageDeviceSyncTests: XCTestCase {
    private var root: URL!
    private var cloud: FakeCloud!
    private var clock: TestClock!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("VoyageSync-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        cloud = FakeCloud()
        clock = TestClock(Date(timeIntervalSince1970: 1_750_000_000))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func phone(_ name: String, keys: MemorySyncKeyStore, voyages: Bool = true) -> Phone {
        Phone(
            directory: root.appendingPathComponent(name), cloud: cloud, keys: keys, clock: clock,
            retryBase: .seconds(3600), voyages: voyages)
    }

    private func twoSyncedPhones() async -> (Phone, Phone) {
        let keychain = MemorySyncKeyStore()
        let a = phone("A", keys: keychain)
        let b = phone("B", keys: keychain)
        await a.sync.turnOn()
        await b.sync.turnOn()
        return (a, b)
    }

    private func syncAll(_ phones: [Phone], rounds: Int = 2) async {
        for _ in 0..<rounds {
            for phone in phones { await phone.syncNow() }
        }
    }

    private var now: TimeInterval { clock.now.timeIntervalSince1970 }

    private func position(_ time: TimeInterval) -> VoyagePosition {
        VoyagePosition(
            timestamp: time, latitude: 10, longitude: -30 + (time - 1_750_000_000) * 1e-5, horizontalAccuracy: 5,
            speed: 2, course: 90)
    }

    /// A leg started now on `phone`, with a fix every 10 s for `fixes` fixes. The clock
    /// ends at the last fix.
    @discardableResult
    private func recordLeg(on phone: Phone, in voyage: UUID, fixes: Int) throws -> VoyageLeg {
        let start = now
        let leg = try phone.updateVoyages { try $0.startLeg(in: voyage, at: start) }
        for index in 0..<fixes {
            if index > 0 { clock.advance(10) }
            let time = now
            try phone.updateVoyages { try $0.record(position(time), receivedAt: time) }
        }
        return leg
    }

    /// Ends the active leg on `phone` now, as the recorder does.
    private func endLeg(on phone: Phone) async throws {
        let leg = try XCTUnwrap(try phone.voyageLibrary.activeLeg)
        let time = now
        try await phone.editVoyages(intending: [.init(.legJournal, leg.id)]) { try $0.endLeg(at: time) }
    }

    private func addEntry(_ text: String, to voyage: UUID, on phone: Phone) async throws -> VoyageLogEntry {
        let entry = VoyageLogEntry(time: now, text: text)
        try await phone.editVoyages(intending: [.init(.voyageLog, entry.id)]) {
            try $0.addLogEntry(entry, to: voyage)
        }
        return entry
    }

    private func tracks(_ library: VoyageStore) throws -> [UUID: [VoyageTrackPoint]] {
        var tracks: [UUID: [VoyageTrackPoint]] = [:]
        for leg in library.voyages.flatMap(\.legs) where leg.endedAt != nil {
            tracks[leg.id] = try library.track(for: leg)
        }
        return tracks
    }

    private func assertSameVoyages(_ a: Phone, _ b: Phone, file: StaticString = #filePath, line: UInt = #line) throws {
        let (libraryA, libraryB) = (try a.voyageLibrary, try b.voyageLibrary)
        XCTAssertEqual(
            libraryA.voyages.sorted { $0.id < $1.id }, libraryB.voyages.sorted { $0.id < $1.id }, "voyages",
            file: file, line: line)
        XCTAssertEqual(try tracks(libraryA), try tracks(libraryB), "finished legs' fixes", file: file, line: line)
        XCTAssertEqual(a.store.state.ledger.entries, b.store.state.ledger.entries, "ledgers", file: file, line: line)
        XCTAssertTrue(a.store.state.pending.isEmpty, "A sent everything", file: file, line: line)
        XCTAssertTrue(b.store.state.pending.isEmpty, "B sent everything", file: file, line: line)
        XCTAssertTrue(a.store.state.unapplied.isEmpty && b.store.state.unapplied.isEmpty, file: file, line: line)
    }

    // MARK: End to end

    func testAVoyageItsFinishedLegsAndItsLogReachTheOtherPhone() async throws {
        let (a, b) = await twoSyncedPhones()
        let voyage = try await a.editVoyages { try $0.createVoyage(named: "Passage") }
        let leg = try recordLeg(on: a, in: voyage.id, fixes: 4)
        let entry = try await addEntry("Cast off", to: voyage.id, on: a)
        await syncAll([a, b])

        // The leg still records on A: B has the voyage and its entry, not the leg.
        XCTAssertEqual(try b.voyageLibrary.voyages.map(\.name), ["Passage"])
        XCTAssertEqual(try b.voyageLibrary.voyages.first?.log, [entry])
        XCTAssertEqual(try b.voyageLibrary.voyages.first?.legs, [])
        XCTAssertNil(a.store.state.ledger.entry(for: .init(.legJournal, leg.id)), "an active leg isn't sent")

        clock.advance(30)
        try await endLeg(on: a)
        await syncAll([a, b])
        try assertSameVoyages(a, b)
        let arrived = try XCTUnwrap(try b.voyageLibrary.voyages.first?.legs.first)
        XCTAssertEqual(arrived.id, leg.id)
        XCTAssertEqual(try b.voyageLibrary.track(for: arrived).count, 4)
        XCTAssertNil(try b.voyageLibrary.activeLeg)
    }

    func testLogEntryEditsAndDeletionsSyncAndTheNewerEditWins() async throws {
        let (a, b) = await twoSyncedPhones()
        let voyage = try await a.editVoyages { try $0.createVoyage(named: "Passage") }
        let reefed = try await addEntry("Reefed", to: voyage.id, on: a)
        let anchored = try await addEntry("Anchored", to: voyage.id, on: a)
        await syncAll([a, b])
        try assertSameVoyages(a, b)

        // Edited on both phones: B's later edit wins on both.
        clock.advance(10)
        var onA = reefed
        onA.text = "One reef"
        try await a.editVoyages(intending: [.init(.voyageLog, reefed.id)]) {
            try $0.updateLogEntry(onA, in: voyage.id)
        }
        clock.advance(10)
        var onB = reefed
        onB.text = "Two reefs"
        onB.fields = VoyageLogFields(windBeaufort: 6, reefs: 2)
        try await b.editVoyages(intending: [.init(.voyageLog, reefed.id)]) {
            try $0.updateLogEntry(onB, in: voyage.id)
        }
        await syncAll([a, b])
        try assertSameVoyages(a, b)
        XCTAssertEqual(try a.voyageLibrary.voyages.first?.log.first { $0.id == reefed.id }, onB)

        // Deleted on B: gone on A, with a tombstone.
        clock.advance(10)
        try await b.editVoyages(intending: [.init(.voyageLog, anchored.id)]) {
            try $0.deleteLogEntry(anchored.id, in: voyage.id)
        }
        await syncAll([b, a])
        try assertSameVoyages(a, b)
        XCTAssertEqual(try a.voyageLibrary.voyages.first?.log.map(\.id), [reefed.id])
        XCTAssertEqual(a.store.state.ledger.entry(for: .init(.voyageLog, anchored.id))?.isTombstone, true)
    }

    func testALegFromAnotherPhoneGoesBeforeTheLegRecordingHere() async throws {
        let (a, b) = await twoSyncedPhones()
        let voyage = try await a.editVoyages { try $0.createVoyage(named: "Passage") }
        await syncAll([a, b])
        let first = try recordLeg(on: a, in: voyage.id, fixes: 3)
        clock.advance(10)
        try await endLeg(on: a)

        // B starts the next leg before it has A's.
        clock.advance(600)
        let second = try recordLeg(on: b, in: voyage.id, fixes: 2)
        await syncAll([a, b])
        XCTAssertEqual(try b.voyageLibrary.voyages.first?.legs.map(\.id), [first.id, second.id])
        XCTAssertEqual(try b.voyageLibrary.activeLeg?.id, second.id, "B's leg still records")
        clock.advance(10)
        let time = now
        XCTAssertTrue(try b.updateVoyages { try $0.record(position(time), receivedAt: time) })
        XCTAssertEqual(try a.voyageLibrary.voyages.first?.legs.map(\.id), [first.id], "not yet on A")

        clock.advance(10)
        try await endLeg(on: b)
        await syncAll([b, a])
        try assertSameVoyages(a, b)
        XCTAssertEqual(try a.voyageLibrary.voyages.first?.legs.map(\.id), [first.id, second.id])
        XCTAssertEqual(try a.voyageLibrary.track(for: XCTUnwrap(a.voyageLibrary.voyages.first?.legs.last)).count, 3)
    }

    /// #386 for voyages: an edit written down, then written, before the app stopped and
    /// before the ledger recorded it, is recorded after a relaunch and reaches the other
    /// phone; one written down but never written changes nothing.
    func testAnEditCutShortBeforeItsRecordIsSentAfterARelaunch() async throws {
        let keychain = MemorySyncKeyStore()
        let a = phone("A", keys: keychain)
        let b = phone("B", keys: keychain)
        await a.sync.turnOn()
        await b.sync.turnOn()
        let voyage = try await a.editVoyages { try $0.createVoyage(named: "Passage") }
        let edited = try await addEntry("Reefed", to: voyage.id, on: a)
        let untouched = try await addEntry("Anchored", to: voyage.id, on: a)
        await syncAll([a, b])

        clock.advance(10)
        let repository = try XCTUnwrap(a.storage.voyages)
        for entry in [edited, untouched] {
            let id = SyncRecordID(.voyageLog, entry.id)
            let body = try repository.lock.withLock { try repository.body(for: id) }
            XCTAssertTrue(try a.store.intend(id, at: clock.now, bodyBefore: body))
        }
        var written = try VoyageStore(root: repository.root)
        var changed = edited
        changed.text = "Two reefs"
        try written.updateLogEntry(changed, in: voyage.id)
        let before = a.store.state.ledger

        let relaunched = phone("A", keys: keychain)
        await relaunched.sync.start()
        let state = relaunched.store.state
        XCTAssertTrue(state.intents.isEmpty)
        XCTAssertGreaterThan(
            try XCTUnwrap(state.ledger.entry(for: .init(.voyageLog, edited.id))).stamp,
            try XCTUnwrap(before.entry(for: .init(.voyageLog, edited.id))).stamp)
        XCTAssertEqual(
            state.ledger.entry(for: .init(.voyageLog, untouched.id)), before.entry(for: .init(.voyageLog, untouched.id)),
            "never written: nothing to send")
        await syncAll([relaunched, b])
        try assertSameVoyages(relaunched, b)
        XCTAssertEqual(try b.voyageLibrary.voyages.first?.log.first { $0.id == edited.id }?.text, "Two reefs")
    }

    /// Review of #396, finding 3: a deletion written before the app stopped, but not
    /// recorded, is recorded before another edit of the same entry (here the delete tried
    /// again, which fails: the entry is gone) can write down its own note over it.
    func testAnEditOfTheSameRecordBeforeRecoveryKeepsTheEditCutShort() async throws {
        let (a, b) = await twoSyncedPhones()
        let voyage = try await a.editVoyages { try $0.createVoyage(named: "Passage") }
        let entry = try await addEntry("Anchored", to: voyage.id, on: a)
        await syncAll([a, b])

        clock.advance(10)
        let id = SyncRecordID(.voyageLog, entry.id)
        let repository = try XCTUnwrap(a.storage.voyages)
        let body = try repository.lock.withLock { try repository.body(for: id) }
        XCTAssertTrue(try a.store.intend(id, at: clock.now, bodyBefore: body))
        var written = try VoyageStore(root: repository.root)
        try written.deleteLogEntry(entry.id, in: voyage.id)

        let relaunched = phone("A", keys: a.keys)
        clock.advance(10)
        do {
            try await relaunched.editVoyages(intending: [id]) { try $0.deleteLogEntry(entry.id, in: voyage.id) }
            XCTFail("the entry is gone")
        } catch {}
        XCTAssertEqual(relaunched.store.state.ledger.entry(for: id)?.isTombstone, true)
        XCTAssertTrue(relaunched.store.state.intents.isEmpty)
        await relaunched.sync.start()
        await syncAll([relaunched, b])
        try assertSameVoyages(relaunched, b)
        XCTAssertEqual(try b.voyageLibrary.voyages.first?.log, [])
    }

    /// Review of #396, finding 4: a voyage made here before sync was set up is sent even
    /// when one of its legs was stamped first (ended after setup, before the first scan).
    func testAVoyageMadeHereIsSentWhenALegInItWasStampedFirst() async throws {
        let keychain = MemorySyncKeyStore()
        let a = phone("A", keys: keychain)
        let b = phone("B", keys: keychain)
        let voyage = try await a.editVoyages { try $0.createVoyage(named: "Passage") }
        let leg = try recordLeg(on: a, in: voyage.id, fixes: 2)
        // Sync is set up (the ledger records edits) before the first scan.
        a.store.update { $0.acknowledgedWarning = true }
        XCTAssertTrue(a.store.exists)
        clock.advance(10)
        try await endLeg(on: a)
        XCTAssertNotNil(a.store.state.ledger.entry(for: .init(.legJournal, leg.id)))
        XCTAssertNil(a.store.state.ledger.entry(for: .init(.voyage, voyage.id)))

        await a.sync.turnOn()
        await b.sync.turnOn()
        await syncAll([a, b])
        XCTAssertNotNil(a.store.state.ledger.entry(for: .init(.voyage, voyage.id)))
        try assertSameVoyages(a, b)
    }

    /// A voyage added for a leg or entry from another device isn't stamped here by the
    /// scan; once its own record arrives it is no longer waited for.
    func testAVoyageAddedForARecordFromElsewhereIsNotStampedHere() throws {
        let sync = SyncStateStore(directory: root.appendingPathComponent("Sync-\(UUID().uuidString)"))
        sync.update { $0.acknowledgedWarning = true }
        let repository = repository(sync: sync)
        let voyage = VoyageRecordBodies.VoyageRef(id: UUID(), name: "Passage")
        let entry = VoyageLogEntry(time: 1_750_000_100, text: "Cast off")
        _ = try apply(
            incoming(.init(.voyageLog, entry.id), try VoyageRecordBodies.encodeLogEntry(entry, voyage: voyage)),
            to: repository)
        XCTAssertEqual(sync.state.voyagesFromSync, [voyage.id])
        let library = try repository.current()
        let ledger = SyncLedger(device: "here")
        XCTAssertNil(
            VoyageRepository.unstamped(in: library, ledger: ledger, fromSync: sync.state.voyagesFromSync)[
                .init(.voyage, voyage.id)])
        XCTAssertNotNil(VoyageRepository.unstamped(in: library, ledger: ledger, fromSync: [])[.init(.voyage, voyage.id)])

        _ = try apply(incoming(.init(.voyage, voyage.id), try VoyageRecordBodies.encodeVoyage(name: "Passage")), to: repository)
        XCTAssertEqual(sync.state.voyagesFromSync, [])
    }

    /// Re-check of #396: the note for a voyage added for another device's record is saved
    /// before the write, so the app stopping before the merge saves its state (a crash)
    /// still doesn't make the scan take the voyage for this device's own.
    func testTheNoteForAVoyageFromElsewhereOutlastsACrash() throws {
        let directory = root.appendingPathComponent("Sync-\(UUID().uuidString)")
        let sync = SyncStateStore(directory: directory)
        sync.update { $0.acknowledgedWarning = true }
        let repository = repository(sync: sync)
        let voyage = VoyageRecordBodies.VoyageRef(id: UUID(), name: "Passage")
        var elsewhere = try VoyageStore(root: root.appendingPathComponent("Elsewhere-\(UUID().uuidString)"))
        let made = try elsewhere.createVoyage(named: "Passage")
        try elsewhere.startLeg(in: made.id, at: 1_750_000_000)
        let leg = try elsewhere.endLeg(at: 1_750_000_100)
        _ = try apply(
            incoming(.init(.legJournal, leg.id), try VoyageRecordBodies.encodeLeg(leg, track: [], voyage: voyage)),
            to: repository)

        let relaunched = SyncStateStore(directory: directory)
        XCTAssertEqual(relaunched.state.voyagesFromSync, [voyage.id])
        let library = try VoyageStore(root: repository.root)
        XCTAssertNil(
            VoyageRepository.unstamped(
                in: library, ledger: relaunched.state.ledger, fromSync: relaunched.state.voyagesFromSync)[
                    .init(.voyage, voyage.id)])
    }

    func testVoyagesLoggedBeforeSyncWasSetUpAreSent() async throws {
        let keychain = MemorySyncKeyStore()
        let a = phone("A", keys: keychain)
        let b = phone("B", keys: keychain)
        let voyage = try await a.editVoyages { try $0.createVoyage(named: "Passage") }
        let leg = try recordLeg(on: a, in: voyage.id, fixes: 3)
        try await endLeg(on: a)
        let entry = try await addEntry("Arrived", to: voyage.id, on: a)
        // A leg still recording is left out.
        clock.advance(600)
        let active = try recordLeg(on: a, in: voyage.id, fixes: 1)
        XCTAssertNil(a.store.state.ledger.entry(for: .init(.voyage, voyage.id)), "no ledger before sync")

        await a.sync.turnOn()
        await b.sync.turnOn()
        await syncAll([a, b])
        let ledger = a.store.state.ledger
        XCTAssertNotNil(ledger.entry(for: .init(.voyage, voyage.id)))
        XCTAssertNotNil(ledger.entry(for: .init(.legJournal, leg.id)))
        XCTAssertNotNil(ledger.entry(for: .init(.voyageLog, entry.id)))
        XCTAssertNil(ledger.entry(for: .init(.legJournal, active.id)))
        XCTAssertEqual(try b.voyageLibrary.voyages.first?.legs.map(\.id), [leg.id])
        XCTAssertEqual(try b.voyageLibrary.voyages.first?.log, [entry])
        XCTAssertEqual(b.store.state.ledger.entries, ledger.entries)
    }

    func testNoVoyageLegOrLogEntryReachesTheZoneInTheClear() async throws {
        let (a, b) = await twoSyncedPhones()
        let voyage = try await a.editVoyages { try $0.createVoyage(named: "Secret Anchorage Passage") }
        let leg = try recordLeg(on: a, in: voyage.id, fixes: 3)
        try await endLeg(on: a)
        let entry = try await addEntry("Rounded the hidden cape", to: voyage.id, on: a)
        await syncAll([a, b])
        try assertSameVoyages(a, b)
        let stored = await cloud.storedBytes()
        let needles = [
            voyage.id.uuidString, voyage.id.uuidString.lowercased(), leg.id.uuidString.lowercased(),
            entry.id.uuidString.lowercased(), "Secret Anchorage Passage", "hidden cape", "voyage/", "leg.journal",
            "voyage.log", "startedAt", "\"lat\"",
        ]
        for needle in needles {
            for data in stored {
                XCTAssertNil(data.range(of: Data(needle.utf8)), "the zone holds \(needle) in the clear")
            }
        }
    }

    /// A build without Voyages (Release, for now) leaves their records alone: nothing is
    /// written, and they aren't taken as seen, so a build with Voyages still applies them.
    func testABuildWithoutVoyagesLeavesTheirRecordsAlone() async throws {
        let keychain = MemorySyncKeyStore()
        let a = phone("A", keys: keychain)
        let b = phone("B", keys: keychain, voyages: false)
        await a.sync.turnOn()
        await b.sync.turnOn()
        let voyage = try await a.editVoyages { try $0.createVoyage(named: "Passage") }
        await syncAll([a, b])
        XCTAssertNil(b.store.state.ledger.entry(for: .init(.voyage, voyage.id)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("B/Voyages").path))
    }

    // MARK: Merge rules

    private func repository(sync: SyncStateStore? = nil) -> VoyageRepository {
        VoyageRepository(root: root.appendingPathComponent("Voyages-\(UUID().uuidString)"), sync: sync)
    }

    private func incoming(_ id: SyncRecordID, _ body: Data?, revision: Int64 = 1) -> SyncRecord {
        SyncRecord(
            id: id, stamp: SyncStamp(revision: revision, device: "other"), body: body.map { .data($0) } ?? .tombstone)
    }

    private func apply(_ record: SyncRecord, to repository: VoyageRepository) throws -> SessionSyncStorage.Outcome {
        try repository.lock.withLock { try repository.apply(record, ledger: SyncLedger(device: "here")) }
    }

    func testAnEntryOrLegBeforeItsVoyageAddsTheVoyageNamedAsItSays() throws {
        let repository = repository()
        let voyage = VoyageRecordBodies.VoyageRef(id: UUID(), name: "Passage")
        let entry = VoyageLogEntry(time: 1_750_000_100, text: "Cast off")
        let outcome = try apply(
            incoming(.init(.voyageLog, entry.id), try VoyageRecordBodies.encodeLogEntry(entry, voyage: voyage)),
            to: repository)
        XCTAssertEqual(outcome, .applied(.edited))
        XCTAssertEqual(try repository.current().voyages.map(\.id), [voyage.id])
        XCTAssertEqual(try repository.current().voyages.first?.name, "Passage")

        // The voyage's own record renames it; its log stays.
        let renamed = incoming(.init(.voyage, voyage.id), try VoyageRecordBodies.encodeVoyage(name: "Delivery"))
        XCTAssertEqual(try apply(renamed, to: repository), .applied(.edited))
        XCTAssertEqual(try repository.current().voyages.first?.name, "Delivery")
        XCTAssertEqual(try repository.current().voyages.first?.log, [entry])
    }

    func testDeletionsOfVoyagesAndLegsAndBodiesThisBuildCantReadAreSkipped() throws {
        let repository = repository()
        let id = UUID()
        XCTAssertEqual(try apply(incoming(.init(.voyage, id), nil), to: repository), .skipped)
        XCTAssertEqual(try apply(incoming(.init(.legJournal, id), nil), to: repository), .skipped)
        XCTAssertEqual(try apply(incoming(.init(.voyage, id), Data("{\"version\":2}".utf8)), to: repository), .skipped)
        XCTAssertEqual(try apply(incoming(.init(.legJournal, id), Data("{}".utf8)), to: repository), .skipped)
        XCTAssertEqual(try apply(incoming(.init(.voyageLog, id), Data("[]".utf8)), to: repository), .skipped)
        XCTAssertEqual(try apply(incoming(.init(.voyageLog, id), nil), to: repository), .applied(.none))
        XCTAssertTrue(try repository.current().voyages.isEmpty)
    }

    func testTheChangesAnEditRecords() throws {
        let folder = root.appendingPathComponent("Changes")
        var store = try VoyageStore(root: folder)
        let before = store.voyages
        let voyage = try store.createVoyage(named: "Passage")
        let leg = try store.startLeg(in: voyage.id, at: 1_750_000_000)
        let entry = VoyageLogEntry(time: 1_750_000_010, text: "Cast off")
        try store.addLogEntry(entry, to: voyage.id)
        XCTAssertEqual(
            VoyageRepository.changes(from: before, to: store.voyages),
            [.init(.voyage, voyage.id): false, .init(.voyageLog, entry.id): false],
            "a leg recording isn't a change")

        let started = store.voyages
        try store.endLeg(at: 1_750_000_100)
        try store.deleteLogEntry(entry.id, in: voyage.id)
        XCTAssertEqual(
            VoyageRepository.changes(from: started, to: store.voyages),
            [.init(.legJournal, leg.id): false, .init(.voyageLog, entry.id): true])
        XCTAssertEqual(VoyageRepository.changes(from: store.voyages, to: store.voyages), [:])
    }
}
