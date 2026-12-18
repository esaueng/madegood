import Foundation
import Network
import SyncKit
import WaterKit
import XCTest

@testable import MadeGood

/// Sync with nearby devices end to end, over real loopback connections with the real TLS
/// and pre-shared key (`NearbyTLS`): simulated iPhones (`Phone`, from DeviceSyncTests), each
/// with its own library, ledger and lock, connect on 127.0.0.1 and run `NearbyExchange`
/// against their `SessionSync`. Bonjour isn't involved: the listener takes a loopback port.
final class NearbySyncTests: XCTestCase {
    private var root: URL!
    private var cloud: FakeCloud!
    private var clock: TestClock!
    /// Short, so an exchange ends soon after both sides go quiet.
    private let idle: Duration = .milliseconds(400)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("NearbySync-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        cloud = FakeCloud()
        clock = TestClock(Date(timeIntervalSince1970: 1_750_000_000))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func phone(_ name: String, keys: MemorySyncKeyStore) -> Phone {
        Phone(directory: root.appendingPathComponent(name), cloud: cloud, keys: keys, clock: clock, retryBase: .seconds(3600))
    }

    /// Two phones with nearby sync on and one key (from a shared keychain).
    private func twoNearbyPhones() async throws -> (Phone, Phone) {
        let keychain = MemorySyncKeyStore()
        let a = phone("A", keys: keychain)
        let b = phone("B", keys: keychain)
        let keyA = try await a.nearbyOn()
        let keyB = try await b.nearbyOn()
        XCTAssertEqual(keyA, keyB)
        return (a, b)
    }

    // MARK: Converging

    func testTwoPhonesConvergeNearbyOnCreateEditDeleteAndRecover() async throws {
        let (a, b) = try await twoNearbyPhones()
        let session = UUID()
        try a.addRecording(session, track: "first outing")

        // The first exchange compares both libraries, then A sends what B doesn't have.
        try await syncNearby(a, b)
        XCTAssertEqual(try b.rawFiles(session), try a.rawFiles(session), "B got A's recording")

        clock.advance(10)
        try await a.editDetails(session, name: "Harbour loop", notes: "Light wind")
        try await syncNearby(a, b)
        XCTAssertEqual(try b.details(session), SessionDetails(name: "Harbour loop", notes: "Light wind"))

        clock.advance(10)
        let trim = try SessionTrim(start: 10, end: 50)
        try await b.trim(session, trim)
        try await syncNearby(b, a)
        XCTAssertEqual(try a.trims.load(sessionId: session), trim)

        clock.advance(10)
        let deletedAt = try await a.delete(session)
        try await syncNearby(a, b)
        XCTAssertNil(b.storage.historyFolder(for: session))
        let onB = try XCTUnwrap(b.storage.deletedEntry(for: session))
        XCTAssertEqual(onB.deletedAt.timeIntervalSince1970, deletedAt.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(try b.details(session)?.name, "Harbour loop", "Recently Deleted keeps the name for undo")

        clock.advance(10)
        try await b.recover(session)
        try await syncNearby(a, b)
        XCTAssertNotNil(a.storage.historyFolder(for: session))
        XCTAssertNil(a.storage.deletedEntry(for: session))
        XCTAssertEqual(try a.rawFiles(session), try b.rawFiles(session))

        XCTAssertEqual(a.store.state.ledger.entries, b.store.state.ledger.entries, "both hold the same newest versions")
        XCTAssertTrue(a.store.state.toPull.isEmpty)
        XCTAssertTrue(b.store.state.toPull.isEmpty)
        XCTAssertNotNil(a.store.state.nearbyLastSynced)
    }

    func testRoutesAndWaypointsSyncNearby() async throws {
        let (a, b) = try await twoNearbyPhones()
        let now = clock.now
        let route = try await a.editRoutes { store in
            let route = try store.createRoute(named: "Passage", at: now)
            try store.addWaypoint(to: route.id, latitude: 10, longitude: -30, date: now)
            try store.addWaypoint(to: route.id, latitude: 10, longitude: -29.99, date: now)
            return try XCTUnwrap(store.route(route.id))
        }
        try await syncNearby(a, b)
        XCTAssertEqual(try b.routeLibrary.routes, try a.routeLibrary.routes)
        XCTAssertEqual(Set(try b.routeLibrary.waypoints), Set(try a.routeLibrary.waypoints))

        clock.advance(10)
        try await b.editRoutes { try $0.deleteRoute(route.id) }
        try await syncNearby(b, a)
        XCTAssertTrue(try a.routeLibrary.routes.isEmpty)
        XCTAssertTrue(try a.routeLibrary.waypoints.isEmpty)
        XCTAssertEqual(a.store.state.ledger.entries, b.store.state.ledger.entries)
    }

    func testVoyagesLegsAndLogEntriesSyncNearby() async throws {
        let (a, b) = try await twoNearbyPhones()
        let start = clock.now.timeIntervalSince1970
        let voyage = try await a.editVoyages { try $0.createVoyage(named: "Passage") }
        let leg = try a.updateVoyages { try $0.startLeg(in: voyage.id, at: start) }
        for index in 0..<3 {
            let time = start + Double(index) * 10
            let fix = VoyagePosition(
                timestamp: time, latitude: 10, longitude: -30 + Double(index) * 1e-4, horizontalAccuracy: 5, speed: 2,
                course: 90)
            try a.updateVoyages { try $0.record(fix, receivedAt: time) }
        }
        clock.advance(30)
        let end = clock.now.timeIntervalSince1970
        try await a.editVoyages(intending: [.init(.legJournal, leg.id)]) { try $0.endLeg(at: end) }
        let entry = VoyageLogEntry(time: end, text: "Anchored")
        try await a.editVoyages(intending: [.init(.voyageLog, entry.id)]) { try $0.addLogEntry(entry, to: voyage.id) }
        try await syncNearby(a, b)
        XCTAssertEqual(try b.voyageLibrary.voyages, try a.voyageLibrary.voyages)
        let arrived = try XCTUnwrap(try b.voyageLibrary.voyages.first?.legs.first)
        XCTAssertEqual(try b.voyageLibrary.track(for: arrived), try a.voyageLibrary.track(for: arrived))

        clock.advance(10)
        try await b.editVoyages(intending: [.init(.voyageLog, entry.id)]) {
            try $0.deleteLogEntry(entry.id, in: voyage.id)
        }
        try await syncNearby(b, a)
        XCTAssertEqual(try a.voyageLibrary.voyages.first?.log, [])
        XCTAssertEqual(a.store.state.ledger.entries, b.store.state.ledger.entries)
    }

    /// The inventories decide what travels: a record the other side holds at the same
    /// version is never sent, and an edit sends only the edited record.
    func testOnlyRecordsThePeerLacksAreSent() async throws {
        let (a, b) = try await twoNearbyPhones()
        let first = UUID()
        let second = UUID()
        try a.addRecording(first, track: "one")
        try a.addRecording(second, track: "two")
        let initial = try await syncNearby(a, b)
        XCTAssertEqual(initial.a.recordsSent, 2)
        XCTAssertEqual(initial.b.recordsSent, 0)

        let again = try await syncNearby(a, b)
        XCTAssertEqual(again.a.recordsSent, 0, "nothing B already holds")
        XCTAssertEqual(again.b.recordsSent, 0)
        XCTAssertEqual(again.a.recordsReceived + again.b.recordsReceived, 0)

        clock.advance(10)
        try await b.editDetails(first, name: "Renamed", notes: "")
        let edit = try await syncNearby(a, b)
        XCTAssertEqual(edit.b.recordsSent, 1, "only the details")
        XCTAssertEqual(edit.a.recordsSent, 0)
        XCTAssertEqual(try a.details(first)?.name, "Renamed")
    }

    /// A session deleted for good on B comes back with its name when A undoes the deletion:
    /// the nearby exchange serves B's pull, as the zone does for iCloud.
    func testARestorePullIsServedByANearbyPeer() async throws {
        let (a, b) = try await twoNearbyPhones()
        let session = UUID()
        try a.addRecording(session, track: "purged on B")
        try await syncNearby(a, b)
        try await a.editDetails(session, name: "Kept name", notes: "")
        try await syncNearby(a, b)
        clock.advance(10)
        _ = try await a.delete(session)
        try await syncNearby(a, b)
        try b.deleteForGood(session)
        try b.assertKeepsNothingOf(session)

        clock.advance(10)
        try await a.recover(session)
        try await syncNearby(a, b)
        XCTAssertNotNil(b.storage.historyFolder(for: session))
        XCTAssertEqual(try b.details(session)?.name, "Kept name")
        XCTAssertTrue(b.store.state.toPull.isEmpty, "the exchange ended B's pull")
        XCTAssertTrue(a.store.state.toPull.isEmpty)
    }

    /// A deletion on one phone reaches a phone that synced the session only nearby, and a
    /// recording the watch sends again to it afterwards goes back to Recently Deleted.
    func testAWatchRetryOfASessionDeletedNearbyGoesToRecentlyDeleted() async throws {
        let (a, b) = try await twoNearbyPhones()
        let session = UUID()
        try a.addRecording(session, track: "watch retry")
        try await syncNearby(a, b)
        let copy = try b.copyOfRecording(session)
        clock.advance(10)
        _ = try await a.delete(session)
        try await syncNearby(a, b)
        try b.deleteForGood(session)

        // The watch missed B's acknowledgment and sends the recording again.
        try b.receiveFromWatch(copy, session: session)
        try await syncNearby(a, b)
        XCTAssertNil(b.storage.historyFolder(for: session))
        XCTAssertNotNil(b.storage.deletedEntry(for: session), "back in Recently Deleted, as it was deleted elsewhere")
        XCTAssertNil(a.storage.historyFolder(for: session), "and the deletion still holds on A")
    }

    /// iCloud and nearby together: C syncs only through iCloud, B only nearby, A both. Each
    /// change reaches everyone once, and syncing again moves nothing (no loop).
    func testICloudAndNearbyTogetherNeitherDuplicateNorLoop() async throws {
        let keychain = MemorySyncKeyStore()
        let a = phone("A", keys: keychain)
        let b = phone("B", keys: keychain)
        let c = phone("C", keys: keychain)
        await a.sync.turnOn()
        await c.sync.turnOn()
        let keyA = try await a.nearbyOn()
        let keyB = try await b.nearbyOn()
        XCTAssertEqual(keyA, keyB, "B, with iCloud off, uses the key iCloud sync chose")

        // B records; it reaches A nearby, and A sends it on to iCloud for C.
        let session = UUID()
        try b.addRecording(session, track: "from B")
        try await syncNearby(a, b)
        await a.syncNow()
        await c.syncNow()
        XCTAssertEqual(try c.rawFiles(session), try b.rawFiles(session), "C got B's recording through A")

        // C names it; it reaches A through iCloud and B nearby.
        clock.advance(10)
        try await c.editDetails(session, name: "Relayed", notes: "")
        await c.syncNow()
        await a.syncNow()
        try await syncNearby(a, b)
        XCTAssertEqual(try b.details(session)?.name, "Relayed")

        // Nothing more moves: the zone holds one record per name, and syncing again sends
        // nothing either way.
        let stored = await cloud.records.count
        XCTAssertEqual(stored, 2, "the recording and its details, once each")
        await a.syncNow()
        await c.syncNow()
        let again = try await syncNearby(a, b)
        XCTAssertEqual(again.a.recordsSent + again.b.recordsSent, 0)
        await a.syncNow()
        let pendingA = a.store.state.pending
        XCTAssertTrue(pendingA.isEmpty, "A has nothing left to send to iCloud: \(pendingA)")
        XCTAssertEqual(a.store.state.ledger.entries, b.store.state.ledger.entries)
        XCTAssertEqual(a.store.state.ledger.entries, c.store.state.ledger.entries)
    }

    // MARK: Keys and TLS

    /// Devices with different keys can't finish the handshake, and nothing is exchanged.
    func testAPhoneWithAnotherKeyCannotConnect() async throws {
        let a = phone("A", keys: MemorySyncKeyStore())
        let b = phone("B", keys: MemorySyncKeyStore())
        let session = UUID()
        try a.addRecording(session, track: "private")
        let keyA = try await a.nearbyOn()
        let keyB = try await b.nearbyOn()
        XCTAssertNotEqual(keyA, keyB)
        let spyA = SpyPeer(a.sync)
        let spyB = SpyPeer(b.sync)

        let result = try await link(server: spyA, serverKey: keyA, client: spyB, clientKey: keyB)
        XCTAssertFalse(result.serverOpened, "the listener never got a connection it could use")
        XCTAssertFalse(result.clientOpened)
        XCTAssertEqual(spyA.calls, 0, "nothing was asked of A")
        XCTAssertEqual(spyB.calls, 0)
        XCTAssertNil(b.storage.historyFolder(for: session))
    }

    /// The handshake is TLS 1.2 with the pinned ECDHE-PSK ChaCha20-Poly1305 suite, and a
    /// connection offering another configuration is refused.
    func testTheHandshakeUsesThePinnedVersionAndSuite() async throws {
        let key = SyncKey.generate()
        let listener = try NearbyListener(parameters: NearbyTLS.parameters(for: key), service: nil)
        defer { listener.stop() }
        let accepted = AsyncStream<NWConnection>.makeStream()
        let port = try await listener.start(accept: { accepted.continuation.yield($0) })
        let client = NWFrameChannel(connection: NWConnection(to: .loopback(port), using: NearbyTLS.parameters(for: key)))
        defer { client.close() }
        async let opened: Void = client.open(timeout: .seconds(5))
        var connections = accepted.stream.makeAsyncIterator()
        let next = await connections.next()
        let server = NWFrameChannel(connection: try XCTUnwrap(next))
        defer { server.close() }
        try await server.open(timeout: .seconds(5))
        try await opened
        for connection in [client.connection, server.connection] {
            let metadata = try XCTUnwrap(
                connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata)
            let security = metadata.securityProtocolMetadata
            XCTAssertEqual(sec_protocol_metadata_get_negotiated_tls_protocol_version(security), .TLSv12)
            XCTAssertEqual(sec_protocol_metadata_get_negotiated_tls_ciphersuite(security).rawValue, 0xCCAC)
            XCTAssertTrue(NearbyTLS.isAcceptable(connection))
        }

        // A client limited to TLS 1.3 can't connect.
        let tls13 = NearbyTLS.parameters(for: key)
        if let tls = tls13.defaultProtocolStack.applicationProtocols.first as? NWProtocolTLS.Options {
            sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv13)
            sec_protocol_options_set_max_tls_protocol_version(tls.securityProtocolOptions, .TLSv13)
        }
        let newer = NWFrameChannel(connection: NWConnection(to: .loopback(port), using: tls13))
        defer { newer.close() }
        do {
            try await newer.open(timeout: .seconds(5))
            XCTFail("a TLS 1.3 client connected")
        } catch {}
    }

    // MARK: Peer input

    func testFramesRoundTrip() throws {
        let name = String(repeating: "ab", count: 32)
        let frames: [NearbyFrame] = [
            .hello(version: 1),
            .inventory([NearbyItem(name: name, stamp: SyncStamp(revision: 42, device: "device-é"))], final: true),
            .inventory([], final: false),
            .request([name, name], final: true),
            .record(name: name, envelope: Data([1, 2, 3])),
            .record(name: name, envelope: Data()),
            .absent(name: name),
            .served,
            .pairingRequest(version: 1),
            .pairingKey(Data(repeating: 7, count: 60)),
        ]
        for frame in frames {
            let data = try NearbyWire.encode(frame)
            let length = try NearbyWire.bodyLength(header: data.prefix(5))
            XCTAssertEqual(length, data.count - 4)
            XCTAssertEqual(try NearbyWire.decode(body: data.dropFirst(4)), frame)
        }
    }

    /// Nothing a peer sends can crash the decoder: anything that isn't a frame throws.
    func testMalformedAndOversizedFramesAreRefused() throws {
        let name = Data(String(repeating: "ab", count: 32).utf8)
        func body(_ bytes: [UInt8]) -> Data { Data(bytes) }
        let malformed: [Data] = [
            body([]),
            body([99]),  // unknown type
            body([1]) + Data("MGNX".utf8) + body([1]),  // wrong magic
            body([1]) + Data("MGNS".utf8),  // truncated
            body([1]) + Data("MGNS".utf8) + body([1, 0]),  // trailing byte
            body([4]) + Data(String(repeating: "AB", count: 32).utf8),  // not an opaque name
            body([5]) + name.prefix(10),
            body([2, 2, 0, 0, 0, 0]),  // a flag that isn't 0 or 1
            body([2, 1, 0, 0, 0, 1]) + name + body([0xff, 0, 0, 0, 0, 0, 0, 0, 1, 0x61]),  // revision out of range
            body([2, 1, 0, 0, 0, 1]) + name + body([0, 0, 0, 0, 0, 0, 0, 1, 0]),  // empty device
            body([2, 1, 0, 0, 0, 2]) + name + body([0, 0, 0, 0, 0, 0, 0, 1, 1, 0x61]),  // fewer items than counted
            body([3, 1, 0xff, 0xff, 0xff, 0xff]),  // more names than a frame holds
            body([17]),  // an empty pairing key
        ]
        for data in malformed {
            XCTAssertThrowsError(try NearbyWire.decode(body: data), "\(Array(data))")
        }
        // Headers announcing more than a frame of that type may hold.
        XCTAssertThrowsError(try NearbyWire.bodyLength(header: Data([0x00, 0x20, 0x00, 0x00, 2]))) {
            XCTAssertEqual($0 as? NearbyProtocolError, .oversized)
        }
        XCTAssertThrowsError(try NearbyWire.bodyLength(header: Data([0xff, 0xff, 0xff, 0xff, 4]))) {
            XCTAssertEqual($0 as? NearbyProtocolError, .oversized)
        }
        XCTAssertThrowsError(try NearbyWire.bodyLength(header: Data([0, 0, 0, 0, 1])))
        XCTAssertThrowsError(try NearbyWire.bodyLength(header: Data([0, 0, 0, 1, 200])))
        // And random bytes.
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<2000 {
            let count = Int.random(in: 0..<300, using: &generator)
            var bytes = (0..<count).map { _ in UInt8.random(in: 0...255, using: &generator) }
            if !bytes.isEmpty { bytes[0] = UInt8.random(in: 1...6, using: &generator) }
            _ = try? NearbyWire.decode(body: Data(bytes))
        }
        // Encoding refuses what decoding would.
        XCTAssertThrowsError(try NearbyWire.encode(.absent(name: "short")))
        XCTAssertThrowsError(
            try NearbyWire.encode(.request(Array(repeating: String(repeating: "ab", count: 32), count: 5000), final: true)))
    }

    /// A peer holding the key that sends an oversized, malformed or unasked-for frame is cut
    /// off: the connection closes, nothing is applied, and the app keeps running.
    func testABadFrameFromAPeerClosesTheConnection() async throws {
        let name = String(repeating: "cd", count: 32)
        var unasked = try NearbyWire.encode(.hello(version: 1))
        unasked += try NearbyWire.encode(.record(name: name, envelope: Data(repeating: 1, count: 100)))
        let cases: [(String, Data, NearbyProtocolError)] = [
            ("oversized", Data([0x7f, 0xff, 0xff, 0xff, 2]), .oversized),
            ("unknown type", Data([0, 0, 0, 1, 99]), .malformed),
            ("garbage", Data("GET / HTTP/1.1\r\n\r\n".utf8), .malformed),
            ("a record nobody asked for", unasked, .unexpected),
            ("another version", try NearbyWire.encode(.hello(version: 9)), .unsupportedVersion),
        ]
        for (label, bytes, expected) in cases {
            let a = phone("A-\(label)", keys: MemorySyncKeyStore())
            let key = try await a.nearbyOn()
            let spy = SpyPeer(a.sync)
            let error = try await sendRaw(bytes, to: spy, key: key)
            XCTAssertEqual(error, expected, label)
            XCTAssertEqual(spy.received, 0, label)
        }
    }

    // MARK: Pairing

    func testPairingSendsTheKeyOnceAndOnlyWithTheRightSecret() async throws {
        let key = SyncKey.generate()
        let invitation = try PairingInvitation(service: NearbyPairing.randomServiceName())
        let inviter = PairingInviter(key: key, invitation: invitation, advertise: false)
        let port = try await inviter.start()

        // Another invitation's secret (a stale photo of another code) fails the handshake,
        // and doesn't use up the invitation.
        let wrong = try PairingInvitation(service: invitation.service)
        await XCTAssertThrowsErrorAsync(try await PairingJoiner.join(wrong, endpoint: .loopback(port), timeout: .seconds(5))) {
            XCTAssertEqual($0 as? NearbyPairing.JoinError, .unreachable)
        }

        let received = try await PairingJoiner.join(invitation, endpoint: .loopback(port), timeout: .seconds(5))
        XCTAssertEqual(received, key)
        XCTAssertEqual(received.fingerprint, key.fingerprint)
        let outcome = await inviter.result()
        XCTAssertEqual(outcome, .sent)

        // Only once: the listener stopped.
        await XCTAssertThrowsErrorAsync(
            try await PairingJoiner.join(invitation, endpoint: .loopback(port), timeout: .seconds(3)))
    }

    func testAnExpiredInvitationSendsNothing() async throws {
        let invitation = try PairingInvitation(service: NearbyPairing.randomServiceName())
        let inviter = PairingInviter(
            key: SyncKey.generate(), invitation: invitation, lifetime: .milliseconds(200), advertise: false)
        let port = try await inviter.start()
        let outcome = await inviter.result()
        XCTAssertEqual(outcome, .expired)
        await XCTAssertThrowsErrorAsync(
            try await PairingJoiner.join(invitation, endpoint: .loopback(port), timeout: .seconds(3)))
    }

    func testThePairingLifetimeIsTwoMinutes() {
        XCTAssertEqual(PairingInvitation.lifetime, 120)
    }

    /// Joining asks before replacing a key: a phone that syncs with another key is told, and
    /// one with iCloud sync on that other key turns iCloud sync off when it confirms.
    func testAdoptingAPairedKeySaysWhatItReplaces() async throws {
        let fresh = phone("Fresh", keys: MemorySyncKeyStore())
        let paired = SyncKey.generate()
        let none = await fresh.sync.pairingImpact(of: paired)
        XCTAssertEqual(none, SessionSync.PairingImpact(), "a phone with no key replaces nothing")

        let other = phone("Other", keys: MemorySyncKeyStore())
        await other.sync.turnOn()
        let impact = await other.sync.pairingImpact(of: paired)
        XCTAssertEqual(impact, SessionSync.PairingImpact(replacesKey: true, turnsOffICloud: true))
        try other.keys.save(paired)
        await other.sync.adoptPairedKey(paired)
        XCTAssertFalse(other.store.state.isEnabled, "iCloud sync on the old key turned off")
        XCTAssertEqual(other.store.state.nearbyKey, paired.id)
        XCTAssertTrue(other.store.state.nearbyEnabled)
        let used = await other.sync.activateNearby()
        XCTAssertEqual(used, paired)
    }

    /// A phone that has the key nearby but no iCloud pin can turn iCloud sync on: the
    /// nearby key is published, not mistaken for a removed zone.
    func testTurningICloudOnAfterNearbyPublishesTheNearbyKey() async throws {
        let a = phone("A", keys: MemorySyncKeyStore())
        let key = try await a.nearbyOn()
        // A newer key in the keychain (another device's, lost in a race) doesn't win.
        try a.keys.save(SyncKey.generate())
        await a.sync.turnOn()
        let status = await a.status
        guard case .upToDate = status.status else { return XCTFail("iCloud sync is \(status.status)") }
        XCTAssertEqual(a.store.state.pinnedKey, key.id)
        XCTAssertNil(status.notice)
    }

    // MARK: Review findings (#342)

    /// "They Don't Match" leaves nothing behind: the received key was never stored, so
    /// turning nearby on later doesn't pick it, and the inviting phone can't connect.
    func testARejectedPairingKeyIsNeitherStoredNorUsed() async throws {
        let theirs = SyncKey.generate()
        let invitation = try PairingInvitation(service: NearbyPairing.randomServiceName())
        let inviter = PairingInviter(key: theirs, invitation: invitation, advertise: false)
        let port = try await inviter.start()
        let b = phone("B", keys: MemorySyncKeyStore())
        let model = await MainActor.run { SyncModel(engine: b.sync) }
        let (received, _) = try await model.join(invitation, endpoint: .loopback(port))
        XCTAssertEqual(received, theirs)
        // The person taps They Don't Match: the sheet closes, the key goes with it.
        XCTAssertFalse(try b.keys.keys(preferring: nil).contains(theirs), "the key wasn't stored")

        let used = try await b.nearbyOn()
        XCTAssertNotEqual(used, theirs, "turning nearby on doesn't pick the rejected key")
        XCTAssertNotEqual(b.store.state.nearbyKey, theirs.id)
        let a = phone("A", keys: MemorySyncKeyStore())
        try a.keys.save(theirs)
        let keyA = try await a.nearbyOn()
        XCTAssertEqual(keyA, theirs)
        let result = try await link(server: a.sync, serverKey: keyA, client: b.sync, clientKey: used)
        XCTAssertFalse(result.serverOpened || result.clientOpened, "no handshake with the rejected phone")

        // They Match stores and uses it.
        try await model.adoptPairedKey(received)
        XCTAssertTrue(try b.keys.keys(preferring: nil).contains(theirs))
        let adopted = await b.sync.activateNearby()
        XCTAssertEqual(adopted, theirs)
    }

    /// A recording restored from a backup without the ledger doesn't come back on a phone
    /// that deleted it: it is stamped when it ended, so the deletion (later) wins.
    func testARestoredRecordingDoesNotOutliveADeletionElsewhere() async throws {
        let keychain = MemorySyncKeyStore()
        let a = phone("A", keys: keychain)
        let b = phone("B", keys: keychain)
        let c = phone("C", keys: keychain)
        let key = try await c.nearbyOn()
        let session = UUID()
        try c.addRecording(session, track: "deleted on C")
        let backup = try c.copyOfRecording(session)
        clock.advance(10)
        _ = try await c.delete(session)

        // A is restored from a backup that has the recording but not the sync state.
        clock.advance(10)
        try a.receiveFromWatch(backup, session: session)
        let keyA = try await a.nearbyOn()
        let keyB = try await b.nearbyOn()
        XCTAssertEqual(keyA, key)
        XCTAssertEqual(keyB, key)
        try await syncNearby(a, b)
        XCTAssertNotNil(b.storage.historyFolder(for: session), "a phone that never had it gets it")

        clock.advance(10)
        try await syncNearby(a, c)
        XCTAssertNil(c.storage.historyFolder(for: session), "the deletion on C holds")
        XCTAssertNotNil(c.storage.deletedEntry(for: session))
        XCTAssertNil(a.storage.historyFolder(for: session), "A takes the deletion")
        XCTAssertNotNil(a.storage.deletedEntry(for: session), "into Recently Deleted, for undo")
        try await syncNearby(a, b)
        XCTAssertNil(b.storage.historyFolder(for: session))
    }

    /// What a peer's inventories name is kept for the connection, but bounded: inventories
    /// that together name more than the limit close the connection.
    func testAPeerCannotGrowWhatThisSideHoldsWithoutBound() async throws {
        let a = phone("A", keys: MemorySyncKeyStore())
        let key = try await a.nearbyOn()
        func names(_ range: Range<Int>) -> [NearbyItem] {
            range.map { NearbyItem(name: String(format: "%064x", $0), stamp: SyncStamp(revision: 1, device: "peer")) }
        }
        var bytes = try NearbyWire.encode(.hello(version: 1))
        bytes += try NearbyWire.encode(.inventory(names(0..<10), final: true))
        // The same names again add nothing.
        bytes += try NearbyWire.encode(.inventory(names(0..<10), final: true))
        bytes += try NearbyWire.encode(.inventory(names(10..<11), final: true))
        let error = try await sendRaw(bytes, to: SpyPeer(a.sync), key: key, maximumPeerNames: 10)
        XCTAssertEqual(error, .oversized)
    }

    /// A record too large for one frame doesn't end the exchange: it is answered as absent,
    /// the other records sync, and it isn't asked for again.
    func testARecordTooLargeForAFrameDoesNotStopTheExchange() async throws {
        let (a, b) = try await twoNearbyPhones()
        let large = UUID()
        let small = UUID()
        try a.addRecording(large, track: "large")
        // A sparse file: over the frame limit once read, without writing it out.
        let folder = try XCTUnwrap(a.storage.historyFolder(for: large))
        let big = folder.appendingPathComponent("motion.ndjson")
        XCTAssertTrue(FileManager.default.createFile(atPath: big.path, contents: nil))
        let handle = try FileHandle(forWritingTo: big)
        try handle.truncate(atOffset: UInt64(NearbyWire.maximumEnvelopeLength) + 1)
        try handle.close()
        try a.addRecording(small, track: "small")
        try await a.editDetails(large, name: "Long one", notes: "")

        let first = try await syncNearby(a, b)
        XCTAssertNotNil(b.storage.historyFolder(for: small), "the other records synced")
        XCTAssertEqual(try b.details(large)?.name, "Long one")
        XCTAssertNil(b.storage.historyFolder(for: large))
        XCTAssertEqual(first.b.absent, 1, "answered as absent")

        let again = try await syncNearby(a, b)
        XCTAssertEqual(again.b.absent + again.a.recordsSent, 0, "not asked for again")
    }

    /// One connection stays open while A deletes a session, B deletes it for good, and A
    /// undoes: B gets the recording back and pulls its details by name, though A listed
    /// them before on this connection.
    func testARestoreOnAnOpenConnectionPullsTheDetails() async throws {
        let (a, b) = try await twoNearbyPhones()
        let session = UUID()
        try a.addRecording(session, track: "open connection")
        let live = try await LiveLink.open(a, b, idle: .seconds(30))
        await live.settle()
        try await a.editDetails(session, name: "Kept name", notes: "")
        await live.server.localChange()
        await live.settle()
        XCTAssertEqual(try b.details(session)?.name, "Kept name")

        clock.advance(10)
        _ = try await a.delete(session)
        await live.server.localChange()
        await live.settle()
        XCTAssertNotNil(b.storage.deletedEntry(for: session))
        try b.deleteForGood(session)
        XCTAssertNil(try b.details(session))

        clock.advance(10)
        try await a.recover(session)
        await live.server.localChange()
        await live.settle()
        await live.close()
        XCTAssertNotNil(b.storage.historyFolder(for: session))
        XCTAssertEqual(try b.details(session)?.name, "Kept name", "B pulled the details")
        XCTAssertTrue(b.store.state.toPull.isEmpty, "and only then ended the pull")
    }

    // MARK: Re-check findings (#342)

    /// B asks for A's details of a session B deleted for good; while A holds that answer,
    /// A undoes the deletion. B drops the details (the session was gone when they came),
    /// then gets the recording back: its pull asks again, and B ends with the details.
    func testAnAnswerFromBeforeARestoreDoesNotEndItsPull() async throws {
        let (a, b) = try await twoNearbyPhones()
        let session = UUID()
        try a.addRecording(session, track: "overlap")
        try await syncNearby(a, b)
        try await a.editDetails(session, name: "Kept name", notes: "")
        try await syncNearby(a, b)
        clock.advance(10)
        _ = try await a.delete(session)
        try await syncNearby(a, b)
        try b.deleteForGood(session)

        // A fresh connection: A lists the details, B (which forgot them) asks for them.
        let detailsName = try XCTUnwrap(try a.opaqueName(for: .init(.sessionDetails, session)))
        let holding = HoldingPeer(a.sync, holding: detailsName)
        let live = try await LiveLink.open(a, b, idle: .seconds(30), serverPeer: holding)
        await holding.waitUntilHeld()
        clock.advance(10)
        try await a.recover(session)
        await live.server.localChange()
        // B asks for the recording too, behind the held answer.
        try await Task.sleep(for: .milliseconds(500))
        holding.release()
        await live.settle()
        await live.close()
        XCTAssertNotNil(b.storage.historyFolder(for: session))
        XCTAssertEqual(try b.details(session)?.name, "Kept name", "B pulled the details after the restore")
        XCTAssertTrue(b.store.state.toPull.isEmpty)
    }

    /// The recording phone's clock was fast: the recording says it ended after it was
    /// really deleted elsewhere. A copy restored without the ledger still loses to the
    /// deletion.
    func testARestoredRecordingFromAFastClockDoesNotOutliveADeletion() async throws {
        let keychain = MemorySyncKeyStore()
        let a = phone("A", keys: keychain)
        let b = phone("B", keys: keychain)
        let c = phone("C", keys: keychain)
        _ = try await c.nearbyOn()
        let session = UUID()
        try c.addRecording(session, track: "fast clock", endedAt: clock.now.addingTimeInterval(3600))
        let backup = try c.copyOfRecording(session)
        clock.advance(10)
        _ = try await c.delete(session)

        clock.advance(10)
        try a.receiveFromWatch(backup, session: session)
        _ = try await a.nearbyOn()
        _ = try await b.nearbyOn()
        try await syncNearby(a, b)
        XCTAssertNotNil(b.storage.historyFolder(for: session))
        clock.advance(10)
        try await syncNearby(a, c)
        XCTAssertNil(c.storage.historyFolder(for: session), "the deletion on C holds")
        XCTAssertNil(a.storage.historyFolder(for: session), "A takes the deletion")
    }

    /// A recording too large for a frame is answered as absent from its files' sizes,
    /// without packing (reading) it.
    func testATooLargeRecordingIsNotReadIntoMemory() async throws {
        let (a, b) = try await twoNearbyPhones()
        let large = UUID()
        try a.addRecording(large, track: "large")
        let folder = try XCTUnwrap(a.storage.historyFolder(for: large))
        let big = folder.appendingPathComponent("motion.ndjson")
        XCTAssertTrue(FileManager.default.createFile(atPath: big.path, contents: nil))
        let handle = try FileHandle(forWritingTo: big)
        try handle.truncate(atOffset: UInt64(NearbyWire.maximumEnvelopeLength) + 1)
        try handle.close()
        RecordingContainer.packed.withLock { $0[folder.lastPathComponent] = nil }

        let result = try await syncNearby(a, b)
        XCTAssertEqual(result.b.absent, 1)
        XCTAssertNil(b.storage.historyFolder(for: large))
        let packs = RecordingContainer.packed.withLock { $0[folder.lastPathComponent] }
        XCTAssertNil(packs, "never packed")
    }

    /// Review of #374, re-check 2: a recording from before raw format 2 is measured as its
    /// converted copy, under the same lock as sealing; one too large for a frame is answered
    /// as absent without packing (reading) the copy, which is removed.
    func testATooLargeRecordingFromBeforeFormat2IsNotReadIntoMemory() async throws {
        let (a, b) = try await twoNearbyPhones()
        let large = UUID()
        let folder = try a.addRecordingFromBeforeFormat2(large)
        let big = folder.appendingPathComponent("gps.ndjson")
        let handle = try FileHandle(forWritingTo: big)
        try handle.truncate(atOffset: UInt64(NearbyWire.maximumEnvelopeLength) + 1)
        try handle.close()
        let isCopy = { (name: String) in name.hasPrefix("sent-") }
        RecordingContainer.packed.withLock { $0 = $0.filter { !isCopy($0.key) && $0.key != folder.lastPathComponent } }

        let result = try await syncNearby(a, b)
        XCTAssertEqual(result.b.absent, 1)
        XCTAssertNil(b.storage.historyFolder(for: large))
        let packs = RecordingContainer.packed.withLock { $0.keys.filter(isCopy) }
        XCTAssertEqual(packs, [], "the converted copy is never packed")
        XCTAssertNil(RecordingContainer.packed.withLock { $0[folder.lastPathComponent] }, "nor the original")
        let staged = (try? FileManager.default.contentsOfDirectory(atPath: a.storage.staging.path)) ?? []
        XCTAssertEqual(staged, [], "and removed")
    }

    /// Names this side sends count toward its own library, not the cap on what the other
    /// side may name: two libraries each within the cap sync, though together they're over.
    func testOwnRecordsDoNotCountTowardThePeerCap() async throws {
        let (a, b) = try await twoNearbyPhones()
        let mine = [UUID(), UUID()]
        for session in mine { try a.addRecording(session, track: "A's") }
        let theirs = UUID()
        try b.addRecording(theirs, track: "B's")
        let live = try await LiveLink.open(a, b, idle: .seconds(30), maximumPeerNames: 3)
        await live.settle()
        try await b.editDetails(theirs, name: "Named on B", notes: "")
        await live.client.localChange()
        await live.settle()
        let closed = await live.server.isClosed
        await live.close()
        XCTAssertFalse(closed, "A kept the connection")
        XCTAssertEqual(try a.details(theirs)?.name, "Named on B")
        for session in mine { XCTAssertNotNil(b.storage.historyFolder(for: session)) }
    }

    // MARK: App

    func testInfoPlistDeclaresLocalNetworkBonjourAndCamera() {
        let info = Bundle.main.infoDictionary ?? [:]
        XCTAssertTrue((info["NSLocalNetworkUsageDescription"] as? String)?.contains("Nearby Devices") == true)
        XCTAssertEqual(
            Set(info["NSBonjourServices"] as? [String] ?? []), [NearbyService.serviceType, NearbyPairing.serviceType])
        XCTAssertTrue((info["NSCameraUsageDescription"] as? String)?.contains("pairing code") == true)
    }

    /// The names a device advertises are random and say nothing about it.
    func testAdvertisedNamesAreRandom() {
        let names = (0..<50).map { _ in NearbyService.randomInstanceName() }
        XCTAssertEqual(Set(names).count, names.count)
        for name in names {
            XCTAssertTrue(name.hasPrefix("mg-"))
            XCTAssertEqual(name.count, 19)
            XCTAssertFalse(name.localizedCaseInsensitiveContains("iphone"))
        }
        XCTAssertNotEqual(NearbyPairing.randomServiceName(), NearbyPairing.randomServiceName())
    }

    func testNearbyDemoFlagsAreDebugOnly() {
        #if DEBUG
            guard case .connected(2, _)? = NearbyDemo.snapshot(arguments: ["MadeGood", "-demoNearby", "connected"])?.status
            else { return XCTFail("-demoNearby connected shows two devices") }
            XCTAssertEqual(PairingDemo.step(arguments: ["MadeGood", "-demoPairing", "scanMatch"]), .scanMatch)
            XCTAssertFalse(SyncModel.syncs(arguments: ["MadeGood", "-demoNearby", "looking"]))
            XCTAssertFalse(SyncModel.syncs(arguments: ["MadeGood", "-demoPairing", "code"]))
            XCTAssertNotNil(PairingDemo.invitation)
        #else
            XCTAssertNil(NearbyDemo.snapshot(arguments: ["MadeGood", "-demoNearby", "connected"]))
            XCTAssertNil(PairingDemo.step(arguments: ["MadeGood", "-demoPairing", "code"]))
        #endif
        XCTAssertNil(NearbyDemo.snapshot(arguments: ["MadeGood"]))
    }

    func testNearbyStatusText() {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        XCTAssertEqual(NearbyText.status(.connected(devices: 1, lastSynced: nil), now: now), "Connected to 1 device")
        XCTAssertEqual(NearbyText.status(.connected(devices: 3, lastSynced: nil), now: now), "Connected to 3 devices")
        XCTAssertEqual(NearbyText.status(.looking(lastSynced: nil), now: now), "Looking for your devices…")
        XCTAssertTrue(NearbyText.status(.looking(lastSynced: now), now: now).hasPrefix("Looking for your devices · synced"))
        XCTAssertNotNil(NearbyText.explanation(.problem(.localNetworkDenied)))
    }

    // MARK: Helpers

    /// Connects `a` (listening) and `b` over loopback with their nearby keys and runs both
    /// sides until the connection goes idle. Returns what each side sent and received.
    @discardableResult
    private func syncNearby(_ a: Phone, _ b: Phone) async throws -> (a: NearbyExchange.Counts, b: NearbyExchange.Counts) {
        let activeA = await a.sync.activateNearby()
        let activeB = await b.sync.activateNearby()
        let keyA = try XCTUnwrap(activeA)
        let keyB = try XCTUnwrap(activeB)
        let result = try await link(server: a.sync, serverKey: keyA, client: b.sync, clientKey: keyB)
        XCTAssertTrue(result.serverOpened && result.clientOpened, "the phones connected")
        XCTAssertNil(result.serverError ?? nil)
        XCTAssertNil(result.clientError ?? nil)
        return (result.server, result.client)
    }

    private struct LinkResult {
        var serverOpened = false
        var clientOpened = false
        var server = NearbyExchange.Counts()
        var client = NearbyExchange.Counts()
        var serverError: NearbyProtocolError??
        var clientError: NearbyProtocolError??
    }

    private func link(
        server: any NearbyPeer, serverKey: SyncKey, client: any NearbyPeer, clientKey: SyncKey
    ) async throws -> LinkResult {
        let listener = try NearbyListener(parameters: NearbyTLS.parameters(for: serverKey), service: nil)
        defer { listener.stop() }
        let accepted = AsyncStream<NWConnection>.makeStream()
        let port = try await listener.start(accept: { accepted.continuation.yield($0) })
        let idle = self.idle

        async let clientSide: (Bool, NearbyExchange.Counts, NearbyProtocolError?) = {
            let channel = NWFrameChannel(
                connection: NWConnection(to: .loopback(port), using: NearbyTLS.parameters(for: clientKey)))
            do {
                try await channel.open(timeout: .seconds(5))
            } catch {
                return (false, .init(), nil)
            }
            let exchange = NearbyExchange(channel: channel, key: clientKey, peer: client, idleTimeout: idle)
            let error = await exchange.run()
            return (true, await exchange.counts, error)
        }()

        var result = LinkResult()
        let connection: NWConnection? = await withTaskGroup(of: NWConnection?.self) { group in
            group.addTask {
                var iterator = accepted.stream.makeAsyncIterator()
                return await iterator.next()
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(5))
                accepted.continuation.finish()
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            accepted.continuation.finish()
            return first
        }
        if let connection {
            let channel = NWFrameChannel(connection: connection)
            do {
                try await channel.open(timeout: .seconds(5))
                result.serverOpened = true
                let exchange = NearbyExchange(channel: channel, key: serverKey, peer: server, idleTimeout: idle)
                result.serverError = .some(await exchange.run())
                result.server = await exchange.counts
            } catch {}
        }
        let (opened, counts, error) = await clientSide
        result.clientOpened = opened
        result.client = counts
        if opened { result.clientError = .some(error) }
        // Idle closes: that isn't an error.
        if result.serverError == .some(.closed) { result.serverError = .some(nil) }
        if result.clientError == .some(.closed) { result.clientError = .some(nil) }
        return result
    }

    /// Opens a connection with `key` to an exchange for `peer`, sends `bytes` as they are,
    /// and returns the error that ended the exchange.
    private func sendRaw(
        _ bytes: Data, to peer: any NearbyPeer, key: SyncKey, maximumPeerNames: Int = NearbyWire.maximumItems
    ) async throws -> NearbyProtocolError? {
        let listener = try NearbyListener(parameters: NearbyTLS.parameters(for: key), service: nil)
        defer { listener.stop() }
        let accepted = AsyncStream<NWConnection>.makeStream()
        let port = try await listener.start(accept: { accepted.continuation.yield($0) })
        let client = NWFrameChannel(connection: NWConnection(to: .loopback(port), using: NearbyTLS.parameters(for: key)))
        defer { client.close() }
        async let opened: Void = client.open(timeout: .seconds(5))
        var connections = accepted.stream.makeAsyncIterator()
        let next = await connections.next()
        let server = NWFrameChannel(connection: try XCTUnwrap(next))
        try await server.open(timeout: .seconds(5))
        try await opened
        client.connection.send(content: bytes, completion: .idempotent)
        let exchange = NearbyExchange(
            channel: server, key: key, peer: peer, idleTimeout: .seconds(5), maximumPeerNames: maximumPeerNames)
        return await exchange.run()
    }
}

/// Two phones on one nearby connection that stays open: `settle` waits until both sides
/// have gone quiet.
final class LiveLink: @unchecked Sendable {
    let listener: NearbyListener
    let server: NearbyExchange
    let client: NearbyExchange
    private let tasks: [Task<NearbyProtocolError?, Never>]

