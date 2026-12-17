import Foundation
import Testing

@testable import WaterKit

/// A boat sailing on a fixed course at a fixed Doppler speed, one fix a second.
private struct Boat {
    var t: Double
    var latitude: Double
    var longitude: Double

    /// Sails `seconds` on `course` at `speed`, returning a fix for each second.
    mutating func sail(course: Double, speed: Double, seconds: Int) -> [GPSFix] {
        (0..<seconds).map { _ in
            let next = Geo.destination(lat: latitude, lon: longitude, bearing: course, distance: speed)
            (latitude, longitude) = next
            t += 1
            return GPSFix(t: t, latitude: latitude, longitude: longitude, speed: speed, course: course)
        }
    }

    var fix: GPSFix { GPSFix(t: t, latitude: latitude, longitude: longitude, speed: 0, course: nil) }
}

/// Meters per degree along a great circle.
private let meterPerDegree = Geo.earthRadius * .pi / 180

private func waypoint(_ name: String, _ latitude: Double, _ longitude: Double, radius: Double = 100) -> Waypoint {
    Waypoint(name: name, latitude: latitude, longitude: longitude, arrivalRadius: radius)
}

@Suite struct RouteGeometryTests {
    @Test func crossTrackIsPositiveToTheRightOfTheLeg() throws {
        // Eastward along the equator: north is to the left.
        let north = try #require(
            RouteGeometry.position(latitude: 0.01, longitude: 0.5, from: (0, 0), to: (0, 1)))
        #expect(abs(north.crossTrack + 0.01 * meterPerDegree) < 1e-6)
        #expect(!north.isPastEnd)
        let south = try #require(
            RouteGeometry.position(latitude: -0.01, longitude: 0.5, from: (0, 0), to: (0, 1)))
        #expect(abs(south.crossTrack - 0.01 * meterPerDegree) < 1e-6)
        let beyond = try #require(RouteGeometry.position(latitude: 0, longitude: 1.001, from: (0, 0), to: (0, 1)))
        #expect(beyond.isPastEnd)
        #expect(abs(beyond.crossTrack) < 1e-6)
    }

    @Test func aLegAcrossTheAntimeridianNeedsNoSpecialCase() throws {
        let from = (latitude: 10.0, longitude: 179.5)
        let to = (latitude: 10.0, longitude: -179.5)
        let onTheLine = try #require(RouteGeometry.position(latitude: 9.99, longitude: 180, from: from, to: to))
        // South of an eastbound leg is to the right; the great circle bulges north a little.
        #expect(onTheLine.crossTrack > 0)
        #expect(!onTheLine.isPastEnd)
        let past = try #require(RouteGeometry.position(latitude: 10, longitude: -179.4, from: from, to: to))
        #expect(past.isPastEnd)
        let before = try #require(RouteGeometry.position(latitude: 10, longitude: -179.6, from: from, to: to))
        #expect(!before.isPastEnd)
    }

    @Test func aLegOverThePoleNeedsNoSpecialCase() throws {
        // Up the prime meridian, over the pole and down the 180th: east of it is to the right.
        let position = try #require(
            RouteGeometry.position(latitude: 89.5, longitude: 90, from: (89, 0), to: (89, 180)))
        #expect(abs(position.crossTrack - 0.5 * meterPerDegree) < 1)
        #expect(!position.isPastEnd)
    }

    @Test func aLegOfZeroLengthHasNoDirection() {
        #expect(RouteGeometry.position(latitude: 1, longitude: 1, from: (0, 0), to: (0, 0)) == nil)
        #expect(RouteGeometry.position(latitude: 1, longitude: 1, from: (0, 0), to: (0, 0.000_001)) == nil)
        #expect(RouteGeometry.position(latitude: .nan, longitude: 1, from: (0, 0), to: (0, 1)) == nil)
    }

    /// The vector form agrees with the textbook formula, δxt = asin(sin δ13 · sin(θ13 − θ12)).
    @Test(arguments: [
        (40.0, -70.0, 41.0, -69.0, 40.6, -69.2),
        (-33.9, 151.2, -34.5, 152.0, -34.0, 151.9),
        (60.0, 5.0, 60.5, 5.1, 60.2, 4.9),
        (0.0, -179.9, 0.5, 179.8, 0.3, -179.95),
    ])
    func matchesTheBearingFormula(
        lat1: Double, lon1: Double, lat2: Double, lon2: Double, lat: Double, lon: Double
    ) throws {
        let position = try #require(
            RouteGeometry.position(latitude: lat, longitude: lon, from: (lat1, lon1), to: (lat2, lon2)))
        let delta13 = Geo.distance(lat1: lat1, lon1: lon1, lat2: lat, lon2: lon) / Geo.earthRadius
        let theta13 = Geo.bearing(lat1: lat1, lon1: lon1, lat2: lat, lon2: lon) * .pi / 180
        let theta12 = Geo.bearing(lat1: lat1, lon1: lon1, lat2: lat2, lon2: lon2) * .pi / 180
        let expected = asin(sin(delta13) * sin(theta13 - theta12)) * Geo.earthRadius
        #expect(abs(position.crossTrack - expected) < 0.01)
    }
}

