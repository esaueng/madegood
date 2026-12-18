import Foundation
import SyncKit
import WaterKit
import XCTest

@testable import MadeGood

/// The merge rules for routes and waypoints (docs/formats.md, "Route and waypoint records"),
/// one incoming version at a time, in orders a transport may deliver them, and how a local
/// edit is recorded. `DeviceSyncTests` runs the same rules end to end between phones.
final class RouteSyncTests: XCTestCase {
    private var root: URL!
    private let day = Date(timeIntervalSince1970: 1_750_000_000)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("RouteSync-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func repository(sync: SyncStateStore? = nil) -> RouteRepository {
        RouteRepository(root: root.appendingPathComponent("Routes-\(UUID().uuidString)"), sync: sync)
    }

    /// A sync state as one left by turning sync on, so local edits are recorded.
    private func syncState() -> SyncStateStore {
        let store = SyncStateStore(directory: root.appendingPathComponent("Sync-\(UUID().uuidString)"))
        store.update { $0.acknowledgedWarning = true }
        XCTAssertTrue(store.exists)
        return store
    }

    private func point(_ name: String, _ longitude: Double) -> Waypoint {
        Waypoint(name: name, latitude: 10, longitude: longitude)
    }

    private func stamp(_ revision: Int64) -> SyncStamp { SyncStamp(revision: revision, device: "other") }

    private func routeRecord(_ route: Route, _ waypoints: [Waypoint], at revision: Int64) throws -> SyncRecord {
        SyncRecord(
            id: .init(.route, route.id), stamp: stamp(revision),
            body: .data(try RouteRecordBodies.encode(route, waypoints: waypoints)))
    }

    private func waypointRecord(_ waypoint: Waypoint, at revision: Int64) throws -> SyncRecord {
        SyncRecord(
            id: .init(.waypoint, waypoint.id), stamp: stamp(revision),
            body: .data(try RouteRecordBodies.encode(waypoint)))
    }

    private func deletion(_ id: SyncRecordID, at revision: Int64) -> SyncRecord {
        SyncRecord(id: id, stamp: stamp(revision), body: .tombstone)
    }

    /// decide → apply → commit, as `SessionSync.merge` does. Nil when the ledger doesn't
    /// take the version.
    @discardableResult
    private func merge(
        _ record: SyncRecord, into repository: RouteRepository, ledger: inout SyncLedger
    ) throws -> SessionSyncStorage.Outcome? {
        guard ledger.decide(incoming: record.stamp, for: record.id, now: 0) == .apply else { return nil }
        let outcome = try repository.lock.withLock { try repository.apply(record, ledger: ledger) }
        switch outcome {
        case .applied(_, let restamp, let collected):
            ledger.commit(record.stamp, isTombstone: record.isTombstone, for: record.id, now: 0)
            ledger.recordLocalChanges(restamp, now: 0)
            for (id, stamp) in collected { ledger.commit(stamp, isTombstone: true, for: id, now: 0) }
        case .superseded:
            ledger.recordLocalChanges([record.id: false], now: 0)
        case .skipped:
            break
        }
        return outcome
    }

    // MARK: Delivery order

    func testAWaypointThatArrivesBeforeItsRouteWaitsForIt() throws {
        let repository = repository(sync: syncState())
        var ledger = SyncLedger(device: "here")
        let (w1, w2) = (point("One", -30), point("Two", -29.99))
        try merge(waypointRecord(w1, at: 10), into: repository, ledger: &ledger)
        XCTAssertEqual(try repository.current().waypoints, [w1], "kept, though no route uses it yet")

        // An edit of another route here leaves it alone.
        try repository.edit(at: day) { store in
            let other = try store.createRoute(named: "Other", at: day)
            try store.addWaypoint(to: other.id, latitude: 10, longitude: -29, date: day)
            try store.removeWaypoint(at: 0, from: other.id, date: day)
        }
        XCTAssertTrue(try repository.current().waypoints.contains(w1))

        // The route brings the waypoint whose own record hasn't come yet.
        let route = Route(name: "Passage", waypointIDs: [w1.id, w2.id], created: day)
        let outcome = try merge(routeRecord(route, [w1, w2], at: 10), into: repository, ledger: &ledger)
        XCTAssertEqual(outcome, .applied(.added))
        XCTAssertEqual(try repository.current().waypoints(of: route.id), [w1, w2])
        XCTAssertNil(ledger.entry(for: .init(.waypoint, w2.id)), "its own record decides it")

        // Then that record, edited since, replaces the copy.
        var moved = w2
        moved.latitude = 10.5
        try merge(waypointRecord(moved, at: 12), into: repository, ledger: &ledger)
        XCTAssertEqual(try repository.current().waypoints(of: route.id), [w1, moved])
    }