    private init(listener: NearbyListener, server: NearbyExchange, client: NearbyExchange) {
        self.listener = listener
        self.server = server
        self.client = client
        tasks = [Task { await server.run() }, Task { await client.run() }]
    }

    static func open(
        _ a: Phone, _ b: Phone, idle: Duration, serverPeer: (any NearbyPeer)? = nil,
        maximumPeerNames: Int = NearbyWire.maximumItems
    ) async throws -> LiveLink {
        let activeA = await a.sync.activateNearby()
        let activeB = await b.sync.activateNearby()
        let keyA = try XCTUnwrap(activeA)
        let keyB = try XCTUnwrap(activeB)
        let listener = try NearbyListener(parameters: NearbyTLS.parameters(for: keyA), service: nil)
        let accepted = AsyncStream<NWConnection>.makeStream()
        let port = try await listener.start(accept: { accepted.continuation.yield($0) })
        let clientChannel = NWFrameChannel(
            connection: NWConnection(to: .loopback(port), using: NearbyTLS.parameters(for: keyB)))
        async let opened: Void = clientChannel.open(timeout: .seconds(5))
        var connections = accepted.stream.makeAsyncIterator()
        let next = await connections.next()
        let serverChannel = NWFrameChannel(connection: try XCTUnwrap(next))
        try await serverChannel.open(timeout: .seconds(5))
        try await opened
        return LiveLink(
            listener: listener,
            server: NearbyExchange(
                channel: serverChannel, key: keyA, peer: serverPeer ?? a.sync, idleTimeout: idle,
                maximumPeerNames: maximumPeerNames),
            client: NearbyExchange(channel: clientChannel, key: keyB, peer: b.sync, idleTimeout: idle))
    }