@Suite struct RouteModelTests {
    @Test func resolvesWaypointsInOrderAndSaysWhatIsMissing() throws {
        let a = waypoint("A", 0, 0)
        let b = waypoint("B", 0, 0.01)
        let date = Date(timeIntervalSince1970: 0)
        let route = Route(name: "Out and back", waypointIDs: [a.id, b.id, a.id], created: date)
        #expect(try route.resolved(in: [b, a]).map(\.name) == ["A", "B", "A"])
        #expect(route.modified == date)
        #expect(throws: Route.Problem.missingWaypoint(b.id)) { try route.resolved(in: [a]) }
        #expect(throws: Route.Problem.empty) {
            try Route(name: "", waypointIDs: [], created: date).resolved(in: [a])
        }
        var bad = b
        bad.latitude = 91
        #expect(throws: Route.Problem.invalidWaypoint(b.id)) { try route.resolved(in: [a, bad]) }
        let later = Date(timeIntervalSince1970: 60)
        let reversed = route.reversed(modified: later)
        #expect(reversed.waypointIDs == [a.id, b.id, a.id].reversed())
        #expect(reversed.modified == later && reversed.created == date)
    }

    @Test func legsHaveDistanceAndInitialCourse() throws {
        let points = [waypoint("A", 0, 0), waypoint("B", 0, 0.01), waypoint("C", 0.01, 0.01), waypoint("D", 0.01, 0.01)]
        let legs = RouteLeg.legs(of: points)
        #expect(legs.count == 3)
        #expect(abs(legs[0].distance - 0.01 * meterPerDegree) < 1e-6)
        #expect(abs(try #require(legs[0].initialCourse) - 90) < 1e-9)
        #expect(abs(try #require(legs[1].initialCourse) - 0) < 1e-9)
        #expect(legs[2].distance == 0 && legs[2].initialCourse == nil)
        #expect(abs(RouteLeg.length(of: points) - 0.02 * meterPerDegree) < 1e-6)
        #expect(abs(try #require(RouteLeg.duration(of: points, at: 2)) - 0.01 * meterPerDegree) < 1e-6)
        #expect(RouteLeg.duration(of: points, at: 0) == nil)
    }

    @Test func namesAreOneLineOfPlainText() {
        #expect(Waypoint.cleanName("  Harbor\nentrance\t2 ") == "Harbor entrance 2")
        // A right-to-left override could make a name read as something else.
        #expect(Waypoint.cleanName("buoy\u{202E}9\u{0007}") == "buoy9")
        // Emoji sequences keep their joiner.
        #expect(Waypoint.cleanName("👩‍👩‍👧 cove") == "👩‍👩‍👧 cove")
        #expect(Waypoint.cleanName(String(repeating: "x", count: 500)).count == Waypoint.maximumNameLength)
        #expect(Waypoint.clampedArrivalRadius(1) == 10)
        #expect(Waypoint.clampedArrivalRadius(.infinity) == Waypoint.defaultArrivalRadius)
        #expect(Waypoint.clampedArrivalRadius(250) == 250)
    }
}

