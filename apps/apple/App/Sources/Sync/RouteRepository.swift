import Foundation
import SyncKit
import WaterKit

/// The route library (docs/formats.md, "Route library (iPhone)") as the planner and device
/// sync share it: one `RouteStore`, read and changed only under `lock`, so a version from
/// another device and an edit here never land between a write and its ledger entry. Local
/// edits go through `edit`, which records what they changed in the sync ledger with one
/// stamp; sync reads and writes through `body(for:)` and `apply(_:ledger:)`
/// (docs/formats.md, "Route and waypoint records"). Not for navigation.
final class RouteRepository: @unchecked Sendable {
    let root: URL
    let lock: NSLock
    /// Where local edits are recorded; nil when this library never syncs (demo and test
    /// launches).
    private let sync: SyncStateStore?
    /// Called after an edit was recorded in the ledger, outside the lock.
    private let recorded: @Sendable () -> Void
    private var opened: RouteStore?

    init(
        root: URL, lock: NSLock = NSLock(), sync: SyncStateStore?, recorded: @escaping @Sendable () -> Void = {}
    ) {
        self.root = root
        self.lock = lock
        self.sync = sync
        self.recorded = recorded
    }

    /// The app's library, in Application Support (a UI test's own library in Debug, which
    /// never syncs).
    @MainActor static let app: RouteRepository = {
        var root = URL.applicationSupportDirectory.appending(path: "Routes", directoryHint: .isDirectory)
        var testLibrary = false
        #if MADEGOOD_VOYAGES && DEBUG
            if let testRoot = VoyageRecorder.testLibraryRoot() {
                root = testRoot.appending(path: "Routes", directoryHint: .isDirectory)
                testLibrary = true
            }
        #endif
        let syncs = !testLibrary && SyncModel.syncs(arguments: ProcessInfo.processInfo.arguments)
        return RouteRepository(
            root: root, sync: syncs ? .app : nil, recorded: { SyncModel.recordedLocalChange() })
    }()

    /// The library as it is now, opening it the first time. Throws when it can't be read.
    func current() throws -> RouteStore {
        try lock.withLock { try storeLocked() }
    }

    /// Opens the library (creating its folder, left out of backups) once. Call under `lock`.
    private func storeLocked() throws -> RouteStore {
        if let opened { return opened }
        let store = try RouteStore(root: root)
        var url = root
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try url.setResourceValues(attributes)
        opened = store
        return store
    }

    // MARK: Editing here

    /// Runs an edit made on this device, then records every route and waypoint it changed,
    /// added or removed in the sync ledger with one stamp (so concurrent edits win or lose
    /// as a whole), if sync was ever set up here. A waypoint the ledger holds deleted that an
    /// edited route still uses is recorded again too: the edit came after the deletion.
    /// What the edit saved is kept and recorded even when it throws afterwards.
    ///
    /// The library as it was is written down in the sync state before the edit writes, and
    /// cleared when its changes are recorded (#386): an edit cut short between the two (a
    /// crash) is recorded by the next edit or scan (`recoverInterruptedEdit`). When it can't
    /// be written down, the edit isn't made (`SyncStateStore.JournalUnsaved`).
    func edit<T>(at date: Date = .now, _ body: (inout RouteStore) throws -> T) throws -> T {
        let (result, didRecord): (Result<T, any Error>, Bool) = try lock.withLock {
            let before = try storeLocked()
            let recovered = recoverInterruptedEdit()
            let snapshot = RouteLibrarySnapshot(before)
            do {
                try sync?.beginRouteEdit(snapshot, at: date)
            } catch {
                return (.failure(error), recovered)
            }
            var store = before
            let result = Result { try body(&store) }
            opened = store
            let didRecord =
                sync?.recordRouteEdit(now: date) { ledger, _ in
                    Self.changes(from: snapshot, to: RouteLibrarySnapshot(store), ledger: ledger)
                } ?? false
            return (result, didRecord || recovered)
        }
        if didRecord { recorded() }
        return try result.get()
    }

    /// Records an edit whose write happened but whose record didn't (the app stopped
    /// between them): what changed since the library written down before it, at the time
    /// it was made. Returns whether it recorded any. Call under `lock`.
    @discardableResult
    func recoverInterruptedEdit() -> Bool {
        guard let sync, sync.exists, sync.state.routeEdit != nil, let store = try? storeLocked() else {
            return false
        }
        let current = RouteLibrarySnapshot(store)
        return sync.recordRouteEdit(now: nil) { ledger, before in
            before.map { Self.changes(from: $0, to: current, ledger: ledger) } ?? [:]
        }
    }