    /// Waits until neither side's counts changed for a while (or 10 s passed).
    func settle() async {
        var last: [NearbyExchange.Counts] = []
        var quiet = 0
        for _ in 0..<200 {
            try? await Task.sleep(for: .milliseconds(50))
            let now = [await server.counts, await client.counts]
            if now == last, now.allSatisfy({ $0.rounds > 0 }) {
                quiet += 1
                if quiet >= 8 { return }
            } else {
                quiet = 0
            }
            last = now
        }
    }

    func close() async {
        await server.close()
        await client.close()
        for task in tasks { _ = await task.value }
        listener.stop()
    }
}

/// A phone's sync as a nearby peer, except that it holds back sealing one record the first
/// time until released, so a test can overlap requests.
final class HoldingPeer: NearbyPeer, @unchecked Sendable {
    let sync: SessionSync
    let held: String
    private let reached = AsyncStream<Void>.makeStream()
    private let released = AsyncStream<Void>.makeStream()
    private let lock = NSLock()
    private var holding = true

    init(_ sync: SessionSync, holding name: String) {
        self.sync = sync
        held = name
    }

    /// Returns once sealing the held record started.
    func waitUntilHeld() async {
        var iterator = reached.stream.makeAsyncIterator()
        _ = await iterator.next()
    }