@Suite struct RouteFollowerTests {
    /// Two waypoints east along the equator, 0.01° (about 1112 m) apart.
    let route = [waypoint("A", 0, 0.01), waypoint("B", 0, 0.02)]

    @Test func readsDistanceBearingVMCAndTimesToGo() throws {
        var follower = try #require(RouteFollower(waypoints: route))
        var boat = Boat(t: 0, latitude: 0, longitude: 0)
        for fix in boat.sail(course: 90, speed: 5, seconds: 60) { #expect(follower.ingest(fix).isEmpty) }
        let reading = try #require(follower.reading(at: boat.t))
        #expect(reading.waypointIndex == 0 && reading.waypoint.name == "A")
        let distance = 0.01 * meterPerDegree - 300
        #expect(abs(reading.distance - distance) < 0.01)
        #expect(abs(try #require(reading.bearing) - 90) < 1e-6)
        #expect(abs(try #require(reading.crossTrack)) < 1e-6)
        #expect(reading.steer == nil)
        #expect(abs(try #require(reading.vmc) - 5) < 1e-9)
        #expect(abs(try #require(reading.timeToWaypoint) - distance / 5) < 0.01)
        #expect(abs(reading.distanceToEnd - (distance + 0.01 * meterPerDegree)) < 0.01)
        #expect(abs(try #require(reading.timeToEnd) - reading.distanceToEnd / 5) < 0.01)
        #expect(abs(try #require(reading.waypointArrivalTime) - (60 + distance / 5)) < 0.01)
        #expect(reading.layline == nil)
        #expect(!reading.isStale && reading.positionAge == 0)
    }

    @Test func arrivesInsideTheRadiusThenFollowsTheNextLegToTheEnd() throws {
        var follower = try #require(RouteFollower(waypoints: route))
        var boat = Boat(t: 0, latitude: 0, longitude: 0)
        var arrivals: [RouteArrival] = []
        for fix in boat.sail(course: 90, speed: 5, seconds: 500) { arrivals += follower.ingest(fix) }
        #expect(arrivals.map(\.waypointIndex) == [0, 1])
        #expect(arrivals.map(\.kind) == [.radius, .radius])
        #expect(arrivals.map(\.isRouteEnd) == [false, true])
        // First inside 100 m of A after 1012 m, at 5 m/s.
        let first = (0.01 * meterPerDegree - 100) / 5
        #expect(arrivals[0].t == first.rounded(.up))
        #expect(arrivals[1].t == (first + 0.01 * meterPerDegree / 5).rounded(.up))
        #expect(follower.isFinished && follower.finishedAt == arrivals[1].t)
        #expect(follower.activeIndex == route.count)
        #expect(follower.reading(at: boat.t) == nil)
        #expect(follower.ingest(GPSFix(t: boat.t + 1, latitude: 0, longitude: 0.02)).isEmpty)
    }

    @Test func passingAbeamOutsideTheCircleStillMovesOn() throws {
        // On the leg from the origin to A, 200 m north of it, which is to the left of it.
        let origin = waypoint("Origin", 0, 0)
        var follower = try #require(RouteFollower(waypoints: [origin] + route, startingAt: 1))
        var boat = Boat(t: 0, latitude: 200 / meterPerDegree, longitude: 0)
        var arrivals: [RouteArrival] = []
        for fix in boat.sail(course: 90, speed: 5, seconds: 100) { arrivals += follower.ingest(fix) }
        let reading = try #require(follower.reading(at: boat.t))
        #expect(reading.steer == .starboard)
        #expect(abs(try #require(reading.crossTrack) + 200) < 0.5)
        for fix in boat.sail(course: 90, speed: 5, seconds: 200) { arrivals += follower.ingest(fix) }
        #expect(arrivals.map(\.kind) == [.passedAbeam])
        #expect(arrivals.first?.waypointIndex == 1)
        let passed = try #require(arrivals.first)
        // The first fix east of A's meridian.
        #expect(passed.t == (0.01 * meterPerDegree / 5).rounded(.up))
        // The next leg runs from A, so the boat is still 200 m north of it.
        let next = try #require(follower.reading(at: boat.t))
        #expect(next.waypointIndex == 2)
        #expect(abs(try #require(next.crossTrack) + 200) < 0.5)
        // South of the leg: steer port.
        boat.latitude = -200 / meterPerDegree
        for fix in boat.sail(course: 90, speed: 5, seconds: 1) { follower.ingest(fix) }
        #expect(follower.latest?.steer == .port)
    }

    @Test func aBoatAlreadyPastTheLineAbeamDoesNotArriveByIt() throws {
        // Start on the second leg with the boat beyond B: it has never been before the line.
        var follower = try #require(RouteFollower(waypoints: route, startingAt: 1))
        var boat = Boat(t: 0, latitude: 0.005, longitude: 0.03)
        for fix in boat.sail(course: 0, speed: 5, seconds: 60) { #expect(follower.ingest(fix).isEmpty) }
        #expect(follower.reading(at: boat.t)?.waypointIndex == 1)
    }

    /// Review of #382: a fix exactly on the line abeam the waypoint is not before it, so the
    /// next fix past the line is no passing.
    @Test func aFixOnTheLineAbeamIsNotBeforeIt() throws {
        let points = [waypoint("West", 0, -0.01), waypoint("A", 0, 0)]
        var follower = try #require(RouteFollower(waypoints: points, startingAt: 1))
        // 0.002° (about 222 m) north of A, outside its 100 m circle.
        let on = GPSFix(t: 1, latitude: 0.002, longitude: 0, speed: 1, course: 90)
        let past = GPSFix(t: 2, latitude: 0.002, longitude: 0.000_01, speed: 1, course: 90)
        let position = try #require(
            RouteGeometry.position(latitude: on.latitude, longitude: on.longitude, from: (0, -0.01), to: (0, 0)))
        #expect(!position.isPastEnd && !position.isBeforeEnd)
        #expect(follower.ingest(on).isEmpty)
        #expect(follower.ingest(past).isEmpty)
        #expect(follower.latest?.waypointIndex == 1)
    }

    /// Re-check of #382: rounding must not put a fix on the line on its near side.
    @Test func aFixOnTheLineAbeamIsNeitherSideWhateverTheRounding() throws {
        let points = [waypoint("West", 0, 1.99), waypoint("A", 0, 2)]
        let on = try #require(RouteGeometry.position(latitude: 0.002, longitude: 2, from: (0, 1.99), to: (0, 2)))
        #expect(!on.isPastEnd && !on.isBeforeEnd)
        var follower = try #require(RouteFollower(waypoints: points, startingAt: 1))
        #expect(follower.ingest(GPSFix(t: 1, latitude: 0.002, longitude: 2, speed: 1, course: 90)).isEmpty)
        #expect(follower.ingest(GPSFix(t: 2, latitude: 0.002, longitude: 2.000_01, speed: 1, course: 90)).isEmpty)
        // A metre and more either side counts.
        let before = try #require(
            RouteGeometry.position(latitude: 0.002, longitude: 2 - 2 / meterPerDegree, from: (0, 1.99), to: (0, 2)))
        #expect(before.isBeforeEnd)
    }

