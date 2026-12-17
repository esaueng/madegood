import Foundation
import Testing

@testable import WaterKit

@Suite struct RouteStoreTests {
    let day = Date(timeIntervalSince1970: 1_000)
    let later = Date(timeIntervalSince1970: 2_000)

    @Test func plansARouteAndKeepsItAcrossReopening() throws {
        let folder = try TempFolder()
        var store = try RouteStore(root: folder.url)
        let route = try store.createRoute(named: "  Synthetic\npassage ", at: day)
        #expect(route.name == "Synthetic passage")
        let a = try store.addWaypoint(to: route.id, latitude: 10, longitude: -30, date: day)
        let c = try store.addWaypoint(to: route.id, latitude: 10, longitude: -29.98, date: day)
        let b = try store.insertWaypoint(inLeg: 0, of: route.id, date: later)
        #expect([a, b, c].map(\.name) == ["WP1", "WP3", "WP2"])
        #expect(abs(b.latitude - 10) < 0.0001 && abs(b.longitude + 29.99) < 1e-9)
        #expect(store.route(route.id)?.modified == later)

        try store.moveWaypoint(b.id, in: route.id, latitude: 10.01, longitude: -29.99, date: later)
        try store.updateWaypoint(c.id, in: route.id, name: " Mark\t2 ", arrivalRadius: 1, date: later)
        let reopened = try RouteStore(root: folder.url)
        let points = try #require(reopened.waypoints(of: route.id))
        #expect(points.map(\.name) == ["WP1", "WP3", "Mark 2"])
        #expect(points[1].latitude == 10.01)
        #expect(points[2].arrivalRadius == 10)
        #expect(reopened.route(route.id)?.created == day)
        #expect(reopened.routes.count == 1)
    }