    func release() { released.continuation.yield() }

    func nearbyInventory(key: SyncKey) async -> [String: SyncStamp]? { await sync.nearbyInventory(key: key) }
    func orderForPeer(_ requested: [String], key: SyncKey) async -> [String] {
        await sync.orderForPeer(requested, key: key)
    }
    func sealForPeer(named name: String, key: SyncKey) async -> SealedRecord? {
        if name == held, lock.withLock({ () -> Bool in defer { holding = false }; return holding }) {
            reached.continuation.yield()
            var iterator = released.stream.makeAsyncIterator()
            _ = await iterator.next()
        }
        return await sync.sealForPeer(named: name, key: key)
    }
    func peerConnected(key: SyncKey) async { await sync.peerConnected(key: key) }
    func receivedFromPeer(_ records: [TransportRecord], key: SyncKey) async {
        await sync.receivedFromPeer(records, key: key)
    }
    func nearbyPulls(key: SyncKey) async -> [String: Int] { await sync.nearbyPulls(key: key) }
    func peerExchangeFinished(key: SyncKey, answered: [String: Int]) async {
        await sync.peerExchangeFinished(key: key, answered: answered)
    }
}

/// Counts what an exchange asks of a phone's sync, and passes it on.
final class SpyPeer: NearbyPeer, @unchecked Sendable {
    let sync: SessionSync
    private let lock = NSLock()
    private var callCount = 0
    private var receivedCount = 0