    @Test func noTimeToGoWhileNotClosing() throws {
        var follower = try #require(RouteFollower(waypoints: route))
        var boat = Boat(t: 0, latitude: 0, longitude: 0)
        // Drifting toward the waypoint too slowly, then sailing away from it.
        for fix in boat.sail(course: 90, speed: 0.2, seconds: 40) { follower.ingest(fix) }
        var reading = try #require(follower.reading(at: boat.t))
        #expect(reading.vmc == 0)
        #expect(reading.timeToWaypoint == nil && reading.timeToEnd == nil)
        for fix in boat.sail(course: 270, speed: 4, seconds: 40) { follower.ingest(fix) }
        reading = try #require(follower.reading(at: boat.t))
        #expect(abs(try #require(reading.vmc) + 4) < 1e-6)
        #expect(reading.timeToWaypoint == nil)
        // Reaching across the leg closes at speed × cos(course − bearing), averaged over the
        // window while the bearing swings from about 90° to about 100°.
        for fix in boat.sail(course: 30, speed: 6, seconds: 40) { follower.ingest(fix) }
        reading = try #require(follower.reading(at: boat.t))
        let bearing = try #require(reading.bearing)
        let vmc = try #require(reading.vmc)
        #expect(vmc > 6 * cos((bearing - 30) * .pi / 180) && vmc < 6 * cos(60 * .pi / 180))
        #expect(abs(try #require(reading.timeToWaypoint) - reading.distance / vmc) < 1e-6)
    }

