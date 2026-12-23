import Foundation
import SyncKit
import WaterKit
import XCTest

@testable import MadeGood

/// A received version cut short by a crash (#397): the app stops after `SessionSync` wrote it
/// to the app's stores and before the state that commits it was saved, or at any other point
/// of the merge. A simulated iPhone (`Phone`, from DeviceSyncTests) takes versions as nearby
/// devices send them. A crash is a save of the state that fails (its folder is read-only, as
/// the received versions' own folder isn't), then a new `Phone` on the same folders: what is
/// on disk is what the crash would leave. Synthetic positions near 10°N 30°W.
final class SyncInterruptedMergeTests: XCTestCase {
    private var root: URL!
    private var cloud: FakeCloud!
    private var clock: TestClock!
    private var keychain: MemorySyncKeyStore!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("SyncCrash-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        cloud = FakeCloud()
        clock = TestClock(Date(timeIntervalSince1970: 1_750_000_000))
        keychain = MemorySyncKeyStore()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func phone() -> Phone {
        Phone(
            directory: root.appendingPathComponent("A"), cloud: cloud, keys: keychain, clock: clock,
            retryBase: .seconds(3600))
    }

    // MARK: Records

    /// A record as another phone would send its version `number`, and what a phone holds of it.
    private struct Kind {
        var label: String
        var id: SyncRecordID
        var body: (Int) throws -> SyncRecord.Body
        /// The version whose content the phone holds; nil for none.
        var held: (Phone) throws -> Int?
        /// The folder its content is written in.
        var directory: (Phone) -> URL
    }

    private func number(_ name: String?) -> Int? { name.flatMap { $0.split(separator: " ").last }.flatMap { Int($0) } }

    private func details(_ session: UUID) -> Kind {
        Kind(
            label: "details", id: .init(.sessionDetails, session),
            body: { .data(try SessionRecordBodies.encode(SessionDetails(name: "Version \($0)"))) },
            held: { self.number(try $0.details(session)?.name) }, directory: { $0.detailsDirectory })
    }

    private func trim(_ session: UUID) -> Kind {
        Kind(
            label: "trim", id: .init(.sessionTrim, session),
            body: { .data(try SessionRecordBodies.encode(SessionTrim(start: Double($0), end: 50))) },
            held: { try $0.trims.load(sessionId: session)?.retainedRanges.first.map { Int($0.lowerBound) } },
            directory: { $0.trimsDirectory })
    }

    private func route() -> Kind {
        let id = UUID()
        let waypoint = Waypoint(id: UUID(), name: "Buoy", latitude: 10, longitude: -30, arrivalRadius: 100)
        let created = clock.now
        return Kind(
            label: "route", id: .init(.route, id),
            body: { number in
                .data(
                    try RouteRecordBodies.encode(
                        Route(
                            id: id, name: "Version \(number)", waypointIDs: [waypoint.id], created: created,
                            modified: created),
                        waypoints: [waypoint]))
            },
            held: { self.number(try $0.routeLibrary.route(id)?.name) }, directory: { $0.storage.routes.root })
    }

    private func waypoint() -> Kind {
        let id = UUID()
        return Kind(
            label: "waypoint", id: .init(.waypoint, id),
            body: { number in
                .data(
                    try RouteRecordBodies.encode(
                        Waypoint(id: id, name: "Version \(number)", latitude: 10, longitude: -30, arrivalRadius: 100)))
            },
            held: { phone in self.number(try phone.routeLibrary.waypoints.first { $0.id == id }?.name) },
            directory: { $0.storage.routes.root })
    }

    private func voyage() -> Kind {
        let id = UUID()
        return Kind(
            label: "voyage", id: .init(.voyage, id),
            body: { .data(try VoyageRecordBodies.encodeVoyage(name: "Version \($0)")) },
            held: { phone in self.number(try phone.voyageLibrary.voyages.first { $0.id == id }?.name) },
            directory: { $0.storage.voyages!.root })
    }

    private func logEntry() -> Kind {
        let id = UUID()
        let voyage = VoyageRecordBodies.VoyageRef(id: UUID(), name: "Passage")
        let time = clock.now.timeIntervalSince1970
        return Kind(
            label: "log entry", id: .init(.voyageLog, id),
            body: { number in
                .data(
                    try VoyageRecordBodies.encodeLogEntry(
                        VoyageLogEntry(id: id, time: time, text: "Version \(number)"), voyage: voyage))
            },
            held: { phone in
                self.number(try phone.voyageLibrary.voyages.flatMap(\.log).first { $0.id == id }?.text)
            },
            directory: { $0.storage.voyages!.root })
    }

    private func everyKind(_ session: UUID) -> [Kind] {
        [details(session), trim(session), route(), waypoint(), voyage(), logEntry()]
    }

    /// The stamp of version `number`, from its own phone each time.
    private func stamp(_ number: Int) -> SyncStamp {
        SyncStamp(revision: 1_750_000_000_000 + Int64(number) * 1000, device: "phone-\(number)")
    }

    private func sealed(_ id: SyncRecordID, _ number: Int, _ body: SyncRecord.Body, key: SyncKey) throws
        -> TransportRecord
    {
        let sealed = try Envelope.seal(SyncRecord(id: id, stamp: stamp(number), body: body), with: key)
        return TransportRecord(name: sealed.name, envelope: sealed.envelope)
    }

    private func sealed(_ kind: Kind, _ number: Int, key: SyncKey) throws -> TransportRecord {
        try sealed(kind.id, number, kind.body(number), key: key)
    }

    // MARK: Crashes

    /// Runs `body` while the phone can't save its sync state, but can still write in the
    /// folders beside it, then relaunches it: a crash before the state was saved.
    private func crashing(_ phone: Phone, _ body: () async throws -> Void) async throws -> Phone {
        let directory = phone.store.directory
        for name in ["received", "Incoming"] {
            try FileManager.default.createDirectory(
                at: directory.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        let file = directory.appendingPathComponent("state.json")
        let before = try Data(contentsOf: file)
        try await phone.withReadOnly(directory, body)
        XCTAssertEqual(try Data(contentsOf: file), before, "nothing was saved")
        return self.phone()
    }

    private func connect(_ phone: Phone, key: SyncKey) async {
        _ = await phone.sync.activateNearby()
        await phone.sync.peerConnected(key: key)
    }

    private func receivedFiles(_ phone: Phone) -> [String] {
        (try? FileManager.default.contentsOfDirectory(
            atPath: phone.store.directory.appendingPathComponent("received").path)) ?? []
    }

    /// A phone with nearby sync on, holding `session` and version 1 of `kinds`.
    private func phoneHolding(_ session: UUID, _ kinds: [Kind]) async throws -> (Phone, SyncKey) {
        let phone = self.phone()
        try phone.addRecording(session, track: "a session")
        let key = try await phone.nearbyOn()
        await phone.sync.receivedFromPeer(try kinds.map { try sealed($0, 1, key: key) }, key: key)
        for kind in kinds { XCTAssertEqual(try kind.held(phone), 1, kind.label) }
        XCTAssertEqual(receivedFiles(phone), [], "nothing is left written down once the state is saved")
        return (phone, key)
    }

    private func assertSettled(_ phone: Phone, _ kind: Kind, at number: Int, line: UInt = #line) throws {
        XCTAssertEqual(try kind.held(phone), number, "\(kind.label): content", line: line)
        XCTAssertEqual(
            phone.store.state.ledger.entry(for: kind.id)?.stamp, stamp(number), "\(kind.label): stamp", line: line)
        XCTAssertNil(phone.store.state.ledger.pending[kind.id], kind.label, line: line)
        XCTAssertTrue(phone.store.state.unapplied.isEmpty, kind.label, line: line)
        XCTAssertEqual(receivedFiles(phone), [], kind.label, line: line)
    }

    // MARK: Tests

    /// The issue's scenario, for every kind of record with content to replace: version 1 is
    /// here, version 3 is written, the app stops before its stamp is saved, and another phone
    /// offers version 2.
    func testAnOlderVersionNeverReplacesOneWrittenJustBeforeACrash() async throws {
        let session = UUID()
        let kinds = everyKind(session)
        let (phone, key) = try await phoneHolding(session, kinds)
        let relaunched = try await crashing(phone) {
            await phone.sync.receivedFromPeer(try kinds.map { try sealed($0, 3, key: key) }, key: key)
            for kind in kinds { XCTAssertEqual(try kind.held(phone), 3, kind.label) }
        }
        await connect(relaunched, key: key)
        await relaunched.sync.receivedFromPeer(try kinds.map { try sealed($0, 2, key: key) }, key: key)
        for kind in kinds { try assertSettled(relaunched, kind, at: 3) }

        // And it is saved, and passed on as version 3.
        let again = self.phone()
        for kind in kinds { try assertSettled(again, kind, at: 3) }
        _ = await again.sync.activateNearby()
        let inventory = await again.sync.nearbyInventory(key: key)
        for kind in kinds {
            let name = key.opaqueName(for: kind.id)
            XCTAssertEqual(inventory?[name], stamp(3), kind.label)
            let sent = await again.sync.sealForPeer(named: name, key: key)
            let opened = try Envelope.open(try XCTUnwrap(sent).envelope, named: name, with: key)
            XCTAssertEqual(opened.stamp, stamp(3), kind.label)
        }
    }

    /// Version 2 comes before anything was applied again (iCloud's engine can deliver at any
    /// time after a launch): it still doesn't replace version 3.
    func testAnOlderVersionThatArrivesBeforeTheRetryIsIgnored() async throws {
        let session = UUID()
        let kinds = everyKind(session)
        let (phone, key) = try await phoneHolding(session, kinds)
        let relaunched = try await crashing(phone) {
            await phone.sync.receivedFromPeer(try kinds.map { try sealed($0, 3, key: key) }, key: key)
        }
        _ = await relaunched.sync.activateNearby()
        await relaunched.sync.receivedFromPeer(try kinds.map { try sealed($0, 2, key: key) }, key: key)
        for kind in kinds { XCTAssertEqual(try kind.held(relaunched), 3, kind.label) }
        await connect(relaunched, key: key)
        for kind in kinds { try assertSettled(relaunched, kind, at: 3) }
    }

    /// Deletions: a session deleted elsewhere just before a crash doesn't come back for an
    /// older undo, nor a route or log entry for an older edit.
    func testADeletionWrittenJustBeforeACrashIsNotUndoneByAnOlderVersion() async throws {
        let session = UUID()
        let kinds = [route(), waypoint(), logEntry()]
        let (phone, key) = try await phoneHolding(session, kinds)
        let recording = SyncRecordID(.sessionRecording, session)
        let body = SyncRecord.Body.data(
            try XCTUnwrap(phone.storage.lock.withLock { try phone.storage.body(for: recording) }))
        await phone.sync.receivedFromPeer([try sealed(recording, 1, body, key: key)], key: key)
        let ids = kinds.map(\.id) + [recording]

        let relaunched = try await crashing(phone) {
            await phone.sync.receivedFromPeer(
                try ids.map { try sealed($0, 3, .tombstone, key: key) }, key: key)
            XCTAssertNotNil(phone.storage.deletedEntry(for: session))
        }
        await connect(relaunched, key: key)
        await relaunched.sync.receivedFromPeer(
            try kinds.map { try sealed($0, 2, key: key) } + [sealed(recording, 2, body, key: key)], key: key)
        for id in ids {
            XCTAssertEqual(relaunched.store.state.ledger.entry(for: id), .init(stamp: stamp(3), isTombstone: true))
        }
        for kind in kinds { XCTAssertNil(try kind.held(relaunched), kind.label) }
        XCTAssertNil(relaunched.storage.historyFolder(for: session), "still deleted")
        let deleted = try XCTUnwrap(relaunched.storage.deletedEntry(for: session))
        XCTAssertEqual(
            deleted.deletedAt.timeIntervalSince1970, Double(stamp(3).revision) / 1000, accuracy: 0.001)
        XCTAssertEqual(relaunched.storage.recentlyDeleted.list().count, 1)
    }

    /// The other way round: a session undone elsewhere, back in History just before a crash.
    /// The scan leaves it there and an older deletion doesn't take it away.
    func testARestoredRecordingWrittenJustBeforeACrashStaysInHistory() async throws {
        let session = UUID()
        let (phone, key) = try await phoneHolding(session, [])
        let recording = SyncRecordID(.sessionRecording, session)
        let body = SyncRecord.Body.data(
            try XCTUnwrap(phone.storage.lock.withLock { try phone.storage.body(for: recording) }))
        await phone.sync.receivedFromPeer([try sealed(recording, 1, .tombstone, key: key)], key: key)
        await phone.sync.peerExchangeFinished(key: key, answered: [:])
        XCTAssertNil(phone.storage.historyFolder(for: session))

        let relaunched = try await crashing(phone) {
            await phone.sync.receivedFromPeer([try sealed(recording, 3, body, key: key)], key: key)
            XCTAssertNotNil(phone.storage.historyFolder(for: session))
        }
        _ = await relaunched.sync.activateNearby()
        _ = await relaunched.sync.nearbyLibraryChanged()
        XCTAssertNotNil(relaunched.storage.historyFolder(for: session), "the scan doesn't take it for a watch retry")
        await connect(relaunched, key: key)
        await relaunched.sync.receivedFromPeer([try sealed(recording, 2, .tombstone, key: key)], key: key)
        XCTAssertNotNil(relaunched.storage.historyFolder(for: session))
        XCTAssertEqual(
            relaunched.store.state.ledger.entry(for: recording), .init(stamp: stamp(3), isTombstone: false))
        XCTAssertEqual(relaunched.store.state.toPull, [session], "its trim and details are still pulled")
    }

    /// The app stops after the version was written down and before its content was written:
    /// it is applied after the relaunch, though nobody sends it again (#396's trap), and it
    /// is on its way to iCloud like any version from a nearby phone.
    func testAVersionWrittenDownButNotWrittenIsAppliedAfterARelaunch() async throws {
        let session = UUID()
        for kind in everyKind(session) {
            try? FileManager.default.removeItem(at: root.appendingPathComponent("A"))
            let (phone, key) = try await phoneHolding(session, [kind])
            let relaunched = try await crashing(phone) {
                try await phone.withReadOnly(kind.directory(phone)) {
                    await phone.sync.receivedFromPeer([try sealed(kind, 3, key: key)], key: key)
                }
            }
            XCTAssertEqual(try kind.held(relaunched), 1, kind.label)
            await connect(relaunched, key: key)
            try assertSettled(relaunched, kind, at: 3)
            XCTAssertTrue(relaunched.store.state.pending.contains(kind.id), kind.label)
        }
    }

    /// The version can't even be written down (a full disk): nothing of it is written. It is
    /// kept and applied once storage recovers; after a crash instead, it is taken like new
    /// when it is offered again, and so is an older version meanwhile.
    func testAVersionThatCannotBeWrittenDownIsNotWrittenAndNotLost() async throws {
        let session = UUID()
        let kinds = everyKind(session)
        let (phone, key) = try await phoneHolding(session, kinds)
        let received = phone.store.directory.appendingPathComponent("received")
        try FileManager.default.createDirectory(at: received, withIntermediateDirectories: true)
        let relaunched = try await crashing(phone) {
            try await phone.withReadOnly(received) {
                await phone.sync.receivedFromPeer(try kinds.map { try sealed($0, 3, key: key) }, key: key)
            }
            for kind in kinds {
                XCTAssertEqual(try kind.held(phone), 1, "\(kind.label): not written")
                XCTAssertEqual(phone.store.state.ledger.entry(for: kind.id)?.stamp, stamp(1), kind.label)
            }
        }
        XCTAssertTrue(relaunched.store.state.unapplied.isEmpty, "the crash left nothing of it")
        XCTAssertTrue(relaunched.store.state.ledger.pending.isEmpty, "nor a stamp without its record")
        await connect(relaunched, key: key)
        await relaunched.sync.receivedFromPeer(try kinds.map { try sealed($0, 2, key: key) }, key: key)
        for kind in kinds { try assertSettled(relaunched, kind, at: 2) }
        await relaunched.sync.receivedFromPeer(try kinds.map { try sealed($0, 3, key: key) }, key: key)
        for kind in kinds { try assertSettled(relaunched, kind, at: 3) }

        // Without the crash: kept, and written once storage recovers.
        await phone.sync.peerConnected(key: key)
        for kind in kinds { try assertSettled(phone, kind, at: 3) }
    }

    /// An edit here after the relaunch, before the version cut short is applied again, orders
    /// after it even with a slow clock, and stays.
    func testAnEditAfterTheRelaunchWinsOverTheVersionCutShort() async throws {
        let session = UUID()
        let kind = details(session)
        let (phone, key) = try await phoneHolding(session, [kind])
        clock.advance(-3600)
        let relaunched = try await crashing(phone) {
            await phone.sync.receivedFromPeer([try sealed(kind, 3, key: key)], key: key)
        }
        try await relaunched.editDetails(session, name: "Edited 9", notes: "")
        let edited = try XCTUnwrap(relaunched.store.state.ledger.entry(for: kind.id)).stamp
        XCTAssertGreaterThan(edited, stamp(3))
        await connect(relaunched, key: key)
        for number in [2, 3] {
            await relaunched.sync.receivedFromPeer([try sealed(kind, number, key: key)], key: key)
        }
        XCTAssertEqual(try kind.held(relaunched), 9)
        XCTAssertEqual(relaunched.store.state.ledger.entry(for: kind.id)?.stamp, edited)
        XCTAssertTrue(relaunched.store.state.unapplied.isEmpty)
    }

    /// The edit after the relaunch is itself cut short before its record (#386): it is
    /// recorded, after the version it was made over, before that is applied again.
    func testAnEditCutShortAfterTheRelaunchIsNotOverwrittenByTheRetry() async throws {
        let session = UUID()
        let kind = details(session)
        let (phone, key) = try await phoneHolding(session, [kind])
        let relaunched = try await crashing(phone) {
            await phone.sync.receivedFromPeer([try sealed(kind, 3, key: key)], key: key)
        }
        try relaunched.intend(kind.id)
        try relaunched.storage.details.save(SessionDetails(name: "Edited 9"), sessionId: session)
        let again = self.phone()
        await connect(again, key: key)
        XCTAssertEqual(try kind.held(again), 9)
        XCTAssertGreaterThan(try XCTUnwrap(again.store.state.ledger.entry(for: kind.id)).stamp, stamp(3))
    }

    /// The content after the crash is neither version (damaged, or restored from elsewhere):
    /// the version cut short is written again.
    func testContentThatIsNeitherVersionIsReplacedByTheVersionCutShort() async throws {
        let session = UUID()
        let kind = details(session)
        let (phone, key) = try await phoneHolding(session, [kind])
        let relaunched = try await crashing(phone) {
            await phone.sync.receivedFromPeer([try sealed(kind, 3, key: key)], key: key)
        }
        try relaunched.storage.details.save(SessionDetails(name: "Unknown 7"), sessionId: session)
        await connect(relaunched, key: key)
        try assertSettled(relaunched, kind, at: 3)
    }

    /// Records new to this phone, written just before a crash: the scan doesn't stamp them as
    /// this phone's own, which would beat a newer edit made elsewhere meanwhile.
    func testTheScanDoesNotStampANewRecordWrittenJustBeforeACrash() async throws {
        let session = UUID()
        let new = UUID()
        let kinds = everyKind(session)
        let (phone, key) = try await phoneHolding(session, [])
        await phone.sync.peerExchangeFinished(key: key, answered: [:])
        let recording = SyncRecordID(.sessionRecording, new)
        let sender = Phone(
            directory: root.appendingPathComponent("B"), cloud: cloud, keys: keychain, clock: clock,
            retryBase: .seconds(3600))
        try sender.addRecording(new, track: "from B")
        let body = SyncRecord.Body.data(
            try XCTUnwrap(sender.storage.lock.withLock { try sender.storage.body(for: recording) }))

        let relaunched = try await crashing(phone) {
            await phone.sync.receivedFromPeer(
                try kinds.map { try sealed($0, 3, key: key) } + [sealed(recording, 3, body, key: key)], key: key)
            for kind in kinds { XCTAssertEqual(try kind.held(phone), 3, kind.label) }
        }
        clock.advance(3600)
        _ = await relaunched.sync.activateNearby()
        _ = await relaunched.sync.nearbyLibraryChanged()
        for id in kinds.map(\.id) + [recording] {
            XCTAssertNil(relaunched.store.state.ledger.entry(for: id), "not this phone's")
        }
        await connect(relaunched, key: key)
        for kind in kinds { try assertSettled(relaunched, kind, at: 3) }
        XCTAssertEqual(relaunched.store.state.ledger.entry(for: recording)?.stamp, stamp(3))
        XCTAssertEqual(try relaunched.rawFiles(new), try sender.rawFiles(new))
    }

    /// With iCloud too: the zone holds version 2 when the phone starts again after version 3
    /// came from a nearby phone. Version 3 stays, and goes to the zone.
    func testICloudHoldingAnOlderVersionGetsTheOneWrittenBeforeTheCrash() async throws {
        let session = UUID()
        let kind = details(session)
        let phone = self.phone()
        try phone.addRecording(session, track: "both ways")
        await phone.sync.turnOn()
        let key = try await phone.nearbyOn()
        await phone.sync.receivedFromPeer([try sealed(kind, 1, key: key)], key: key)
        await phone.syncNow()
        let relaunched = try await crashing(phone) {
            await phone.sync.receivedFromPeer([try sealed(kind, 3, key: key)], key: key)
        }
        let older = try sealed(kind, 2, key: key)
        await cloud.inject(name: older.name, envelope: older.envelope)
        await relaunched.sync.start()
        await relaunched.syncNow()
        try assertSettled(relaunched, kind, at: 3)
        let stored = await cloud.records[older.name]?.envelope
        XCTAssertEqual(try Envelope.open(try XCTUnwrap(stored), named: older.name, with: key).stamp, stamp(3))
    }

    /// Stopped after the state was saved and before the written-down version was removed:
    /// it changes nothing at the next launch and goes, even once a later edit was made. So
    /// does a file this version can't read. Nothing written down is readable.
    func testVersionsLeftWrittenDownAfterTheStateWasSavedAreHarmless() async throws {
        let session = UUID()
        let kind = details(session)
        let (phone, key) = try await phoneHolding(session, [kind])
        let received = phone.store.directory.appendingPathComponent("received")
        let name = key.opaqueName(for: kind.id)
        let kept = root.appendingPathComponent("kept")
        _ = try await crashing(phone) {
            await phone.sync.receivedFromPeer([try sealed(kind, 3, key: key)], key: key)
            XCTAssertEqual(receivedFiles(phone), [name], "kept while the state isn't saved")
            try FileManager.default.copyItem(at: received.appendingPathComponent(name), to: kept)
        }
        XCTAssertNil(try Data(contentsOf: kept).range(of: Data("Version".utf8)), "sealed")
        phone.store.flush()
        try assertSettled(phone, kind, at: 3)

        try FileManager.default.copyItem(at: kept, to: received.appendingPathComponent(name))
        try Data("half".utf8).write(to: received.appendingPathComponent(String(repeating: "0", count: 64)))
        try Data("other".utf8).write(to: received.appendingPathComponent("other"))
        let entries = phone.store.state.ledger.entries
        let relaunched = self.phone()
        XCTAssertEqual(relaunched.store.state.ledger.entries, entries, "the state still loads")
        XCTAssertTrue(relaunched.store.state.unapplied.isEmpty)
        relaunched.store.flush()
        XCTAssertEqual(receivedFiles(relaunched), [])

        try await relaunched.editDetails(session, name: "Edited 9", notes: "")
        try FileManager.default.copyItem(at: kept, to: received.appendingPathComponent(name))
        let again = self.phone()
        await connect(again, key: key)
        XCTAssertEqual(try kind.held(again), 9)
        again.store.flush()
        XCTAssertEqual(receivedFiles(again), [])
    }

    /// A session deleted for good after the crash keeps no sealed copy of its name.
    func testDeletingForGoodDropsAVersionACrashCutShort() async throws {
        let session = UUID()
        let kind = details(session)
        let (phone, key) = try await phoneHolding(session, [kind])
        await phone.sync.peerExchangeFinished(key: key, answered: [:])
        let relaunched = try await crashing(phone) {
            await phone.sync.receivedFromPeer([try sealed(kind, 3, key: key)], key: key)
        }
        _ = try await relaunched.delete(session)
        try relaunched.deleteForGood(session)
        try relaunched.assertKeepsNothingOf(session)
        XCTAssertEqual(receivedFiles(relaunched), [])
        await connect(relaunched, key: key)
        XCTAssertNil(try relaunched.details(session))
    }

    /// A batch isn't kept twice until it ends: past `receivedByteLimit` the state is saved,
    /// and what it accounts for goes. What is still being applied stays.
    func testWhatIsWrittenDownIsBounded() throws {
        let store = SyncStateStore(directory: root.appendingPathComponent("Bounded"))
        store.update { $0.acknowledgedWarning = true }
        let folder = store.directory.appendingPathComponent("received")
        let half = Data(count: SyncStateStore.receivedByteLimit / 2)
        func note(_ digit: String) throws -> String {
            let name = String(repeating: digit, count: 64)
            let id = SyncRecordID(.sessionRecording, UUID())
            try store.noteReceived(.init(id: id, stamp: stamp(1), envelope: half), named: name)
            store.update(persist: false) {
                $0.ledger.commit(stamp(1), isTombstone: false, for: id, now: clock.now.timeIntervalSince1970)
            }
            return name
        }
        func files() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: folder.path) }
        let first = try note("a")
        store.settleReceived(first)
        XCTAssertEqual(try files(), [first], "not saved for each version")
        let second = try note("b")
        store.settleReceived(second)
        XCTAssertEqual(try files(), [], "saved past the limit")
        XCTAssertEqual(SyncStateStore(directory: store.directory).state.ledger.entries.count, 2)
        let third = try note("c")
        store.flush()
        XCTAssertEqual(try files(), [third], "still being applied")
    }
}
