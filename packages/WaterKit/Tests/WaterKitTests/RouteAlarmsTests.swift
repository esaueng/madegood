import Foundation
import Testing

@testable import WaterKit

@Suite struct RouteAlarmsTests {
    let wp1 = Waypoint(name: "WP1", latitude: 10, longitude: -30)
    let wp2 = Waypoint(name: "WP2", latitude: 10, longitude: -29.99)

    /// A fresh reading toward `wp2` at `t` with cross-track error `crossTrack`.
    func reading(_ t: Double, crossTrack: Double?, stale: Bool = false) -> RouteReading {
        RouteReading(
            t: t, positionAge: 0, isStale: stale, waypointIndex: 1, waypoint: wp2, distance: 500, bearing: 90,
            crossTrack: crossTrack, steer: crossTrack.map { $0 > 0 ? .port : .starboard }, vmc: 3,
            timeToWaypoint: 170, distanceToEnd: 500, timeToEnd: 170, layline: nil)
    }

    @Test func offCourseNeedsTheLimitForFiveSecondsThenRepeatsAndClearsWithHysteresis() {
        var alarms = RouteAlarms(startedAt: 0)
        // At the limit is not beyond it; a single fix beyond it is not enough.
        #expect(alarms.fix(reading(1, crossTrack: 100), arrivals: [], at: 1).isEmpty)
        #expect(alarms.fix(reading(2, crossTrack: 101), arrivals: [], at: 2).isEmpty)
        #expect(alarms.fix(reading(3, crossTrack: 90), arrivals: [], at: 3).isEmpty)
        // Beyond from t = 4: the alarm at t = 9, with the side to steer.
        for t in 4...8 {
            #expect(alarms.fix(reading(Double(t), crossTrack: -150), arrivals: [], at: Double(t)).isEmpty)
        }
        #expect(
            alarms.fix(reading(9, crossTrack: -150), arrivals: [], at: 9) == [
                .offCourse(crossTrack: -150, steer: .starboard)
            ])
        #expect(alarms.isOffCourse)
        // Still off: nothing until a minute later. Between 80 m and 100 m it stays off.
        #expect(alarms.fix(reading(40, crossTrack: -85), arrivals: [], at: 40).isEmpty)
        #expect(
            alarms.fix(reading(69, crossTrack: -120), arrivals: [], at: 69) == [
                .offCourse(crossTrack: -120, steer: .starboard)
            ])
        #expect(alarms.fix(reading(70, crossTrack: -79), arrivals: [], at: 70) == [.backOnCourse])
        #expect(!alarms.isOffCourse)
    }

    /// Review of #384: two fixes beyond the limit either side of a 9 s gap are not 5 s off
    /// course; the wait starts again from the fix after the gap.
    @Test func aGapBetweenFixesStartsTheOffCourseWaitAgain() {
        var alarms = RouteAlarms(startedAt: 0)
        #expect(alarms.fix(reading(0, crossTrack: 150), arrivals: [], at: 0).isEmpty)
        #expect(alarms.fix(reading(9, crossTrack: 150), arrivals: [], at: 9).isEmpty)
        for t in 10...13 {
            #expect(alarms.fix(reading(Double(t), crossTrack: 150), arrivals: [], at: Double(t)).isEmpty)
        }
        #expect(alarms.fix(reading(14, crossTrack: 150), arrivals: [], at: 14).count == 1)
    }

    @Test func aStaleReadingOrNoLegNeverJudgesTheCourse() {
        var alarms = RouteAlarms(startedAt: 0)
        for t in 1...10 {
            #expect(alarms.fix(reading(Double(t), crossTrack: 500, stale: true), arrivals: [], at: Double(t)).isEmpty)
            #expect(alarms.fix(reading(Double(t), crossTrack: nil), arrivals: [], at: Double(t)).isEmpty)
        }
        #expect(!alarms.isOffCourse)
    }

    @Test func lostGPSAfterTenSecondsWithoutAFixAndBackOnTheNext() {
        var alarms = RouteAlarms(startedAt: 100)
        // Before any fix, from when following started.
        #expect(alarms.tick(at: 109).isEmpty)
        #expect(alarms.tick(at: 110) == [.gpsLost])
        #expect(alarms.tick(at: 111).isEmpty)
        #expect(alarms.tick(at: 170) == [.gpsLost])
        #expect(alarms.fix(reading(171, crossTrack: 0), arrivals: [], at: 171) == [.gpsRestored])
        #expect(!alarms.isGPSLost)
        #expect(alarms.tick(at: 180.9).isEmpty)
        #expect(alarms.tick(at: 181) == [.gpsLost])
        // A clock that went back (to 4 s after the last fix) restarts the repeat's wait from
        // then: not early, and not on the old schedule either (review of #384).
        #expect(alarms.tick(at: 175).isEmpty)
        #expect(alarms.tick(at: 234).isEmpty)
        #expect(alarms.tick(at: 235) == [.gpsLost])
    }

    @Test func lostGPSEndsAnOffCourseAlarmUntilTheCourseIsJudgedAgain() {
        var alarms = RouteAlarms(startedAt: 0)
        for t in 0...5 { _ = alarms.fix(reading(Double(t), crossTrack: 200), arrivals: [], at: Double(t)) }
        #expect(alarms.isOffCourse)
        #expect(alarms.tick(at: 15) == [.gpsLost])
        #expect(!alarms.isOffCourse)
        // The first fix back: GPS first, and off course needs its five seconds again.
        #expect(alarms.fix(reading(16, crossTrack: 200), arrivals: [], at: 16) == [.gpsRestored])
        #expect(
            alarms.fix(reading(21, crossTrack: 200), arrivals: [], at: 21) == [
                .offCourse(crossTrack: 200, steer: .port)
            ])
    }

    @Test func arrivalsComeInOrderAndStartTheCourseAgain() {
        var alarms = RouteAlarms(startedAt: 0)
        for t in 0...5 { _ = alarms.fix(reading(Double(t), crossTrack: 200), arrivals: [], at: Double(t)) }
        #expect(alarms.isOffCourse)
        let arrivals = [
            RouteArrival(waypointIndex: 0, waypoint: wp1, t: 6, kind: .radius, isRouteEnd: false),
            RouteArrival(waypointIndex: 1, waypoint: wp2, t: 6, kind: .passedAbeam, isRouteEnd: true),
        ]
        // Arriving is a new leg: not back on course, and not off course on it yet.
        #expect(
            alarms.fix(reading(6, crossTrack: 200), arrivals: arrivals, at: 6) == [
                .routeEnd(wp2), .arrival(wp1, next: wp2),
            ])
        #expect(!alarms.isOffCourse)
    }

    @Test func ordersByUrgency() {
        let all: [RouteAlarms.Alarm] = [
            .backOnCourse, .gpsRestored, .arrival(wp1, next: wp2), .routeEnd(wp2),
            .offCourse(crossTrack: 1, steer: .port), .gpsLost,
        ]
        #expect(RouteAlarms.ordered(all).map(\.rank) == [0, 1, 2, 3, 4, 5])
        #expect(RouteAlarms.ordered(all).filter(\.isWarning).count == 2)
    }

    @Test func saysEachAlarm() {
        let unit = DistanceUnit.metric
        #expect(RouteAlarms.Alarm.gpsLost.sentence(unit: unit) == "GPS lost. Route readings are not current.")
        #expect(
            RouteAlarms.Alarm.offCourse(crossTrack: 150, steer: .port).sentence(unit: unit)
                == "Off course, 150 meters right of the leg. Steer port.")
        #expect(
            RouteAlarms.Alarm.offCourse(crossTrack: -150, steer: nil).sentence(unit: unit)
                == "Off course, 150 meters left of the leg.")
        #expect(RouteAlarms.Alarm.routeEnd(wp2).sentence(unit: unit) == "Arrived at WP2. End of route.")
        #expect(RouteAlarms.Alarm.arrival(wp1, next: wp2).sentence(unit: unit) == "Arrived at WP1. Next, WP2.")
        #expect(RouteAlarms.Alarm.backOnCourse.sentence(unit: unit) == "Back on course.")
    }

    @Test func eachAlarmCanBeTurnedOff() {
        var config = RouteAlarms.Config()
        config.offCourse = false
        config.arrival = false
        config.gpsLost = false
        var alarms = RouteAlarms(config: config, startedAt: 0)
        #expect(alarms.tick(at: 30).isEmpty)
        #expect(alarms.isGPSLost)
        let arrival = RouteArrival(waypointIndex: 0, waypoint: wp1, t: 31, kind: .radius, isRouteEnd: false)
        #expect(alarms.fix(reading(31, crossTrack: 900), arrivals: [arrival], at: 31).isEmpty)
        for t in 32...40 {
            #expect(alarms.fix(reading(Double(t), crossTrack: 900), arrivals: [], at: Double(t)).isEmpty)
        }
    }

    @Test func clampsTheLimitToItsRange() {
        var config = RouteAlarms.Config()
        config.offCourseLimit = 1
        var alarms = RouteAlarms(config: config, startedAt: 0)
        // 5 m is under the 10 m floor.
        for t in 0...6 { #expect(alarms.fix(reading(Double(t), crossTrack: 5), arrivals: [], at: Double(t)).isEmpty) }
    }

    /// With the follower: a boat that leaves the leg and comes back.
    @Test func followsAReplayedTrackOffTheLegAndBack() throws {
        var follower = try #require(RouteFollower(waypoints: [wp1, wp2]))
        var alarms = RouteAlarms(startedAt: 0)
        var heard: [RouteAlarms.Alarm] = []
        var position = (lat: 10.0, lon: -30.003)
        // East on the leg's line, then 30 s at 6 m/s to the north (180 m off), then back.
        var t = 0.0
        func sail(_ course: Double, seconds: Int) {
            for _ in 0..<seconds {
                t += 1
                let next = Geo.destination(lat: position.lat, lon: position.lon, bearing: course, distance: 6)
                position = (next.lat, next.lon)
                let fix = GPSFix(t: t, latitude: position.lat, longitude: position.lon, speed: 6, course: course)
                let arrived = follower.ingest(fix)
                heard += alarms.fix(follower.reading(at: t), arrivals: arrived, at: t)
                heard += alarms.tick(at: t)
            }
        }
        sail(90, seconds: 10)
        sail(0, seconds: 30)
        sail(180, seconds: 30)
        sail(90, seconds: 400)
        // Off the first leg (from the start to WP1) and back, then WP1 and the end at WP2.
        #expect(heard.map(\.rank) == [1, 5, 3, 2], "\(heard)")
        if case .offCourse(let crossTrack, let steer) = heard[0] {
            // Left of an eastbound leg is north: steer starboard.
            #expect(crossTrack < -100 && steer == .starboard)
        } else {
            Issue.record("Expected off course first, got \(heard)")
        }
    }
}