    init(_ sync: SessionSync) { self.sync = sync }

    var calls: Int { lock.withLock { callCount } }
    var received: Int { lock.withLock { receivedCount } }

    private func called() { lock.withLock { callCount += 1 } }

    func nearbyInventory(key: SyncKey) async -> [String: SyncStamp]? {
        called()
        return await sync.nearbyInventory(key: key)
    }

    func orderForPeer(_ requested: [String], key: SyncKey) async -> [String] {
        called()
        return await sync.orderForPeer(requested, key: key)
    }

    func sealForPeer(named name: String, key: SyncKey) async -> SealedRecord? {
        called()
        return await sync.sealForPeer(named: name, key: key)
    }

    func peerConnected(key: SyncKey) async {
        called()
        await sync.peerConnected(key: key)
    }

    func receivedFromPeer(_ records: [TransportRecord], key: SyncKey) async {
        called()
        lock.withLock { receivedCount += records.count }
        await sync.receivedFromPeer(records, key: key)
    }

    func nearbyPulls(key: SyncKey) async -> [String: Int] {
        called()
        return await sync.nearbyPulls(key: key)
    }

    func peerExchangeFinished(key: SyncKey, answered: [String: Int]) async {
        called()
        await sync.peerExchangeFinished(key: key, answered: answered)
    }
}

extension Phone {
    /// A finished recording in History whose `meta.json` says it ended at `endedAt`.
    func addRecording(_ session: UUID, track: String, endedAt: Date) throws {
        let folder = storage.recordingsRoot.appendingPathComponent(session.uuidString.lowercased())
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let end = endedAt.timeIntervalSince1970
        let meta = RawFormat.Meta(
            sessionId: session, sport: .kayak, startedAt: end - 60, endedAt: end,
            device: .init(kind: "phone", model: "iPhone0,0", os: "iOS 26.0"), app: .init(version: "0", build: "0"))
        try RawFormat.encodeMeta(meta).write(to: folder.appendingPathComponent(RawFormat.metaFileName))
        try Data("{\"note\":\"\(track)\"}\n".utf8).write(to: folder.appendingPathComponent("gps.ndjson"))
    }

    /// Turns nearby sync on and returns the key it runs with.
    func nearbyOn() async throws -> SyncKey {
        await sync.setNearbyEnabled(true)
        let key = await sync.activateNearby()
        return try XCTUnwrap(key)
    }
}

extension NWEndpoint {
    static func loopback(_ port: UInt16) -> NWEndpoint {
        .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!)
    }
}

func XCTAssertThrowsErrorAsync<T>(
    _ expression: @autoclosure () async throws -> T, file: StaticString = #filePath, line: UInt = #line,
    _ handler: (any Error) -> Void = { _ in }
) async {
    do {
        _ = try await expression()
        XCTFail("no error was thrown", file: file, line: line)
    } catch {
        handler(error)
    }
}