    /// Commits collected deletions an incoming version wrote down before writing the
    /// library (`SyncLocalState.collecting`), when the app stopped before the ledger
    /// committed them (#386): sent again, that version finds nothing left to collect. Each
    /// whose waypoint is gone is committed and sent as `apply`'s caller would have; one
    /// still here was never written, and is only forgotten. With no library file at all
    /// (it opens empty), nothing says the version was written: all are forgotten. Returns
    /// whether it committed any. Call under `lock`.
    @discardableResult
    func recoverCollections(now: Date = .now) -> Bool {
        guard let sync, sync.exists, !sync.state.collecting.isEmpty, let store = try? storeLocked() else {
            return false
        }
        let saved = FileManager.default.fileExists(atPath: root.appendingPathComponent(RouteStore.fileName).path)
        let here = Set(store.waypoints.map(\.id))
        return sync.update { state in
            var committed = false
            for (id, stamp) in state.collecting {
                state.collecting[id] = nil
                guard saved, let waypoint = id.entity, !here.contains(waypoint) else { continue }
                state.ledger.commit(stamp, isTombstone: true, for: id, now: now.timeIntervalSince1970)
                guard state.ledger.entry(for: id)?.stamp == stamp else { continue }
                state.pending.insert(id)
                committed = true
            }
            return committed
        }
    }

