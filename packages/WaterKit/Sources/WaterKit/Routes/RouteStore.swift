import Foundation

/// Device-local route library (docs/formats.md, "Route library (iPhone)"): every route and
/// waypoint in one `routes.json`, replaced atomically on every change. Waypoints are shared
/// between routes; an edit that leaves one unused removes it. Not for navigation.
public struct RouteStore {
    public enum StoreError: LocalizedError, Equatable {
        case unsupportedVersion
        /// The file does not hold a library this version can read.
        case unreadable
        case unknownRoute
        case unknownWaypoint
        case invalidPosition
        /// More than `maximumWaypoints` in one route.
        case tooManyWaypoints
        case emptyRoute

        public var errorDescription: String? {
            switch self {
            case .unsupportedVersion: "This version of MadeGood cannot open the route library."
            case .unreadable: "The route library could not be read."
            case .unknownRoute: "This route could not be found."
            case .unknownWaypoint: "This waypoint could not be found."
            case .invalidPosition: "That position is not on the map."
            case .tooManyWaypoints: "A route can have at most \(RouteStore.maximumWaypoints) waypoints."
            case .emptyRoute: "The file has no route or waypoints to import."
            }
        }
    }

    /// The most waypoints one route holds.
    public static let maximumWaypoints = 1_000
    public static let fileName = "routes.json"

    /// Version 1: routes and waypoints.
    struct Library: Codable, Equatable {
        var version = 1
        var routes: [Route] = []
        var waypoints: [Waypoint] = []

        static let supportedVersions = 1...1
    }

    private let root: URL
    private var library: Library

    /// Routes, newest first.
    public var routes: [Route] { library.routes }
    public var waypoints: [Waypoint] { library.waypoints }

    /// Opens the library in `root`, creating the folder; an absent file is an empty library.
    public init(root: URL) throws {
        self.root = root
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let data: Data
        do {
            data = try Data(contentsOf: root.appendingPathComponent(Self.fileName))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            library = Library()
            return
        }
        library = try Self.decode(data)
    }

    public func route(_ id: UUID) -> Route? { library.routes.first { $0.id == id } }

    /// The waypoints of route `id` in order; nil for an unknown route.
    public func waypoints(of id: UUID) -> [Waypoint]? {
        guard let route = route(id) else { return nil }
        return try? route.resolved(in: library.waypoints)
    }

    // MARK: Routes

    /// A new route with no waypoints, named `name` (cleaned) or "Route" plus a number.
    @discardableResult
    public mutating func createRoute(named name: String, at date: Date) throws -> Route {
        try add(Route(name: routeName(name), waypointIDs: [], created: date), waypoints: [])
    }

    public mutating func renameRoute(_ id: UUID, to name: String, at date: Date) throws {
        let name = routeName(name)
        try change(id, at: date) { route, _ in route.name = name }
    }

    /// Deletes the route, and every waypoint of it no other route uses.
    public mutating func deleteRoute(_ id: UUID) throws {
        guard route(id) != nil else { throw StoreError.unknownRoute }
        var next = library
        next.routes.removeAll { $0.id == id }
        Self.removeOrphaned(from: &next, before: library)
        try save(next)
    }

    public mutating func reverseRoute(_ id: UUID, at date: Date) throws {
        try change(id, at: date) { route, _ in route.waypointIDs.reverse() }
    }

    // MARK: Waypoints

    /// Adds a new waypoint at (`latitude`, `longitude`) to route `id`, at `index` in its order
    /// (the end if nil). Its name is the next free "WP" number.
    @discardableResult
    public mutating func addWaypoint(
        to id: UUID, latitude: Double, longitude: Double, at index: Int? = nil, date: Date
    ) throws -> Waypoint {
        var waypoint = Waypoint(name: "", latitude: latitude, longitude: Self.normalizedLongitude(longitude))
        guard waypoint.isValid else { throw StoreError.invalidPosition }
        try change(id, at: date) { route, library in
            guard route.waypointIDs.count < Self.maximumWaypoints else { throw StoreError.tooManyWaypoints }
            waypoint.name = Self.nextWaypointName(in: library)
            let position = min(max(index ?? route.waypointIDs.count, 0), route.waypointIDs.count)
            route.waypointIDs.insert(waypoint.id, at: position)
            library.waypoints.append(waypoint)
        }
        return waypoint
    }

    /// Adds a waypoint halfway along the great circle between the waypoints at `legIndex`
    /// and `legIndex + 1` of route `id`.
    @discardableResult
    public mutating func insertWaypoint(inLeg legIndex: Int, of id: UUID, date: Date) throws -> Waypoint {
        guard let points = waypoints(of: id) else { throw StoreError.unknownRoute }
        guard points.indices.contains(legIndex), points.indices.contains(legIndex + 1) else {
            throw StoreError.unknownWaypoint
        }
        let middle = Self.midpoint(points[legIndex], points[legIndex + 1])
        return try addWaypoint(
            to: id, latitude: middle.latitude, longitude: middle.longitude, at: legIndex + 1, date: date)
    }