    /// The deletion of a waypoint can arrive before the version of its route that dropped
    /// it: the waypoint stays while the older route here uses it, then goes.
    func testADeletedWaypointStaysForAnOlderRouteUntilItsNewVersionArrives() throws {
        let repository = repository()
        var ledger = SyncLedger(device: "here")
        let (w1, w2) = (point("One", -30), point("Two", -29.99))
        let route = Route(name: "Passage", waypointIDs: [w1.id, w2.id], created: day)
        try merge(routeRecord(route, [w1, w2], at: 10), into: repository, ledger: &ledger)
        try merge(waypointRecord(w1, at: 10), into: repository, ledger: &ledger)
        try merge(waypointRecord(w2, at: 10), into: repository, ledger: &ledger)

        XCTAssertEqual(
            try merge(deletion(.init(.waypoint, w1.id), at: 20), into: repository, ledger: &ledger), .applied(.none))
        XCTAssertEqual(try repository.current().waypoints(of: route.id), [w1, w2])
        XCTAssertEqual(ledger.entry(for: .init(.waypoint, w1.id))?.isTombstone, true)

        var shorter = route
        shorter.waypointIDs = [w2.id]
        try merge(routeRecord(shorter, [w2], at: 20), into: repository, ledger: &ledger)
        XCTAssertEqual(try repository.current().waypoints, [w2])
    }

    /// A route here newer than the deletion of one of its waypoints keeps the waypoint, as
    /// a change made here after the deletion.
    func testADeletedWaypointANewerRouteHereUsesIsKept() throws {
        let repository = repository()
        var ledger = SyncLedger(device: "here")
        let w1 = point("One", -30)
        let route = Route(name: "Passage", waypointIDs: [w1.id], created: day)
        try merge(routeRecord(route, [w1], at: 30), into: repository, ledger: &ledger)
        try merge(waypointRecord(w1, at: 10), into: repository, ledger: &ledger)

        let id = SyncRecordID(.waypoint, w1.id)
        XCTAssertEqual(try merge(deletion(id, at: 20), into: repository, ledger: &ledger), .superseded)
        XCTAssertEqual(try repository.current().waypoints, [w1])
        let entry = try XCTUnwrap(ledger.entry(for: id))
        XCTAssertFalse(entry.isTombstone)
        XCTAssertGreaterThan(entry.stamp, stamp(20))
    }

    /// A route newer than the deletion of a waypoint it uses brings the waypoint back from
    /// its body; an older one only keeps it until its own newer version arrives.
    func testARouteNewerThanAWaypointsDeletionBringsItBack() throws {
        let repository = repository()
        var ledger = SyncLedger(device: "here")
        let (w1, w2) = (point("One", -30), point("Two", -29.99))
        let id = SyncRecordID(.waypoint, w1.id)
        try merge(deletion(id, at: 20), into: repository, ledger: &ledger)

        let older = Route(name: "Older", waypointIDs: [w1.id, w2.id], created: day)
        XCTAssertEqual(
            try merge(routeRecord(older, [w1, w2], at: 15), into: repository, ledger: &ledger), .applied(.added))
        XCTAssertEqual(try repository.current().waypoints(of: older.id), [w1, w2])
        XCTAssertEqual(ledger.entry(for: id)?.isTombstone, true, "kept, still deleted")
        var dropped = older
        dropped.waypointIDs = [w2.id]
        try merge(routeRecord(dropped, [w2], at: 20), into: repository, ledger: &ledger)
        XCTAssertFalse(try repository.current().waypoints.contains { $0.id == w1.id })

        let newer = Route(name: "Newer", waypointIDs: [w1.id], created: day)
        XCTAssertEqual(
            try merge(routeRecord(newer, [w1], at: 30), into: repository, ledger: &ledger),
            .applied(.added, restamp: [id: false]))
        XCTAssertEqual(try repository.current().waypoints(of: newer.id), [w1])
        let entry = try XCTUnwrap(ledger.entry(for: id))
        XCTAssertFalse(entry.isTombstone)
        XCTAssertGreaterThan(entry.stamp, stamp(30))
    }

    /// Review finding (#385): a waypoint brought back over its deletion arrives before any
    /// route that uses it. It is written, not cleaned away as a deleted one, so the ledger
    /// never holds a version that isn't on disk.
    func testAWaypointNewerThanItsDeletionIsWrittenBeforeItsRoute() throws {
        let repository = repository()
        var ledger = SyncLedger(device: "here")
        let w1 = point("One", -30)
        let id = SyncRecordID(.waypoint, w1.id)
        try merge(deletion(id, at: 10), into: repository, ledger: &ledger)
        XCTAssertEqual(try merge(waypointRecord(w1, at: 20), into: repository, ledger: &ledger), .applied(.edited))
        XCTAssertEqual(try repository.current().waypoints, [w1])
        XCTAssertEqual(ledger.entry(for: id), .init(stamp: stamp(20), isTombstone: false))
        XCTAssertNotNil(try repository.lock.withLock { try repository.body(for: id) }, "it can be sent")
    }

