#if MADEGOOD_VOYAGES
    import WaterKit
    import XCTest

    @testable import MadeGood

    /// Following a route on the iPhone (#378): alarms through the haptic gate and speech,
    /// their priority, bearings and the Live Activity's throttle.
    @MainActor
    final class RouteNavigatorTests: XCTestCase {
        private var now = Date(timeIntervalSince1970: 1_000_000)
        private var haptics: [Haptics.Event] = []
        private var spoken: [String] = []
        private var anchorAlarm = false
        private var defaults: UserDefaults!
        private let suite = "RouteNavigatorTests"

        override func setUp() {
            defaults = UserDefaults(suiteName: suite)
            defaults.removePersistentDomain(forName: suite)
        }

        override func tearDown() {
            defaults.removePersistentDomain(forName: suite)
        }

        private func makeNavigator(speak: Bool = true) -> RouteNavigator {
            let output = RouteAlarmOutput(
                playHaptic: { [unowned self] in
                    haptics.append($0)
                    return true
                },
                speak: { [unowned self] in
                    spoken.append($0)
                    return true
                },
                isAnchorAlarmActive: { [unowned self] in anchorAlarm })
            let navigator = RouteNavigator(
                output: output, clock: { [unowned self] in now }, defaults: defaults, liveActivity: false)
            navigator.settings.speakAlarms = speak
            return navigator
        }

        private let wp1 = Waypoint(name: "WP1", latitude: 10, longitude: -30)
        private let wp2 = Waypoint(name: "WP2", latitude: 10, longitude: -29.99)

        /// A fix `metresNorth` off the leg, `metresEast` from WP1, at the navigator's now.
        private func fix(east metresEast: Double, north metresNorth: Double) -> GPSFix {
            let along = Geo.destination(lat: 10, lon: -30, bearing: 90, distance: metresEast)
            let off = Geo.destination(lat: along.lat, lon: along.lon, bearing: 0, distance: metresNorth)
            return GPSFix(
                t: now.timeIntervalSince1970, latitude: off.lat, longitude: off.lon, horizontalAccuracy: 5, speed: 5,
                course: 90)
        }

        private func step(_ seconds: TimeInterval = 1) { now += seconds }

        func testOffCourseWarnsOnceWithAHapticAndTheSentence() {
            let navigator = makeNavigator()
            navigator.start(routeID: UUID(), name: "R", waypoints: [wp1, wp2], at: 1, tick: false)
            // The leg starts at WP1 for the second waypoint; 150 m north of it from the start.
            for east in stride(from: 0.0, through: 60, by: 10) {
                navigator.ingest(fix(east: east, north: 150))
                step()
            }
            XCTAssertTrue(navigator.isOffCourse)
            XCTAssertEqual(haptics, [.routeWarning])
            XCTAssertEqual(spoken.count, 1)
            XCTAssertTrue(spoken[0].hasPrefix("Off course,"), spoken[0])
            XCTAssertTrue(spoken[0].hasSuffix("Steer starboard."), spoken[0])
            XCTAssertEqual(navigator.banner?.alarm.rank, 1)
        }

        func testLostGPSFromTheTickAndNothingWhileTheAnchorAlarmIsActive() {
            let navigator = makeNavigator()
            navigator.start(routeID: UUID(), name: "R", waypoints: [wp1, wp2], tick: false)
            navigator.ingest(fix(east: -500, north: 0))
            anchorAlarm = true
            step(10)
            navigator.tick()
            XCTAssertTrue(navigator.isGPSLost)
            // Held for the anchor alarm: no haptic, no speech, but the banner shows it.
            XCTAssertEqual(haptics, [])
            XCTAssertEqual(spoken, [])
            XCTAssertEqual(navigator.banner?.alarm, .gpsLost)
            anchorAlarm = false
            step(60)
            navigator.tick()
            XCTAssertEqual(haptics, [.routeWarning])
            XCTAssertEqual(spoken, ["GPS lost. Route readings are not current."])
        }

        /// Several alarms in one update: only the most urgent plays, so one haptic never cuts
        /// off another.
        func testOnlyTheMostUrgentAlarmOfAnUpdatePlays() {
            let navigator = makeNavigator()
            navigator.start(routeID: UUID(), name: "R", waypoints: [wp1, wp2], tick: false)
            navigator.ingest(fix(east: -500, north: 0))
            step(11)
            navigator.tick()
            haptics = []
            spoken = []
            // The next fix is back and inside WP1's radius: GPS back and an arrival together.
            navigator.ingest(fix(east: -50, north: 0))
            XCTAssertEqual(haptics, [.routeArrival])
            XCTAssertEqual(spoken, ["Arrived at WP1. Next, WP2."])
            XCTAssertFalse(navigator.isGPSLost)
        }

        func testRoutineGateDropsRouteHapticsForManOverboard() {
            var played: [Haptics.Event] = []
            let gate = HapticGate(clock: { 0 }, isSafetyActive: { true }, player: { played.append($0) })
            XCTAssertFalse(gate.play(.routeWarning))
            XCTAssertFalse(gate.play(.routeArrival))
            XCTAssertTrue(gate.play(.manOverboard))
            XCTAssertEqual(played, [.manOverboard])
        }

        func testFinishesAtTheLastWaypointAndForgetsTheRouteOnStop() {
            let navigator = makeNavigator(speak: false)
            let id = UUID()
            navigator.start(routeID: id, name: "R", waypoints: [wp1, wp2], at: 1, tick: false)
            navigator.ingest(fix(east: 0, north: 0))
            step()
            navigator.ingest(fix(east: 1000, north: 0))
            XCTAssertTrue(navigator.isFinished)
            XCTAssertEqual(haptics, [.routeArrival])
            XCTAssertEqual(navigator.state().isFinished, true)
            // Review of #384: a finished route is not followed again after a relaunch.
            XCTAssertNil(defaults.dictionary(forKey: "routes.following"))
            navigator.stop()
            XCTAssertFalse(navigator.isFollowing)
            XCTAssertNil(defaults.dictionary(forKey: "routes.following"))
        }

        func testLiveActivityStateHasTheNextWaypointAndBearing() {
            let navigator = makeNavigator(speak: false)
            navigator.start(routeID: UUID(), name: "R", waypoints: [wp1, wp2], at: 1, tick: false)
            navigator.ingest(fix(east: 0, north: 0))
            let state = navigator.state()
            XCTAssertEqual(state.waypoint, "WP2")
            XCTAssertEqual(state.bearing, "090°T")
            XCTAssertNil(state.alarm)
            XCTAssertEqual(state.fixAt, now)
        }

        /// Review of #384: the ETA is the fix's time plus the time to go, so it holds still
        /// while no new fix comes.
        func testETAHoldsStillBetweenFixes() throws {
            let navigator = makeNavigator(speak: false)
            navigator.start(routeID: UUID(), name: "R", waypoints: [wp1, wp2], at: 1, tick: false)
            for east in stride(from: 0.0, through: 200, by: 5) {
                navigator.ingest(fix(east: east, north: 0))
                step()
            }
            let eta = try XCTUnwrap(navigator.state().eta)
            let reading = try XCTUnwrap(navigator.reading)
            XCTAssertEqual(eta.timeIntervalSince1970, try XCTUnwrap(reading.waypointArrivalTime), accuracy: 0.001)
            step(3)
            navigator.tick()
            XCTAssertEqual(navigator.state().eta, eta)
        }

        /// Review of #384: the cleanup queued at launch ends activities from an earlier run,
        /// never the one started right after it.
        func testLaunchCleanupSparesTheActivityStartedAfterIt() async {
            let log = ActivityLog(existing: ["old"])
            let activities = VoyageActivityController.Activities(
                request: { _, _ in log.add("new") },
                ids: { log.all },
                update: { _, _, _ in },
                end: { id, _ in log.end(id) },
                areEnabled: { true })
            let controller = VoyageActivityController(activities: activities)
            controller.start(routeName: "R")
            await controller.settle()
            XCTAssertEqual(log.ended, ["old"])
            XCTAssertEqual(controller.activityID, "new")
            // A second route: the first one's activity ends, the new one stays.
            controller.end(.init(waypoint: "", distance: "", bearing: "", isFinished: true))
            controller.start(routeName: "S")
            await controller.settle()
            XCTAssertEqual(log.ended, ["old", "new"])
            XCTAssertEqual(log.all, ["new2"])
        }

        func testLiveActivitySendsChangesAtOnceAndOtherwiseEveryFiveSeconds() {
            typealias State = VoyageActivityAttributes.ContentState
            let base = State(waypoint: "WP2", distance: "0.4 nm", bearing: "090°T")
            var closer = base
            closer.distance = "0.3 nm"
            var alarmed = base
            alarmed.alarm = "GPS lost"
            let at = Date(timeIntervalSince1970: 100)
            let send = VoyageActivityController.shouldSend
            XCTAssertTrue(send(base, nil, at, at))
            XCTAssertFalse(send(base, base, at, at.addingTimeInterval(60)))
            XCTAssertFalse(send(closer, base, at, at.addingTimeInterval(4)))
            XCTAssertTrue(send(closer, base, at, at.addingTimeInterval(5)))
            XCTAssertTrue(send(alarmed, base, at, at.addingTimeInterval(1)))
            var fixed = base
            fixed.fixAt = at
            XCTAssertEqual(VoyageActivityController.staleDate(for: fixed), at.addingTimeInterval(15))
        }

        func testBearingsTrueOrMagnetic() {
            let date = Date(timeIntervalSince1970: 1_750_000_000)  // 2025
            XCTAssertEqual(
                RouteBearing.text(359.6, reference: .trueNorth, latitude: 10, longitude: -30, date: date).text, "000°T")
            let magnetic = RouteBearing.text(90, reference: .magnetic, latitude: 10, longitude: -30, date: date)
            XCTAssertTrue(magnetic.isMagnetic)
            let declination = MagneticDeclination.declination(latitude: 10, longitude: -30, date: date)!.degrees
            let expected = Int(MagneticDeclination.magnetic(fromTrue: 90, declination: declination).rounded()) % 360
            XCTAssertEqual(magnetic.text, String(format: "%03d°M", expected))
            // Near the north magnetic pole the compass is unreliable: true, and said so.
            let pole = RouteBearing.text(90, reference: .magnetic, latitude: 85.8, longitude: 139, date: date)
            XCTAssertFalse(pole.isMagnetic)
            XCTAssertEqual(pole.text, "090°T")
        }

        func testSettingsKeepTheirValuesAndDefaultWhatTheyCantRead() throws {
            var settings = RouteFollowSettings()
            settings.reference = .magnetic
            settings.alarms.offCourseLimit = 200
            settings.save(to: defaults)
            XCTAssertEqual(RouteFollowSettings.load(from: defaults), settings)
            defaults.set(Data(#"{"reference":"magnetic","future":1}"#.utf8), forKey: RouteFollowSettings.key)
            let partial = RouteFollowSettings.load(from: defaults)
            XCTAssertEqual(partial.reference, .magnetic)
            XCTAssertEqual(partial.alarms, RouteAlarms.Config())
            XCTAssertFalse(partial.speakAlarms)
        }
    }

    /// A stand-in for the system's Live Activities.
    private final class ActivityLog: @unchecked Sendable {
        private let lock = NSLock()
        private var live: [String]
        private var endedIDs: [String] = []
        private var count = 0

        init(existing: [String]) { live = existing }

        var all: [String] { lock.withLock { live } }
        var ended: [String] { lock.withLock { endedIDs } }

        func add(_ base: String) -> String {
            lock.withLock {
                count += 1
                let id = count == 1 ? base : "\(base)\(count)"
                live.append(id)
                return id
            }
        }

        func end(_ id: String) {
            lock.withLock {
                guard let index = live.firstIndex(of: id) else { return }
                live.remove(at: index)
                endedIDs.append(id)
            }
        }
    }
#endif