    /// Moves waypoint `waypointID` (in every route that uses it), touching route `id`.
    public mutating func moveWaypoint(
        _ waypointID: UUID, in id: UUID, latitude: Double, longitude: Double, date: Date
    ) throws {
        try change(id, at: date) { route, library in
            guard route.waypointIDs.contains(waypointID),
                let index = library.waypoints.firstIndex(where: { $0.id == waypointID })
            else { throw StoreError.unknownWaypoint }
            var waypoint = library.waypoints[index]
            waypoint.latitude = latitude
            waypoint.longitude = Self.normalizedLongitude(longitude)
            guard waypoint.isValid else { throw StoreError.invalidPosition }
            library.waypoints[index] = waypoint
        }
    }

    /// Renames waypoint `waypointID` and sets its arrival radius (clamped), touching route `id`.
    public mutating func updateWaypoint(
        _ waypointID: UUID, in id: UUID, name: String, arrivalRadius: Double, date: Date
    ) throws {
        try change(id, at: date) { route, library in
            guard route.waypointIDs.contains(waypointID),
                let index = library.waypoints.firstIndex(where: { $0.id == waypointID })
            else { throw StoreError.unknownWaypoint }
            library.waypoints[index].name = Waypoint.cleanName(name)
            library.waypoints[index].arrivalRadius = Waypoint.clampedArrivalRadius(arrivalRadius)
        }
    }

    /// Removes the waypoint at `index` from route `id`'s order; the waypoint itself goes once
    /// no route uses it.
    public mutating func removeWaypoint(at index: Int, from id: UUID, date: Date) throws {
        try change(id, at: date) { route, library in
            guard route.waypointIDs.indices.contains(index) else { throw StoreError.unknownWaypoint }
            route.waypointIDs.remove(at: index)
        }
    }

    // MARK: Device sync

    /// Replaces every route and waypoint (device sync writes what it received this way),
    /// checked as a version 1 file is when read; nothing changes if the check or the save
    /// fails. Unlike an edit, it removes no waypoint: one no route uses may be waiting for
    /// its route, or for its own deletion.
    public mutating func replace(routes: [Route], waypoints: [Waypoint]) throws {
        var next = library
        next.routes = routes
        next.waypoints = waypoints
        guard Self.isValid(next) else { throw StoreError.unreadable }
        try save(next)
    }

    // MARK: GPX

    /// Adds the routes in a GPX file, each with new waypoints (new IDs, so the same file can be
    /// imported twice). A file with waypoints but no routes becomes one route through its
    /// waypoints in file order; a file with routes keeps only their points, since the library
    /// holds no waypoint outside a route. Unnamed routes are named after `fallbackName` (the
    /// file's name), unnamed waypoints by number.
    @discardableResult
    public mutating func importGPX(_ gpx: GPXRoutes, fallbackName: String, at date: Date) throws -> [Route] {
        var imported = gpx.routes
        if imported.isEmpty, !gpx.waypoints.isEmpty {
            imported = [GPXRoutes.ImportedRoute(name: "", waypoints: gpx.waypoints)]
        }
        guard !imported.isEmpty else { throw StoreError.emptyRoute }
        guard imported.allSatisfy({ $0.waypoints.count <= Self.maximumWaypoints }) else {
            throw StoreError.tooManyWaypoints
        }
        var next = library
        var routes: [Route] = []
        for (number, item) in imported.enumerated() {
            let base = Waypoint.cleanName(item.name).isEmpty ? Waypoint.cleanName(fallbackName) : item.name
            let name = imported.count > 1 && item.name.isEmpty ? "\(base) \(number + 1)" : base
            let points = try item.waypoints.enumerated().map { index, point in
                let name = Waypoint.cleanName(point.name)
                let waypoint = Waypoint(
                    name: name.isEmpty ? "WP\(index + 1)" : name, latitude: point.latitude,
                    longitude: Self.normalizedLongitude(point.longitude),
                    arrivalRadius: Waypoint.clampedArrivalRadius(point.arrivalRadius))
                guard waypoint.isValid else { throw StoreError.invalidPosition }
                return waypoint
            }
            let route = Route(name: Self.routeName(name, in: next), waypointIDs: points.map(\.id), created: date)
            next.routes.insert(route, at: 0)
            next.waypoints += points
            routes.append(route)
        }
        try save(next)
        return routes
    }

    /// Route `id` as a GPX 1.1 document.
    public func gpx(for id: UUID) throws -> Data {
        guard let route = route(id) else { throw StoreError.unknownRoute }
        do {
            return try GPXRouteWriter.data(for: route, waypoints: library.waypoints)
        } catch {
            throw StoreError.unknownWaypoint
        }
    }

    // MARK: Private