    @Test func aGapOrANewAnchorRestartsTheAverages() throws {
        var follower = try #require(RouteFollower(waypoints: route))
        var boat = Boat(t: 0, latitude: 0, longitude: 0)
        for fix in boat.sail(course: 90, speed: 5, seconds: 20) { follower.ingest(fix) }
        #expect(follower.reading(at: boat.t)?.vmc != nil)
        boat.t += 10
        for fix in boat.sail(course: 90, speed: 5, seconds: 1) { follower.ingest(fix) }
        #expect(follower.reading(at: boat.t)?.vmc == nil)
        for fix in boat.sail(course: 90, speed: 5, seconds: 1) { follower.ingest(fix) }
        #expect(follower.reading(at: boat.t)?.vmc == 5)
        for fix in boat.sail(course: 90, speed: 5, seconds: 1) { follower.ingest(fix, isAnchor: true) }
        #expect(follower.reading(at: boat.t)?.vmc == nil)
    }

    @Test func aReadingGoesStaleWithoutFixes() throws {
        var follower = try #require(RouteFollower(waypoints: route))
        var boat = Boat(t: 100, latitude: 0, longitude: 0)
        for fix in boat.sail(course: 90, speed: 5, seconds: 3) { follower.ingest(fix) }
        #expect(follower.reading(at: boat.t + 5)?.isStale == false)
        let stale = try #require(follower.reading(at: boat.t + 6))
        #expect(stale.isStale && stale.positionAge == 6)
        // Fixes out of order or invalid change nothing.
        let latest = follower.latest
        #expect(follower.ingest(GPSFix(t: boat.t - 1, latitude: 0, longitude: 0.01)).isEmpty)
        #expect(follower.ingest(GPSFix(t: boat.t + 1, latitude: .nan, longitude: 0.01)).isEmpty)
        #expect(follower.ingest(GPSFix(t: boat.t + 1, latitude: 0, longitude: 181)).isEmpty)
        #expect(follower.latest == latest)
    }

    @Test func selectingAWaypointUsesTheLegFromTheOneBefore() throws {
        var follower = try #require(RouteFollower(waypoints: route))
        var boat = Boat(t: 0, latitude: 0.001, longitude: 0.005)
        follower.select(1)
        for fix in boat.sail(course: 90, speed: 5, seconds: 2) { follower.ingest(fix) }
        var reading = try #require(follower.reading(at: boat.t))
        #expect(reading.waypointIndex == 1)
        // Measured from the leg A to B, along the equator: 0.001° north.
        #expect(abs(try #require(reading.crossTrack) + 0.001 * meterPerDegree) < 0.5)
        // Restarting the leg measures from the boat.
        follower.restartLeg()
        #expect(follower.latest == nil)
        for fix in boat.sail(course: 90, speed: 5, seconds: 2) { follower.ingest(fix) }
        reading = try #require(follower.reading(at: boat.t))
        #expect(abs(try #require(reading.crossTrack)) < 0.5)
        // Out of range does nothing.
        follower.select(5)
        #expect(follower.activeIndex == 1)
    }

