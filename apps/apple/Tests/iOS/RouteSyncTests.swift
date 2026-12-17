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
        case .applied(_, let restamp):
            ledger.commit(record.stamp, isTombstone: record.isTombstone, for: record.id, now: 0)
            ledger.recordLocalChanges(restamp, now: 0)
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

    /// Review finding (#385): R uses W; A removes W (10), B renames R still using it (20),
    /// then A deletes R (30). A device that gets B's rename before W's deletion keeps W over
    /// the deletion; when R's deletion arrives, W goes too, as this device's own deletion,
    /// so no unused waypoint outlives the route anywhere.
    func testAWaypointKeptForARouteThatIsThenDeletedGoesWithIt() throws {
        let repository = repository()
        var ledger = SyncLedger(device: "here")
        let w = point("One", -30)
        let route = Route(name: "Passage", waypointIDs: [w.id], created: day)
        let id = SyncRecordID(.waypoint, w.id)
        try merge(routeRecord(route, [w], at: 5), into: repository, ledger: &ledger)
        try merge(waypointRecord(w, at: 5), into: repository, ledger: &ledger)

        var renamed = route
        renamed.name = "Renamed"
        try merge(routeRecord(renamed, [w], at: 20), into: repository, ledger: &ledger)
        XCTAssertEqual(try merge(deletion(id, at: 10), into: repository, ledger: &ledger), .superseded)
        XCTAssertEqual(ledger.entry(for: id)?.stamp.device, "here")

        XCTAssertEqual(
            try merge(deletion(.init(.route, route.id), at: 30), into: repository, ledger: &ledger),
            .applied(.deleted, restamp: [id: true]))
        XCTAssertTrue(try repository.current().routes.isEmpty)
        XCTAssertTrue(try repository.current().waypoints.isEmpty)
        let entry = try XCTUnwrap(ledger.entry(for: id))
        XCTAssertTrue(entry.isTombstone)
        XCTAssertGreaterThan(entry.stamp, stamp(30))

        // A waypoint another device stamped stays until its own deletion arrives.
        let other = point("Two", -29.99)
        let second = Route(name: "Second", waypointIDs: [other.id], created: day)
        try merge(routeRecord(second, [other], at: 40), into: repository, ledger: &ledger)
        try merge(waypointRecord(other, at: 40), into: repository, ledger: &ledger)
        XCTAssertEqual(
            try merge(deletion(.init(.route, second.id), at: 50), into: repository, ledger: &ledger),
            .applied(.deleted))
        XCTAssertEqual(try repository.current().waypoints, [other])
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