    @Test func reversesRemovesAndDeletesWithoutLeavingUnusedWaypoints() throws {
        let folder = try TempFolder()
        var store = try RouteStore(root: folder.url)
        let route = try store.createRoute(named: "", at: day)
        #expect(route.name == "Route 1")
        for longitude in [-30.0, -29.99, -29.98] {
            try store.addWaypoint(to: route.id, latitude: 10, longitude: longitude, date: day)
        }
        try store.reverseRoute(route.id, at: later)
        #expect(store.waypoints(of: route.id)?.map(\.name) == ["WP3", "WP2", "WP1"])
        try store.removeWaypoint(at: 1, from: route.id, date: later)
        #expect(store.waypoints(of: route.id)?.map(\.name) == ["WP3", "WP1"])
        #expect(store.waypoints.count == 2)
        #expect(throws: RouteStore.StoreError.unknownWaypoint) {
            try store.removeWaypoint(at: 5, from: route.id, date: later)
        }
        let second = try store.createRoute(named: "", at: day)
        #expect(second.name == "Route 2")
        #expect(store.routes.map(\.id) == [second.id, route.id])
        try store.deleteRoute(route.id)
        #expect(store.waypoints.isEmpty)
        #expect(try RouteStore(root: folder.url).routes.map(\.id) == [second.id])
        #expect(throws: RouteStore.StoreError.unknownRoute) { try store.deleteRoute(route.id) }
    }

    @Test func refusesPositionsOffTheMapAndWrapsLongitude() throws {
        let folder = try TempFolder()
        var store = try RouteStore(root: folder.url)
        let route = try store.createRoute(named: "Dateline", at: day)
        #expect(throws: RouteStore.StoreError.invalidPosition) {
            try store.addWaypoint(to: route.id, latitude: 91, longitude: 0, date: day)
        }
        #expect(throws: RouteStore.StoreError.invalidPosition) {
            try store.addWaypoint(to: route.id, latitude: .nan, longitude: 0, date: day)
        }
        // A map can report a longitude past the antimeridian.
        let east = try store.addWaypoint(to: route.id, latitude: 0, longitude: 181, date: day)
        #expect(abs(east.longitude + 179) < 1e-9)
        #expect(RouteStore.normalizedLongitude(180) == -180)
        #expect(RouteStore.normalizedLongitude(-540) == -180)
        // Nothing was saved by the refused calls.
        #expect(store.waypoints(of: route.id)?.count == 1)
        #expect(throws: RouteStore.StoreError.unknownRoute) {
            try store.addWaypoint(to: UUID(), latitude: 0, longitude: 0, date: day)
        }
    }

    @Test func importsGPXRoutesOrAFileOfWaypoints() throws {
        let folder = try TempFolder()
        var store = try RouteStore(root: folder.url)
        let file = GPXRoutes(
            routes: [
                .init(name: "Out", waypoints: [Waypoint(name: "", latitude: 1, longitude: 1)]),
                .init(name: "", waypoints: [Waypoint(name: "Buoy", latitude: 2, longitude: 2)]),
            ], waypoints: [Waypoint(name: "Loose", latitude: 3, longitude: 3)])
        let routes = try store.importGPX(file, fallbackName: "harbor", at: day)
        #expect(routes.map(\.name) == ["Out", "harbor 2"])
        #expect(store.waypoints(of: routes[0].id)?.map(\.name) == ["WP1"])
        // Waypoints outside a route are not kept when the file has routes.
        #expect(store.waypoints.count == 2)

        let loose = GPXRoutes(
            routes: [],
            waypoints: [Waypoint(name: "A", latitude: 4, longitude: 4), Waypoint(name: "", latitude: 5, longitude: 5)])
        let fromWaypoints = try store.importGPX(loose, fallbackName: "marks", at: day)
        #expect(fromWaypoints.map(\.name) == ["marks"])
        #expect(store.waypoints(of: fromWaypoints[0].id)?.map(\.name) == ["A", "WP2"])
        #expect(throws: RouteStore.StoreError.emptyRoute) {
            try store.importGPX(GPXRoutes(routes: [], waypoints: []), fallbackName: "", at: day)
        }

        // Export and import again.
        let data = try store.gpx(for: fromWaypoints[0].id)
        let back = try store.importGPX(GPXRouteReader.read(data), fallbackName: "", at: later)
        #expect(back.map(\.name) == ["marks"])
        #expect(store.waypoints(of: back[0].id)?.map(\.latitude) == [4, 5])
    }

    /// Review of #383: the same parsed file imported twice, a point on the antimeridian, and a
    /// "WP" name at `Int.max`.
    @Test func importsTheSameFileTwiceAndSurvivesHugeWaypointNumbers() throws {
        let folder = try TempFolder()
        var store = try RouteStore(root: folder.url)
        let file = GPXRoutes(
            routes: [
                .init(
                    name: "Out",
                    waypoints: [
                        Waypoint(name: "WP9223372036854775807", latitude: 1, longitude: 180),
                        Waypoint(name: "", latitude: 2, longitude: 2),
                    ])
            ], waypoints: [])
        let first = try store.importGPX(file, fallbackName: "", at: day)
        let second = try store.importGPX(file, fallbackName: "", at: day)
        #expect(Set(store.waypoints.map(\.id)).count == 4)
        let points = try #require(store.waypoints(of: second[0].id))
        #expect(points[0].longitude == -180)
        #expect(store.waypoints(of: first[0].id)?.map(\.id) != points.map(\.id))

        // Past Int.max, the first free number: WP2 is taken by the imports.
        let added = try store.addWaypoint(to: first[0].id, latitude: 3, longitude: 3, date: later)
        let next = try store.addWaypoint(to: first[0].id, latitude: 3, longitude: 3.1, date: later)
        #expect([added.name, next.name] == ["WP1", "WP3"])
        let reopened = try RouteStore(root: folder.url)
        #expect(reopened.routes.count == 2 && reopened.waypoints.count == 6)
    }

    /// Consecutive waypoints get distinct names at large numbers (re-check of #383).
    @Test func namesConsecutiveWaypointsDistinctly() throws {
        let folder = try TempFolder()
        var store = try RouteStore(root: folder.url)
        let file = GPXRoutes(
            routes: [.init(name: "R", waypoints: [Waypoint(name: "WP999999999", latitude: 1, longitude: 1)])],
            waypoints: [])
        let route = try #require(store.importGPX(file, fallbackName: "", at: day).first)
        let a = try store.addWaypoint(to: route.id, latitude: 1, longitude: 1.1, date: day)
        let b = try store.addWaypoint(to: route.id, latitude: 1, longitude: 1.2, date: day)
        #expect([a.name, b.name] == ["WP1000000000", "WP1000000001"])
    }

    @Test func refusesAnUnknownVersionOrAnInconsistentFile() throws {
        let folder = try TempFolder()
        let file = folder.url.appendingPathComponent("routes.json")
        try Data(#"{"version":2,"routes":[],"waypoints":[]}"#.utf8).write(to: file)
        #expect(throws: RouteStore.StoreError.unsupportedVersion) { try RouteStore(root: folder.url) }
        try Data("not json".utf8).write(to: file)
        #expect(throws: RouteStore.StoreError.unreadable) { try RouteStore(root: folder.url) }
        let missing = UUID()
        try Data(
            #"{"version":1,"routes":[{"id":"\#(UUID())","name":"R","waypointIDs":["\#(missing)"],"created":1,"modified":1}],"waypoints":[]}"#
                .utf8
        ).write(to: file)
        #expect(throws: RouteStore.StoreError.unreadable) { try RouteStore(root: folder.url) }
        try Data(
            #"{"version":1,"routes":[],"waypoints":[{"id":"\#(UUID())","name":"","latitude":95,"longitude":0,"arrivalRadius":100}]}"#
                .utf8
        ).write(to: file)
        #expect(throws: RouteStore.StoreError.unreadable) { try RouteStore(root: folder.url) }

        // A route over the waypoint limit.
        let ids = (0...RouteStore.maximumWaypoints).map { _ in UUID() }
        let waypoints = ids.map { #"{"id":"\#($0)","name":"","latitude":1,"longitude":1,"arrivalRadius":100}"# }
        let list = ids.map { #""\#($0)""# }.joined(separator: ",")
        try Data(
            (#"{"version":1,"routes":[{"id":"\#(UUID())","name":"R","waypointIDs":[\#(list)],"created":1,"modified":1}],"#
                + #""waypoints":[\#(waypoints.joined(separator: ","))]}"#).utf8
        ).write(to: file)
        #expect(throws: RouteStore.StoreError.unreadable) { try RouteStore(root: folder.url) }
    }

    @Test func syncReplacesTheLibraryAndAnEditLeavesWaypointsItDidNotUse() throws {
        let folder = try TempFolder()
        var store = try RouteStore(root: folder.url)
        let other = try store.createRoute(named: "Other", at: day)
        let kept = try store.addWaypoint(to: other.id, latitude: 10, longitude: -30, date: day)
        // A waypoint that arrived ahead of its route, and a route that arrived with its own.
        let early = Waypoint(name: "Early", latitude: 10.1, longitude: -30)
        let synced = Waypoint(name: "Synced", latitude: 10.2, longitude: -30)
        let route = Route(name: "Synced route", waypointIDs: [synced.id], created: later)
        try store.replace(routes: [route] + store.routes, waypoints: store.waypoints + [early, synced])
        #expect(store.routes.map(\.name) == ["Synced route", "Other"])

        // Editing another route keeps the early waypoint; the edit's own orphan goes.
        try store.removeWaypoint(at: 0, from: other.id, date: later)
        #expect(Set(store.waypoints.map(\.id)) == [early.id, synced.id])
        try store.deleteRoute(route.id)
        #expect(store.waypoints.map(\.id) == [early.id])
        #expect(!store.waypoints.contains { $0.id == kept.id })
        let reopened = try RouteStore(root: folder.url)
        #expect(reopened.waypoints.map(\.id) == [early.id])

        // A replacement that isn't a valid library changes nothing.
        let dangling = Route(name: "Dangling", waypointIDs: [UUID()], created: later)
        #expect(throws: RouteStore.StoreError.unreadable) {
            try store.replace(routes: [dangling], waypoints: store.waypoints)
        }
        #expect(throws: RouteStore.StoreError.unreadable) {
            try store.replace(routes: [], waypoints: [early, early])
        }
        #expect(throws: RouteStore.StoreError.unreadable) {
            try store.replace(routes: [], waypoints: [Waypoint(name: "", latitude: 91, longitude: 0)])
        }
        #expect(store.routes.map(\.name) == ["Other"])
        #expect(try RouteStore(root: folder.url).routes.map(\.name) == ["Other"])
    }

    /// The file format in docs/formats.md, "Route library (iPhone)".
    @Test func writesTheDocumentedFormat() throws {
        let folder = try TempFolder()
        var store = try RouteStore(root: folder.url)
        let route = try store.createRoute(named: "Harbor run", at: day)
        let waypoint = try store.addWaypoint(to: route.id, latitude: 10, longitude: -30, date: later)
        let text = try String(contentsOf: folder.url.appendingPathComponent("routes.json"), encoding: .utf8)
        #expect(
            text == """
                {"routes":[{"created":1000,"id":"\(route.id.uuidString)","modified":2000,"name":"Harbor run",\
                "waypointIDs":["\(waypoint.id.uuidString)"]}],"version":1,"waypoints":[{"arrivalRadius":100,\
                "id":"\(waypoint.id.uuidString)","latitude":10,"longitude":-30,"name":"WP1"}]}
                """)
    }
}