    func testADeletedRouteGoesAndAnUnusedDeletedWaypointWithIt() throws {
        let repository = repository()
        var ledger = SyncLedger(device: "here")
        let (w1, w2) = (point("One", -30), point("Two", -29.99))
        let route = Route(name: "Passage", waypointIDs: [w1.id, w2.id], created: day)
        try merge(routeRecord(route, [w1, w2], at: 10), into: repository, ledger: &ledger)
        // One waypoint's deletion arrives first (kept for the route), the other's after.
        try merge(deletion(.init(.waypoint, w1.id), at: 20), into: repository, ledger: &ledger)
        XCTAssertEqual(
            try merge(deletion(.init(.route, route.id), at: 20), into: repository, ledger: &ledger), .applied(.deleted))
        XCTAssertEqual(try repository.current().waypoints, [w2], "its own deletion hasn't come yet")
        XCTAssertEqual(
            try merge(deletion(.init(.waypoint, w2.id), at: 20), into: repository, ledger: &ledger), .applied(.deleted))
        XCTAssertTrue(try repository.current().routes.isEmpty)
        XCTAssertTrue(try repository.current().waypoints.isEmpty)
    }

    func testABodyThisVersionCannotReadIsSkippedAndChangesNothing() throws {
        let repository = repository()
        var ledger = SyncLedger(device: "here")
        let w1 = point("One", -30)
        let route = Route(name: "Passage", waypointIDs: [w1.id], created: day)
        try merge(routeRecord(route, [w1], at: 10), into: repository, ledger: &ledger)
        let newer = SyncRecord(
            id: .init(.route, route.id), stamp: stamp(20),
            body: .data(Data(#"{"name":"Future","version":2}"#.utf8)))
        XCTAssertEqual(try merge(newer, into: repository, ledger: &ledger), .skipped)
        XCTAssertEqual(try repository.current().route(route.id)?.name, "Passage")
        XCTAssertEqual(ledger.entry(for: .init(.route, route.id))?.stamp, stamp(10), "not committed")
    }

    // MARK: Collecting unused waypoints (#386)

    /// A deletion of a route that leaves a waypoint the ledger holds live unused removes it
    /// with a deletion derived from the waypoint's own stamp.
    func testADeletedRouteCollectsAWaypointItLeftUnused() throws {
        let repository = repository()
        var ledger = SyncLedger(device: "here")
        let (w1, w2) = (point("One", -30), point("Two", -29.99))
        let route = Route(name: "Passage", waypointIDs: [w1.id, w2.id], created: day)
        try merge(routeRecord(route, [w1, w2], at: 10), into: repository, ledger: &ledger)
        try merge(waypointRecord(w1, at: 25), into: repository, ledger: &ledger)
        let id = SyncRecordID(.waypoint, w1.id)
        let collected = SyncStamp.collecting(stamp(25))
        XCTAssertEqual(
            try merge(deletion(.init(.route, route.id), at: 20), into: repository, ledger: &ledger),
            .applied(.deleted, collected: [id: collected]))
        XCTAssertEqual(try repository.current().waypoints, [w2], "W2's own record never came: not collected")
        XCTAssertEqual(ledger.entry(for: id), .init(stamp: collected, isTombstone: true))
    }

    /// A version of the route that drops a live waypoint collects it; one it never used, or
    /// a waypoint whose route hasn't arrived, is left alone.
    func testARouteVersionThatDropsALiveWaypointCollectsIt() throws {
        let repository = repository()
        var ledger = SyncLedger(device: "here")
        let (w1, w2, w3) = (point("One", -30), point("Two", -29.99), point("Three", -29.98))
        let route = Route(name: "Passage", waypointIDs: [w1.id, w2.id], created: day)
        try merge(routeRecord(route, [w1, w2], at: 10), into: repository, ledger: &ledger)
        for waypoint in [w1, w2, w3] { try merge(waypointRecord(waypoint, at: 10), into: repository, ledger: &ledger) }
        var shorter = route
        shorter.waypointIDs = [w2.id]
        XCTAssertEqual(
            try merge(routeRecord(shorter, [w2], at: 20), into: repository, ledger: &ledger),
            .applied(.edited, collected: [.init(.waypoint, w1.id): SyncStamp.collecting(stamp(10))]))
        XCTAssertEqual(Set(try repository.current().waypoints.map(\.id)), [w2.id, w3.id], "W3's route is on its way")
    }

    /// A collected deletion never outlasts a route that uses the waypoint: one here keeps it
    /// as a change made here, one that arrives later brings it back.
    func testARouteThatUsesACollectedWaypointBringsItBack() throws {
        let repository = repository()
        var ledger = SyncLedger(device: "here")
        let w1 = point("One", -30)
        let id = SyncRecordID(.waypoint, w1.id)
        let route = Route(name: "Passage", waypointIDs: [w1.id], created: day)
        try merge(routeRecord(route, [w1], at: 10), into: repository, ledger: &ledger)
        try merge(waypointRecord(w1, at: 30), into: repository, ledger: &ledger)
        // Collected elsewhere, at a stamp newer than this route's.
        let collected = SyncRecord(id: id, stamp: SyncStamp.collecting(stamp(30)), body: .tombstone)
        XCTAssertEqual(try merge(collected, into: repository, ledger: &ledger), .superseded)
        XCTAssertEqual(try repository.current().waypoints, [w1])
        XCTAssertGreaterThan(try XCTUnwrap(ledger.entry(for: id)).stamp, collected.stamp)

        // Here first, then a route older than the collection that uses it.
        let other = self.repository()
        var otherLedger = SyncLedger(device: "there")
        try merge(collected, into: other, ledger: &otherLedger)
        XCTAssertEqual(
            try merge(routeRecord(route, [w1], at: 10), into: other, ledger: &otherLedger),
            .applied(.added, restamp: [id: false]))
        XCTAssertEqual(try other.current().waypoints, [w1])
        XCTAssertEqual(otherLedger.entry(for: id)?.isTombstone, false)
    }

    // MARK: Devices converging (#386)

    /// One phone: its library, its sync state, and a clock.
    private final class Phone {
        let name: String
        let repository: RouteRepository
        let sync: SyncStateStore

        init(name: String, repository: RouteRepository, sync: SyncStateStore) {
            self.name = name
            self.repository = repository
            self.sync = sync
        }

        /// Every route and waypoint version it holds, as it would send them.
        func records() throws -> [SyncRecord] {
            try sync.state.ledger.entries.compactMap { id, entry in
                guard id.kind == .route || id.kind == .waypoint else { return nil }
                if entry.isTombstone { return SyncRecord(id: id, stamp: entry.stamp, body: .tombstone) }
                let body = try repository.lock.withLock { try repository.body(for: id) }
                guard let body else {
                    XCTFail("\(name) holds \(id) live with nothing to send")
                    return nil
                }
                return SyncRecord(id: id, stamp: entry.stamp, body: .data(body))
            }
            .sorted { $0.id.rawValue < $1.id.rawValue }
        }

        /// decide → apply → commit, as `SessionSync.merge` does.
        func receive(_ record: SyncRecord, now: Double) throws {
            let decision = sync.update { $0.ledger.decide(incoming: record.stamp, for: record.id, now: now) }
            guard decision == .apply else { return }
            let ledger = sync.state.ledger
            let outcome = try repository.lock.withLock { try repository.apply(record, ledger: ledger) }
            sync.update { state in
                switch outcome {
                case .applied(_, let restamp, let collected):
                    state.ledger.commit(record.stamp, isTombstone: record.isTombstone, for: record.id, now: now)
                    state.ledger.recordLocalChanges(restamp, now: now)
                    for (id, stamp) in collected { state.ledger.commit(stamp, isTombstone: true, for: id, now: now) }
                case .superseded:
                    state.ledger.recordLocalChanges([record.id: false], now: now)
                case .skipped:
                    break
                }
            }
        }
    }

    private func phone(_ name: String) -> Phone {
        let sync = SyncStateStore(directory: root.appendingPathComponent("Sync-\(name)-\(UUID().uuidString)"))
        sync.update { $0.acknowledgedWarning = true }
        return Phone(name: name, repository: repository(sync: sync), sync: sync)
    }

    /// Sends everything `from` holds to `to`, in the given order of its records.
    private func send(
        _ from: Phone, to: Phone, now: Double, order: (([SyncRecord]) -> [SyncRecord]) = { $0 }
    ) throws {
        for record in order(try from.records()) { try to.receive(record, now: now) }
    }

    /// Exchanges between every pair until nothing changes, then checks the phones agree.
    private func settle(_ phones: [Phone], now: Double, file: StaticString = #filePath, line: UInt = #line) throws {
        for _ in 0..<10 {
            let before = phones.map { $0.sync.state.ledger.entries }
            for from in phones { for to in phones where to !== from { try send(from, to: to, now: now) } }
            if phones.map({ $0.sync.state.ledger.entries }) == before { break }
        }
        let first = phones[0]
        for phone in phones.dropFirst() {
            XCTAssertEqual(
                phone.sync.state.ledger.entries.filter { [.route, .waypoint].contains($0.key.kind) },
                first.sync.state.ledger.entries.filter { [.route, .waypoint].contains($0.key.kind) },
                "\(phone.name) and \(first.name) hold different versions", file: file, line: line)
            XCTAssertEqual(
                try phone.repository.current().routes, try first.repository.current().routes, file: file, line: line)
            XCTAssertEqual(
                Set(try phone.repository.current().waypoints.map(\.id)),
                Set(try first.repository.current().waypoints.map(\.id)), file: file, line: line)
            XCTAssertEqual(
                Set(try phone.repository.current().waypoints.map { [$0.latitude, $0.longitude] }),
                Set(try first.repository.current().waypoints.map { [$0.latitude, $0.longitude] }),
                file: file, line: line)
        }
    }

    /// The scenario #385 left as a known limit, in many delivery orders: one phone removes
    /// a waypoint from a route, another (offline) renames the route still using it, and a
    /// third deletes the route. A phone that gets the rename before the waypoint's deletion
    /// keeps the waypoint for the route; once the route is deleted it is collected, and
    /// every phone ends with neither the route nor its waypoints.
    func testAWaypointKeptForARouteSinceDeletedIsCollectedEverywhere() throws {
        var generator = SeededGenerator(seed: 386)
        for round in 0..<12 {
            let (a, b, c, d) = (phone("A"), phone("B"), phone("C"), phone("D"))
            var t = day
            func tick() -> Date {
                t = t.addingTimeInterval(10)
                return t
            }
            let route = try a.repository.edit(at: tick()) { store in
                let route = try store.createRoute(named: "Passage", at: t)
                try store.addWaypoint(to: route.id, latitude: 10, longitude: -30, date: t)
                try store.addWaypoint(to: route.id, latitude: 10, longitude: -29.99, date: t)
                return try XCTUnwrap(store.route(route.id))
            }
            try settle([a, b, c, d], now: tick().timeIntervalSince1970)
            let w1 = SyncRecordID(.waypoint, route.waypointIDs[0])

            // A removes W1; B, offline, renames the route later, still using W1.
            try a.repository.edit(at: tick()) { try $0.removeWaypoint(at: 0, from: route.id, date: t) }
            try b.repository.edit(at: tick()) { try $0.renameRoute(route.id, to: "Renamed", at: t) }
            // C gets the rename before the deletion: it keeps W1 for the route.
            let now = tick().timeIntervalSince1970
            try send(b, to: c, now: now)
            try send(a, to: c, now: now) { records in records.shuffled(using: &generator) }
            XCTAssertEqual(c.sync.state.ledger.entry(for: w1)?.isTombstone, false, "round \(round)")
            // D gets only A's edit, then deletes the route.
            try send(a, to: d, now: tick().timeIntervalSince1970)
            try d.repository.edit(at: tick()) { try $0.deleteRoute(route.id) }

            // Then everyone, in some order.
            let phones = [a, b, c, d].shuffled(using: &generator)
            for from in phones {
                for to in phones.shuffled(using: &generator) where to !== from {
                    try send(from, to: to, now: tick().timeIntervalSince1970) { $0.shuffled(using: &generator) }
                }
            }
            try settle([a, b, c, d], now: tick().timeIntervalSince1970)
            for phone in [a, b, c, d] {
                XCTAssertTrue(try phone.repository.current().routes.isEmpty, "round \(round), \(phone.name)")
                XCTAssertTrue(try phone.repository.current().waypoints.isEmpty, "round \(round), \(phone.name)")
                XCTAssertEqual(phone.sync.state.ledger.entry(for: w1)?.isTombstone, true, "round \(round)")
            }
        }
    }

    /// A collected waypoint whose route comes back (an edit on a phone that never saw the
    /// deletion) comes back with it, the same everywhere, in many delivery orders.
    func testACollectedWaypointComesBackWithItsRouteEverywhere() throws {
        var generator = SeededGenerator(seed: 1386)
        for round in 0..<12 {
            let (a, b, c, d) = (phone("A"), phone("B"), phone("C"), phone("D"))
            var t = day
            func tick() -> Date {
                t = t.addingTimeInterval(10)
                return t
            }
            let route = try a.repository.edit(at: tick()) { store in
                let route = try store.createRoute(named: "Passage", at: t)
                try store.addWaypoint(to: route.id, latitude: 10, longitude: -30, date: t)
                try store.addWaypoint(to: route.id, latitude: 10, longitude: -29.99, date: t)
                return try XCTUnwrap(store.route(route.id))
            }
            try settle([a, b, c, d], now: tick().timeIntervalSince1970)
            // As above, C keeps W1 for B's rename over A's removal of it.
            try a.repository.edit(at: tick()) { try $0.removeWaypoint(at: 0, from: route.id, date: t) }
            try b.repository.edit(at: tick()) { try $0.renameRoute(route.id, to: "Renamed", at: t) }
            var now = tick().timeIntervalSince1970
            try send(b, to: c, now: now)
            try send(a, to: c, now: now)
            // D, with A's version, deletes the route; C collects W1 on hearing of it.
            try send(a, to: d, now: tick().timeIntervalSince1970)
            try d.repository.edit(at: tick()) { try $0.deleteRoute(route.id) }
            try send(d, to: c, now: tick().timeIntervalSince1970)
            let w1 = SyncRecordID(.waypoint, route.waypointIDs[0])
            XCTAssertEqual(c.sync.state.ledger.entry(for: w1)?.stamp.isCollected, true)
            // B, still offline, moves the other waypoint: the route comes back, with W1.
            try b.repository.edit(at: tick()) {
                try $0.moveWaypoint(route.waypointIDs[1], in: route.id, latitude: 10.5, longitude: -29.99, date: t)
            }

            let phones = [a, b, c, d].shuffled(using: &generator)
            now = tick().timeIntervalSince1970
            for from in phones {
                for to in phones.shuffled(using: &generator) where to !== from {
                    try send(from, to: to, now: now) { $0.shuffled(using: &generator) }
                }
            }
            try settle([a, b, c, d], now: tick().timeIntervalSince1970)
            for phone in [a, b, c, d] {
                let kept = try phone.repository.current().route(route.id)
                XCTAssertEqual(kept?.waypointIDs, route.waypointIDs, "round \(round)")
                XCTAssertEqual(try phone.repository.current().waypoints.count, 2, "round \(round), \(phone.name)")
            }
        }
    }

    // MARK: Local edits

    func testAnEditRecordsEveryRecordItChangedWithOneStamp() throws {
        let sync = syncState()
        let repository = repository(sync: sync)
        let route = try repository.edit(at: day) { store in
            let route = try store.createRoute(named: "Passage", at: day)
            try store.addWaypoint(to: route.id, latitude: 10, longitude: -30, date: day)
            try store.addWaypoint(to: route.id, latitude: 10, longitude: -29.99, date: day)
            return try XCTUnwrap(store.route(route.id))
        }
        let ids = [SyncRecordID(.route, route.id)] + route.waypointIDs.map { SyncRecordID(.waypoint, $0) }
        var state = sync.state
        XCTAssertEqual(Set(ids.compactMap { state.ledger.entry(for: $0)?.stamp }).count, 1, "one stamp")
        XCTAssertEqual(state.pending, Set(ids))

        try repository.edit(at: day.addingTimeInterval(10)) {
            try $0.removeWaypoint(at: 0, from: route.id, date: day.addingTimeInterval(10))
        }
        state = sync.state
        let removed = SyncRecordID(.waypoint, route.waypointIDs[0])
        XCTAssertEqual(state.ledger.entry(for: removed)?.isTombstone, true)
        XCTAssertEqual(state.ledger.entry(for: removed)?.stamp, state.ledger.entry(for: ids[0])?.stamp)
        XCTAssertNotEqual(state.ledger.entry(for: ids[2])?.stamp, state.ledger.entry(for: ids[0])?.stamp, "unchanged")

        // A library that never syncs records nothing.
        let quiet = self.repository()
        try quiet.edit(at: day) { _ = try $0.createRoute(named: "Unsynced", at: day) }
        XCTAssertEqual(sync.state.ledger.entries.count, 3)
    }

    /// An edit of a route that still uses a waypoint the ledger holds deleted (kept for an
    /// older version of the route) comes after the deletion: the waypoint is recorded again.
    func testAnEditOfARouteKeepingADeletedWaypointBringsItBack() throws {
        let sync = syncState()
        let repository = repository(sync: sync)
        var ledger = sync.state.ledger
        let w1 = point("One", -30)
        let route = Route(name: "Passage", waypointIDs: [w1.id], created: day)
        try merge(routeRecord(route, [w1], at: 10), into: repository, ledger: &ledger)
        try merge(deletion(.init(.waypoint, w1.id), at: 20), into: repository, ledger: &ledger)
        sync.update { $0.ledger = ledger }

        try repository.edit(at: day) { try $0.renameRoute(route.id, to: "Renamed", at: day) }
        let state = sync.state
        let entry = try XCTUnwrap(state.ledger.entry(for: .init(.waypoint, w1.id)))
        XCTAssertFalse(entry.isTombstone)
        XCTAssertEqual(entry.stamp, state.ledger.entry(for: .init(.route, route.id))?.stamp)
        XCTAssertTrue(state.pending.contains(.init(.waypoint, w1.id)))
    }

    /// #386: the library is written down before an edit writes and cleared with its
    /// record; an edit the app stopped in between is recorded by the next edit, with its
    /// own stamp.
    func testAnEditCutShortBeforeItsRecordIsRecordedByTheNextOne() throws {
        let sync = syncState()
        let repository = repository(sync: sync)
        let route = try repository.edit(at: day) { store in
            let route = try store.createRoute(named: "Passage", at: day)
            try store.addWaypoint(to: route.id, latitude: 10, longitude: -30, date: day)
            return try XCTUnwrap(store.route(route.id))
        }
        XCTAssertNil(sync.state.routeEdit, "cleared with the record")
        let created = try XCTUnwrap(sync.state.ledger.entry(for: .init(.route, route.id))).stamp

        // The write of a rename happens; the record doesn't.
        try sync.beginRouteEdit(RouteLibrarySnapshot(try repository.current()), at: day.addingTimeInterval(10))
        var written = try RouteStore(root: repository.root)
        try written.renameRoute(route.id, to: "Renamed", at: day.addingTimeInterval(10))
        let relaunched = RouteRepository(root: repository.root, sync: sync)
        sync.update { $0.pending = [] }

        // The next edit (of another route) records it first.
        try relaunched.edit(at: day.addingTimeInterval(20)) { _ = try $0.createRoute(named: "Other", at: day) }
        let state = sync.state
        XCTAssertNil(state.routeEdit)
        let renamed = try XCTUnwrap(state.ledger.entry(for: .init(.route, route.id))).stamp
        XCTAssertGreaterThan(renamed, created)
        XCTAssertTrue(state.pending.contains(.init(.route, route.id)))
        XCTAssertEqual(state.pending.count, 2, "the rename, and the new route with its own stamp")
        XCTAssertFalse(state.pending.contains(.init(.waypoint, route.waypointIDs[0])), "unchanged")

        // An edit that throws writes nothing and leaves nothing written down.
        XCTAssertThrowsError(try relaunched.edit(at: day) { try $0.renameRoute(UUID(), to: "None", at: day) })
        XCTAssertNil(sync.state.routeEdit)
        XCTAssertFalse(relaunched.recoverInterruptedEdit())
    }

    /// #386: an incoming route deletion written to the library before the app stopped, and
    /// not to the ledger, removed a waypoint it collected. Sent again, the deletion finds
    /// nothing to remove; the collection written down before the library is committed at the
    /// next start. A waypoint is never collected for being missing alone.
    func testAWaypointAnIncomingDeletionRemovedBeforeACrashIsCollectedAfterIt() throws {
        let sync = syncState()
        let repository = repository(sync: sync)
        var ledger = sync.state.ledger
        let (w1, w2, kept) = (point("One", -30), point("Two", -29.99), point("Kept", -29.98))
        let route = Route(name: "Passage", waypointIDs: [w1.id, w2.id], created: day)
        let other = Route(name: "Other", waypointIDs: [kept.id], created: day)
        try merge(routeRecord(route, [w1, w2], at: 10), into: repository, ledger: &ledger)
        try merge(routeRecord(other, [kept], at: 10), into: repository, ledger: &ledger)
        for waypoint in [w1, kept] { try merge(waypointRecord(waypoint, at: 25), into: repository, ledger: &ledger) }
        sync.update { $0.ledger = ledger }

        // The deletion is written; the app stops before the ledger is.
        let deleted = deletion(.init(.route, route.id), at: 30)
        XCTAssertEqual(ledger.decide(incoming: deleted.stamp, for: deleted.id, now: 0), .apply)
        let id = SyncRecordID(.waypoint, w1.id)
        let collected = SyncStamp.collecting(stamp(25))
        XCTAssertEqual(
            try repository.lock.withLock { try repository.apply(deleted, ledger: ledger) },
            .applied(.deleted, collected: [id: collected]))
        XCTAssertEqual(sync.state.collecting, [id: collected], "written down before the library")
        // Relaunched: the state as saved, not as the app held it.
        let reopened = SyncStateStore(directory: sync.directory)
        let relaunched = RouteRepository(root: repository.root, sync: reopened)
        XCTAssertEqual(
            try relaunched.lock.withLock { try relaunched.apply(deleted, ledger: reopened.state.ledger) },
            .applied(.none), "nothing left to remove")

        XCTAssertTrue(relaunched.lock.withLock { relaunched.recoverCollections() })
        let state = reopened.state
        XCTAssertEqual(state.ledger.entry(for: id), .init(stamp: collected, isTombstone: true))
        XCTAssertEqual(state.pending, [id])
        XCTAssertTrue(state.collecting.isEmpty)
        XCTAssertEqual(state.ledger.entry(for: .init(.waypoint, kept.id))?.isTombstone, false, "still in the library")
        XCTAssertNil(state.ledger.entry(for: .init(.waypoint, w2.id)), "never had its own record")
        XCTAssertFalse(relaunched.lock.withLock { relaunched.recoverCollections() }, "once")

        // A library that is missing altogether collects nothing: the kept waypoint is still
        // live in the ledger, and nothing was written down for it.
        try FileManager.default.removeItem(at: repository.root.appendingPathComponent("routes.json"))
        let emptied = RouteRepository(root: repository.root, sync: reopened)
        XCTAssertTrue(try emptied.current().waypoints.isEmpty)
        XCTAssertFalse(emptied.lock.withLock { emptied.recoverCollections() })
        XCTAssertEqual(reopened.state.ledger.entry(for: .init(.waypoint, kept.id))?.isTombstone, false)
    }

    /// #386: a collection written down for a version that never wrote the library (the app
    /// stopped first) is only forgotten.
    func testACollectionWrittenDownForAVersionThatNeverWroteIsForgotten() throws {
        let sync = syncState()
        let repository = repository(sync: sync)
        var ledger = sync.state.ledger
        let w1 = point("One", -30)
        let route = Route(name: "Passage", waypointIDs: [w1.id], created: day)
        try merge(routeRecord(route, [w1], at: 10), into: repository, ledger: &ledger)
        try merge(waypointRecord(w1, at: 25), into: repository, ledger: &ledger)
        sync.update { $0.ledger = ledger }
        let id = SyncRecordID(.waypoint, w1.id)
        try sync.beginCollecting([id: SyncStamp.collecting(stamp(25))])

        XCTAssertFalse(repository.lock.withLock { repository.recoverCollections() })
        XCTAssertTrue(sync.state.collecting.isEmpty)
        XCTAssertEqual(sync.state.ledger.entry(for: id), .init(stamp: stamp(25), isTombstone: false))
        XCTAssertEqual(try repository.current().waypoints, [w1])

        // Nor with no library file at all, though the waypoint is missing from the empty
        // library it opens as.
        try sync.beginCollecting([id: SyncStamp.collecting(stamp(25))])
        try FileManager.default.removeItem(at: repository.root.appendingPathComponent(RouteStore.fileName))
        let emptied = RouteRepository(root: repository.root, sync: SyncStateStore(directory: sync.directory))
        XCTAssertTrue(try emptied.current().waypoints.isEmpty)
        XCTAssertFalse(emptied.lock.withLock { emptied.recoverCollections() })
        let state = SyncStateStore(directory: sync.directory).state
        XCTAssertTrue(state.collecting.isEmpty)
        XCTAssertEqual(state.ledger.entry(for: id), .init(stamp: stamp(25), isTombstone: false))
    }

    /// #386: an edit is only made once the library before it is written down; when the sync
    /// state can't be saved, neither a route edit nor a session note goes ahead.
    func testAnEditThatCannotBeWrittenDownIsNotMade() throws {
        let sync = syncState()
        let repository = repository(sync: sync)
        try repository.edit(at: day) { _ = try $0.createRoute(named: "Passage", at: day) }
        let saved = try Data(contentsOf: sync.directory.appendingPathComponent("state.json"))
        let manager = FileManager.default
        try manager.setAttributes([.posixPermissions: 0o555], ofItemAtPath: sync.directory.path)
        defer { try? manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: sync.directory.path) }

        XCTAssertThrowsError(try repository.edit(at: day) { _ = try $0.createRoute(named: "Other", at: day) }) {
            XCTAssertTrue($0 is SyncStateStore.JournalUnsaved)
        }
        XCTAssertEqual(try repository.current().routes.map(\.name), ["Passage"], "not made")
        XCTAssertEqual(try RouteStore(root: repository.root).routes.map(\.name), ["Passage"])
        XCTAssertNil(sync.state.routeEdit)
        let details = SyncRecordID(.sessionDetails, UUID())
        XCTAssertThrowsError(try sync.intend(details, at: day, bodyBefore: Data()))
        XCTAssertTrue(sync.state.intents.isEmpty)
        XCTAssertEqual(try Data(contentsOf: sync.directory.appendingPathComponent("state.json")), saved)
    }

    /// #386: notes this version can't read (a field of another shape) are dropped; the
    /// state, with its device ID and ledger, is kept.
    func testUnreadableNotesDoNotSetTheSyncStateAside() throws {
        let sync = syncState()
        let device = sync.state.ledger.device
        let url = sync.directory.appendingPathComponent("state.json")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        json["intents"] = ["session.details"]
        json["routeEdit"] = ["before": 1]
        json["collecting"] = 2
        try JSONSerialization.data(withJSONObject: json).write(to: url)

        let reopened = SyncStateStore(directory: sync.directory)
        XCTAssertEqual(reopened.state.ledger.device, device)
        XCTAssertTrue(reopened.state.intents.isEmpty)
        XCTAssertNil(reopened.state.routeEdit)
        XCTAssertTrue(reopened.state.collecting.isEmpty)
        let aside = try FileManager.default.contentsOfDirectory(atPath: sync.directory.path)
        XCTAssertFalse(aside.contains { $0.hasPrefix("state-unreadable") })
    }

    func testScanningStampsRoutesTheLedgerDoesNotKnowWithTheirWaypoints() throws {
        let repository = repository()
        var ledger = SyncLedger(device: "here")
        let (w1, w2) = (point("One", -30), point("Two", -29.99))
        let synced = Route(name: "Synced", waypointIDs: [w1.id], created: day)
        try merge(routeRecord(synced, [w1], at: 10), into: repository, ledger: &ledger)
        let local = try repository.edit(at: day) { store in
            let route = try store.createRoute(named: "Local", at: day)
            try store.addWaypoint(to: route.id, latitude: w2.latitude, longitude: w2.longitude, date: day)
            return try XCTUnwrap(store.route(route.id))
        }
        let changes = RouteRepository.unstamped(in: try repository.current(), ledger: ledger)
        XCTAssertEqual(
            changes, [.init(.route, local.id): false, .init(.waypoint, local.waypointIDs[0]): false],
            "the synced route's waypoint waits for its own record")
    }
}

/// A small deterministic generator, so a failing delivery order can be replayed.
struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