    /// The records an edit from `before` to `after` changed: true for a deletion.
    static func changes(
        from before: RouteLibrarySnapshot, to after: RouteLibrarySnapshot, ledger: SyncLedger
    ) -> [SyncRecordID: Bool] {
        var changes: [SyncRecordID: Bool] = [:]
        func diff<Item: Identifiable & Equatable>(_ old: [Item], _ new: [Item], _ kind: SyncRecordID.Kind)
        where Item.ID == UUID {
            let oldByID = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let newByID = Dictionary(new.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for id in oldByID.keys where newByID[id] == nil { changes[SyncRecordID(kind, id)] = true }
            for (id, item) in newByID where oldByID[id] != item { changes[SyncRecordID(kind, id)] = false }
        }
        diff(before.routes, after.routes, .route)
        diff(before.waypoints, after.waypoints, .waypoint)
        for route in after.routes where changes[SyncRecordID(.route, route.id)] == false {
            for waypoint in route.waypointIDs
            where ledger.entry(for: SyncRecordID(.waypoint, waypoint))?.isTombstone == true {
                changes[SyncRecordID(.waypoint, waypoint)] = false
            }
        }
        return changes
    }

    // MARK: Device sync

    /// Routes the ledger doesn't know (made before sync was set up here), with the waypoints
    /// they use that it doesn't know or holds deleted, to stamp as this device's. Waypoints
    /// of routes it knows are left alone: one that came with its route waits for its own
    /// record. So are records in `waiting`, whose version from another device is still to be
    /// written (or was, just before a crash).
    static func unstamped(
        in store: RouteStore, ledger: SyncLedger, waiting: Set<SyncRecordID> = []
    ) -> [SyncRecordID: Bool] {
        var changes: [SyncRecordID: Bool] = [:]
        for route in store.routes {
            let routeID = SyncRecordID(.route, route.id)
            guard ledger.entry(for: routeID) == nil, !waiting.contains(routeID) else { continue }
            changes[routeID] = false
            for waypoint in route.waypointIDs {
                let id = SyncRecordID(.waypoint, waypoint)
                if waiting.contains(id) { continue }
                if ledger.entry(for: id).map(\.isTombstone) ?? true { changes[id] = false }
            }
        }
        return changes
    }

    /// The library for stamping what the ledger doesn't know (`unstamped`); nil when it
    /// can't be read. Call under `lock`.
    func storeForScan() -> RouteStore? {
        try? storeLocked()
    }

    /// The content of a route or waypoint record, or nil when this device doesn't hold it.
    /// Throws when the library can't be read now. Call under `lock`.
    func body(for id: SyncRecordID) throws -> Data? {
        guard let entity = id.entity else { return nil }
        let store = try storeLocked()
        switch id.kind {
        case .route:
            guard let route = store.route(entity) else { return nil }
            return try RouteRecordBodies.encode(route, waypoints: store.waypoints)
        case .waypoint:
            guard let waypoint = store.waypoints.first(where: { $0.id == entity }) else { return nil }
            return try RouteRecordBodies.encode(waypoint)
        default:
            return nil
        }
    }

    /// Writes a version from another device, decided newer by `ledger`, which holds every
    /// other record's newest version here (docs/formats.md, "Route and waypoint records"):
    ///
    /// - A route replaces this device's copy. A waypoint it uses that isn't here is added
    ///   from its body. A waypoint it uses that the ledger holds deleted is recorded again
    ///   (`restamp`) when the route is newer than the deletion: the edit came after it. When
    ///   the deletion is newer, the route is about to be replaced by the version of the edit
    ///   that deleted it, so the waypoint is only kept meanwhile.
    /// - A waypoint replaces this device's copy, used by a route or not (yet).
    /// - A deleted route goes. A waypoint the ledger holds deleted goes once no route uses
    ///   it.
    /// - A deleted waypoint goes when no route uses it. A route here newer than the deletion
    ///   that still uses it keeps it (`superseded`). An older one keeps it until the version
    ///   that dropped it arrives.
    /// - A route version or deletion that leaves a waypoint the route used unused, where the
    ///   ledger holds that waypoint live (a device brought it back for a route since
    ///   changed or deleted), removes it with a collected deletion (`collected`): its stamp
    ///   is derived from the waypoint's own (`SyncStamp.collecting`), so every device that
    ///   collects the same version writes the same record, whatever order versions arrive in.
    /// - A collected deletion never outlasts a route that uses the waypoint: a route here, or
    ///   one that arrives, brings it back as a change made here (`superseded`, `restamp`),
    ///   as for a route newer than a deletion. Collecting only follows from what this device
    ///   holds; a route on its way to it is not an error to be held against.
    ///
    /// Call under `lock`.
    func apply(_ record: SyncRecord, ledger: SyncLedger) throws -> SessionSyncStorage.Outcome {
        guard let entity = record.id.entity else { return .skipped }
        var store = try storeLocked()
        var routes = store.routes
        var waypoints = store.waypoints
        var restamp: [SyncRecordID: Bool] = [:]
        let change: SessionSyncStorage.Outcome.Change
        switch (record.id.kind, record.body) {
        case (.route, .data(let data)):
            guard let incoming = try? RouteRecordBodies.decodeRoute(data, id: entity) else { return .skipped }
            var here = Set(waypoints.map(\.id))
            for waypoint in incoming.waypoints {
                if here.insert(waypoint.id).inserted { waypoints.append(waypoint) }
                let id = SyncRecordID(.waypoint, waypoint.id)
                if let entry = ledger.entry(for: id), entry.isTombstone,
                    entry.stamp < record.stamp || entry.stamp.isCollected
                {
                    restamp[id] = false
                }
            }
            if let index = routes.firstIndex(where: { $0.id == entity }) {
                routes[index] = incoming.route
                change = .edited
            } else {
                // Newest first, as the library keeps them.
                let index = routes.firstIndex { $0.created < incoming.route.created } ?? routes.endIndex
                routes.insert(incoming.route, at: index)
                change = .added
            }
        case (.route, .tombstone):
            guard routes.contains(where: { $0.id == entity }) else { return .applied(.none) }
            routes.removeAll { $0.id == entity }
            change = .deleted
        case (.waypoint, .data(let data)):
            guard let incoming = try? RouteRecordBodies.decodeWaypoint(data, id: entity) else { return .skipped }
            if let index = waypoints.firstIndex(where: { $0.id == entity }) {
                waypoints[index] = incoming
            } else {
                waypoints.append(incoming)
            }
            change = .edited
        case (.waypoint, .tombstone):
            let users = routes.filter { $0.waypointIDs.contains(entity) }
            // A collected deletion was made for a waypoint no route used: any route that uses
            // it here proves it is still wanted.
            if record.stamp.isCollected, !users.isEmpty { return .superseded }
            if users.contains(where: { route in
                // A route the ledger doesn't know is this device's own, newer than anything.
                ledger.entry(for: SyncRecordID(.route, route.id)).map { $0.stamp > record.stamp } ?? true
            }) {
                return .superseded
            }
            guard users.isEmpty else { return .applied(.none) }
            guard waypoints.contains(where: { $0.id == entity }) else { return .applied(.none) }
            waypoints.removeAll { $0.id == entity }
            change = .deleted
        default:
            return .skipped
        }
        let used = Set(routes.flatMap(\.waypointIDs))
        // The waypoints the changed route used before this version, for collecting.
        let usedBefore =
            record.id.kind == .route
            ? Set(store.routes.filter { $0.id == entity }.flatMap(\.waypointIDs)) : []
        var collected: [SyncRecordID: SyncStamp] = [:]
        waypoints.removeAll { waypoint in
            guard !used.contains(waypoint.id) else { return false }
            let id = SyncRecordID(.waypoint, waypoint.id)
            // The incoming waypoint itself, used by no route yet: it is what is written.
            if id == record.id { return false }
            guard let entry = ledger.entry(for: id) else { return false }
            // Kept only for a route that no longer uses it, and deleted in the ledger.
            if entry.isTombstone { return true }
            // Live, and left unused by this version of the route that used it: collected.
            guard usedBefore.contains(waypoint.id) else { return false }
            collected[id] = SyncStamp.collecting(entry.stamp)
            return true
        }
        // Written down first, so a crash before the ledger commits them still collects them.
        try sync?.beginCollecting(collected)
        do {
            try store.replace(routes: routes, waypoints: waypoints)
        } catch RouteStore.StoreError.unreadable {
            // A version that can't be part of a valid library here (a waypoint over the
            // limit, say): not written.
            sync?.abandonCollecting(collected.keys)
            return .skipped
        }
        opened = store
        return .applied(change, restamp: restamp, collected: collected)
    }
}

/// The route library's content, as written down before a local edit (#386,
/// `RouteEditIntent.before`).
struct RouteLibrarySnapshot: Codable, Sendable, Equatable {
    var routes: [Route]
    var waypoints: [Waypoint]