    private mutating func add(_ route: Route, waypoints: [Waypoint]) throws -> Route {
        var next = library
        next.routes.insert(route, at: 0)
        next.waypoints += waypoints
        try save(next)
        return route
    }

    /// Applies `edit` to route `id` and the library, sets its modified date, removes the
    /// waypoints the edit left unused and saves; nothing changes if `edit` throws or the save
    /// fails.
    private mutating func change(
        _ id: UUID, at date: Date, _ edit: (inout Route, inout Library) throws -> Void
    ) throws {
        var next = library
        guard let index = next.routes.firstIndex(where: { $0.id == id }) else { throw StoreError.unknownRoute }
        var route = next.routes[index]
        try edit(&route, &next)
        route.modified = date
        next.routes[index] = route
        Self.removeOrphaned(from: &next, before: library)
        try save(next)
    }

    private func routeName(_ name: String) -> String { Self.routeName(name, in: library) }

    /// `name` cleaned, or "Route N" for the first N not taken when it is empty.
    private static func routeName(_ name: String, in library: Library) -> String {
        let cleaned = Waypoint.cleanName(name)
        guard cleaned.isEmpty else { return cleaned }
        let taken = Set(library.routes.map(\.name))
        var number = library.routes.count + 1
        while taken.contains("Route \(number)") { number += 1 }
        return "Route \(number)"
    }

    /// "WP" and the first number above every "WP" name in the library, or, once that would
    /// overflow (an imported "WP9223372036854775807"), the first number no "WP" name uses.
    static func nextWaypointName(in library: Library) -> String {
        let numbers = Set(
            library.waypoints.compactMap { waypoint -> Int? in
                guard waypoint.name.hasPrefix("WP") else { return nil }
                return Int(waypoint.name.dropFirst(2))
            })
        let (next, overflow) = (numbers.max() ?? 0).addingReportingOverflow(1)
        guard overflow else { return "WP\(next)" }
        var free = 1
        while numbers.contains(free) { free += 1 }
        return "WP\(free)"
    }

    /// Removes the waypoints a route used in `before` that no route uses in `library`. A
    /// waypoint no route used before stays: device sync can bring one ahead of its route.
    private static func removeOrphaned(from library: inout Library, before: Library) {
        let used = Set(library.routes.flatMap(\.waypointIDs))
        let usedBefore = Set(before.routes.flatMap(\.waypointIDs))
        library.waypoints.removeAll { usedBefore.contains($0.id) && !used.contains($0.id) }
    }

    /// Longitude in [−180, 180): a map can report one past the antimeridian.
    static func normalizedLongitude(_ longitude: Double) -> Double {
        guard longitude.isFinite else { return longitude }
        let wrapped = (longitude + 180).truncatingRemainder(dividingBy: 360)
        return (wrapped < 0 ? wrapped + 360 : wrapped) - 180
    }

    /// The point halfway along the great circle between `a` and `b`.
    static func midpoint(_ a: Waypoint, _ b: Waypoint) -> (latitude: Double, longitude: Double) {
        let distance = Geo.distance(lat1: a.latitude, lon1: a.longitude, lat2: b.latitude, lon2: b.longitude)
        guard distance > 0 else { return (a.latitude, a.longitude) }
        let bearing = Geo.bearing(lat1: a.latitude, lon1: a.longitude, lat2: b.latitude, lon2: b.longitude)
        let middle = Geo.destination(lat: a.latitude, lon: a.longitude, bearing: bearing, distance: distance / 2)
        return (middle.lat, middle.lon)
    }

    static func decode(_ data: Data) throws -> Library {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        struct Version: Decodable { var version: Int }
        guard let version = try? decoder.decode(Version.self, from: data) else { throw StoreError.unreadable }
        guard Library.supportedVersions.contains(version.version) else { throw StoreError.unsupportedVersion }
        guard let library = try? decoder.decode(Library.self, from: data), isValid(library) else {
            throw StoreError.unreadable
        }
        return library
    }

    /// Waypoints are valid and IDs unique; every route's waypoints exist.
    static func isValid(_ library: Library) -> Bool {
        let ids = Set(library.waypoints.map(\.id))
        return library.waypoints.allSatisfy(\.isValid) && ids.count == library.waypoints.count
            && Set(library.routes.map(\.id)).count == library.routes.count
            && library.routes.allSatisfy({ $0.waypointIDs.count <= maximumWaypoints })
            && library.routes.allSatisfy({ $0.waypointIDs.allSatisfy(ids.contains) })
    }

    static func encode(_ library: Library) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(library)
    }

    private mutating func save(_ next: Library) throws {
        try Self.encode(next).write(to: root.appendingPathComponent(Self.fileName), options: Self.writeOptions)
        library = next
    }

    private static var writeOptions: Data.WritingOptions {
        #if os(iOS)
            [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #else
            [.atomic]
        #endif
    }
}
