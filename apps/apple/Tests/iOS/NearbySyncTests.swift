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
    private func sendRaw(_ bytes: Data, to peer: any NearbyPeer, key: SyncKey) async throws -> NearbyProtocolError? {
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
        let exchange = NearbyExchange(channel: server, key: key, peer: peer, idleTimeout: .seconds(5))
        return await exchange.run()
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

    func peerExchangeFinished(key: SyncKey) async {
        called()
        await sync.peerExchangeFinished(key: key)
    }
}

extension Phone {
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