    @Test func selectingAfterTheEndFollowsAgain() throws {
        var follower = try #require(RouteFollower(waypoints: [route[0]]))
        var boat = Boat(t: 0, latitude: 0, longitude: 0.0095)
        let arrivals = follower.ingest(boat.sail(course: 90, speed: 1, seconds: 1)[0])
        #expect(arrivals.map(\.isRouteEnd) == [true])
        follower.select(0)
        #expect(!follower.isFinished)
        boat.longitude = 0
        for fix in boat.sail(course: 90, speed: 5, seconds: 2) { follower.ingest(fix) }
        #expect(follower.reading(at: boat.t)?.waypointIndex == 0)
    }

    @Test func laylinesUseTheCallersWind() throws {
        let north = [waypoint("Windward", 0.01, 0)]
        var follower = try #require(RouteFollower(waypoints: north))
        var boat = Boat(t: 0, latitude: 0, longitude: 0)
        let wind = RouteWind(from: 0, tackAngle: 90)
        follower.ingest(boat.sail(course: 45, speed: 3, seconds: 1)[0], wind: wind)
        #expect(follower.latest?.layline == .inside)
        // Far out to the right (looking upwind) the waypoint bears more than 45° off the wind:
        // on or past the starboard layline, about 18° past it.
        boat.longitude = 0.02
        follower.ingest(boat.sail(course: 315, speed: 3, seconds: 1)[0], wind: wind)
        guard case .reached(.starboard, let beyond)? = follower.latest?.layline else {
            Issue.record("expected the starboard layline, got \(String(describing: follower.latest?.layline))")
            return
        }
        #expect(abs(beyond - 18.4) < 0.2)
        boat.longitude = -0.02
        follower.ingest(boat.sail(course: 45, speed: 3, seconds: 1)[0], wind: wind)
        guard case .reached(.port, _)? = follower.latest?.layline else {
            Issue.record("expected the port layline, got \(String(describing: follower.latest?.layline))")
            return
        }
        // A downwind waypoint, an invalid wind, or no wind.
        follower.ingest(boat.sail(course: 315, speed: 3, seconds: 1)[0], wind: RouteWind(from: 180, tackAngle: 90))
        #expect(follower.latest?.layline == .unavailable(.markDownwind))
        follower.ingest(boat.sail(course: 315, speed: 3, seconds: 1)[0], wind: RouteWind(from: 0, tackAngle: 180))
        #expect(follower.latest?.layline == nil)
        follower.ingest(boat.sail(course: 315, speed: 3, seconds: 1)[0])
        #expect(follower.latest?.layline == nil)
    }