    init(_ store: RouteStore) {
        routes = store.routes
        waypoints = store.waypoints
    }
}

/// The bodies of `route` and `waypoint` records (docs/formats.md, "Route and waypoint
/// records"): JSON with sorted keys and a version. A route carries the waypoints it uses, so
/// it can be written before their own records arrive.
enum RouteRecordBodies {
    enum Error: Swift.Error { case unsupportedVersion, invalid }

    private struct Point: Codable {
        var version: Int?
        var id: String?
        var name: String
        var latitude: Double
        var longitude: Double
        var arrivalRadius: Double
    }

    private struct RouteBody: Codable {
        var version: Int
        var name: String
        var created: Double
        var modified: Double
        var waypointIDs: [String]
        var waypoints: [Point]
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    private static func point(_ waypoint: Waypoint, withID: Bool) -> Point {
        Point(
            version: withID ? nil : 1, id: withID ? waypoint.id.uuidString.lowercased() : nil, name: waypoint.name,
            latitude: waypoint.latitude, longitude: waypoint.longitude, arrivalRadius: waypoint.arrivalRadius)
    }

    static func encode(_ waypoint: Waypoint) throws -> Data {
        try encoder.encode(point(waypoint, withID: false))
    }

    /// Throws when a waypoint the route uses isn't in `waypoints`.
    static func encode(_ route: Route, waypoints: [Waypoint]) throws -> Data {
        let byID = Dictionary(waypoints.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<UUID>()
        let used = try route.waypointIDs.compactMap { id -> Point? in
            guard let waypoint = byID[id] else { throw Error.invalid }
            return seen.insert(id).inserted ? point(waypoint, withID: true) : nil
        }
        return try encoder.encode(
            RouteBody(
                version: 1, name: route.name, created: route.created.timeIntervalSince1970,
                modified: route.modified.timeIntervalSince1970,
                waypointIDs: route.waypointIDs.map { $0.uuidString.lowercased() }, waypoints: used))
    }

    static func decodeWaypoint(_ data: Data, id: UUID) throws -> Waypoint {
        let point = try JSONDecoder().decode(Point.self, from: data)
        guard point.version == 1 else { throw Error.unsupportedVersion }
        return try waypoint(point, id: id)
    }

    /// The route and the waypoints it uses, each once.
    static func decodeRoute(_ data: Data, id: UUID) throws -> (route: Route, waypoints: [Waypoint]) {
        let body = try JSONDecoder().decode(RouteBody.self, from: data)
        guard body.version == 1 else { throw Error.unsupportedVersion }
        guard body.created.isFinite, body.modified.isFinite, body.waypointIDs.count <= RouteStore.maximumWaypoints
        else { throw Error.invalid }
        let order = try body.waypointIDs.map { text in
            guard let id = UUID(uuidString: text) else { throw Error.invalid }
            return id
        }
        let waypoints = try body.waypoints.map { point in
            guard let text = point.id, let id = UUID(uuidString: text) else { throw Error.invalid }
            return try waypoint(point, id: id)
        }
        // Exactly the waypoints the route uses, each once.
        guard Set(waypoints.map(\.id)).count == waypoints.count, Set(waypoints.map(\.id)) == Set(order) else {
            throw Error.invalid
        }
        let route = Route(
            id: id, name: Waypoint.cleanName(body.name), waypointIDs: order,
            created: Date(timeIntervalSince1970: body.created), modified: Date(timeIntervalSince1970: body.modified))
        return (route, waypoints)
    }

    private static func waypoint(_ point: Point, id: UUID) throws -> Waypoint {
        let waypoint = Waypoint(
            id: id, name: Waypoint.cleanName(point.name), latitude: point.latitude, longitude: point.longitude,
            arrivalRadius: Waypoint.clampedArrivalRadius(point.arrivalRadius))
        guard waypoint.isValid else { throw Error.invalid }
        return waypoint
    }
}