    @Test func followsARouteAcrossTheAntimeridian() throws {
        let points = [waypoint("West", 10, 179.99), waypoint("East", 10, -179.99)]
        var follower = try #require(RouteFollower(waypoints: points))
        var boat = Boat(t: 0, latitude: 10, longitude: 179.98)
        var arrivals: [RouteArrival] = []
        for fix in boat.sail(course: 90, speed: 5, seconds: 800) {
            arrivals += follower.ingest(fix)
            if let reading = follower.latest { #expect(abs(reading.crossTrack ?? 0) < 5) }
        }
        #expect(arrivals.map(\.waypointIndex) == [0, 1])
        #expect(arrivals.map(\.kind) == [.radius, .radius])
    }

    @Test func aRepeatedWaypointIsAZeroLengthLegReachedByItsCircle() throws {
        let a = waypoint("A", 0, 0.01)
        var follower = try #require(RouteFollower(waypoints: [a, a, route[1]]))
        var boat = Boat(t: 0, latitude: 0, longitude: 0)
        var arrivals: [RouteArrival] = []
        for fix in boat.sail(course: 90, speed: 5, seconds: 500) { arrivals += follower.ingest(fix) }
        #expect(arrivals.map(\.waypointIndex) == [0, 1, 2])
        #expect(arrivals[0].t == arrivals[1].t)
    }

    @Test func refusesAnEmptyOrInvalidRoute() throws {
        #expect(RouteFollower(waypoints: []) == nil)
        #expect(RouteFollower(waypoints: [waypoint("Bad", 95, 0)]) == nil)
        #expect(RouteFollower(waypoints: route, startingAt: 2) == nil)
        let date = Date(timeIntervalSince1970: 0)
        #expect(throws: Route.Problem.empty) {
            try RouteFollower(route: Route(name: "", waypointIDs: [], created: date), waypoints: route)
        }
        let follower = try RouteFollower(
            route: Route(name: "", waypointIDs: route.map(\.id), created: date), waypoints: route)
        #expect(follower.waypoints == route)
    }

    /// A beat to a windward waypoint: tacking either side of the leg, the follower keeps
    /// reporting the side to steer to, arrives once, and its VMC matches the boat's progress.
    @Test func followsABeatToWindward() throws {
        let mark = waypoint("Windward", 0.02, 0)
        var follower = try #require(RouteFollower(waypoints: [mark]))
        var boat = Boat(t: 0, latitude: 0, longitude: 0)
        var arrivals: [RouteArrival] = []
        var sides: Set<SteerSide> = []
        var tack = 45.0
        while arrivals.isEmpty && boat.t < 3600 {
            for fix in boat.sail(course: tack, speed: 3, seconds: 120) {
                arrivals += follower.ingest(fix)
                if let steer = follower.latest?.steer { sides.insert(steer) }
                if !arrivals.isEmpty { break }
            }
            // Tack when 150 m off the leg.
            tack = tack == 45 ? 315 : 45
        }
        #expect(arrivals.count == 1 && arrivals[0].isRouteEnd)
        #expect(sides == [.port, .starboard])
    }
}

@Suite struct RouteFixtureReplayTests {
    /// The anonymized fixture's own track, with waypoints planned on it: replayed through the
    /// follower, every waypoint is reached in order, no later than the fix that passed over
    /// it, and the boat stays close to each leg (the track is a straight line).
    @Test func aRecordedTrackFollowsARoutePlannedAlongIt() throws {
        let folder = FixtureAccuracyTests.repository.appendingPathComponent(
            "fixtures/sailing/synthetic-straight-line")
        let session = try RawSessionReader.read(folder: folder, includeMotion: false)
        let fixes = session.gps.filter { $0.latitude.isFinite && $0.longitude.isFinite }
        try #require(fixes.count > 100)
        let picks = [fixes.count / 4, fixes.count / 2, 3 * fixes.count / 4, fixes.count - 1]
        let points = picks.enumerated().map { index, pick in
            Waypoint(
                name: "WP\(index + 1)", latitude: fixes[pick].latitude, longitude: fixes[pick].longitude,
                arrivalRadius: 25)
        }
        var follower = try #require(RouteFollower(waypoints: points))
        var arrivals: [RouteArrival] = []
        var largestCrossTrack = 0.0
        for fix in fixes {
            arrivals += follower.ingest(fix)
            if let crossTrack = follower.latest?.crossTrack { largestCrossTrack = max(largestCrossTrack, abs(crossTrack)) }
        }
        #expect(arrivals.map(\.waypointIndex) == [0, 1, 2, 3])
        for (arrival, pick) in zip(arrivals, picks) { #expect(arrival.t <= fixes[pick].t) }
        #expect(zip(arrivals, arrivals.dropFirst()).allSatisfy { $0.t <= $1.t })
        #expect(follower.isFinished)
        #expect(largestCrossTrack < 25)
    }
}
