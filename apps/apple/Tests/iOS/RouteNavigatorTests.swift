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
        /// What the navigator sent the watch: the glance, or nil once following stopped, and
        /// whether it was urgent.
        private var watch: [(glance: RouteGlance?, urgent: Bool)] = []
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
                output: output, clock: { [unowned self] in now }, defaults: defaults, liveActivity: false,
                watch: { [unowned self] in watch.append(($0, $1)) })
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
        /// never the one started while it runs. The fake holds the cleanup inside its list
        /// call until the new activity is registered, so the order is forced, not left to
        /// scheduling.
        func testLaunchCleanupSparesTheActivityStartedWhileItRuns() async {
            let log = ActivityLog(existing: ["old"])
            let controller = VoyageActivityController(activities: log.activities)
            await log.waitUntilListing()
            controller.start(routeName: "R")
            log.finishListing()
            await controller.settle()
            XCTAssertEqual(log.ended, ["old"])
            XCTAssertEqual(controller.activityID, "new")
            XCTAssertEqual(log.all, ["new"])
        }

        /// A cleanup that finds an activity whose own end is queued leaves it to that end,
        /// with its final state.
        func testCleanupLeavesAnEndingActivityToItsOwnEnd() async {
            let log = ActivityLog(existing: ["old"])
            let controller = VoyageActivityController(activities: log.activities)
            await log.waitUntilListing()
            controller.start(routeName: "R")
            controller.end(.init(waypoint: "WP2", distance: "", bearing: "", isFinished: true))
            log.finishListing()
            await controller.settle()
            XCTAssertEqual(log.ended, ["old", "new"])
            XCTAssertEqual(log.finalStates, ["new": true])
            XCTAssertEqual(log.all, [])
        }

        /// A second route: the first one's activity ends with its final state, the new one stays.
        func testASecondRouteEndsOnlyTheFirstActivity() async {
            let log = ActivityLog(existing: [], holdsListing: false)
            let controller = VoyageActivityController(activities: log.activities)
            controller.start(routeName: "R")
            controller.end(.init(waypoint: "", distance: "", bearing: "", isFinished: true))
            controller.start(routeName: "S")
            await controller.settle()
            XCTAssertEqual(log.ended, ["new"])
            XCTAssertEqual(log.all, ["new2"])
            XCTAssertEqual(controller.activityID, "new2")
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

        // MARK: The watch's glance (#381)

        func testWatchGlanceHasTheNextWaypointBearingAndOffCourseAlarm() throws {
            let navigator = makeNavigator(speak: false)
            navigator.start(routeID: UUID(), name: "R", waypoints: [wp1, wp2], at: 1, tick: false)
            navigator.ingest(fix(east: 0, north: 0))
            let onLeg = try XCTUnwrap(watch.last?.glance)
            XCTAssertEqual(onLeg.routeName, "R")
            XCTAssertEqual(onLeg.waypointName, "WP2")
            XCTAssertEqual(onLeg.waypointNumber, 2)
            XCTAssertEqual(onLeg.waypointCount, 2)
            XCTAssertEqual(onLeg.bearing, "090°T")
            XCTAssertEqual(try XCTUnwrap(onLeg.distance), 1096, accuracy: 5)
            XCTAssertEqual(onLeg.fixAt, now.timeIntervalSince1970)
            XCTAssertNil(onLeg.alarm)
            XCTAssertFalse(onLeg.isOffCourse)
            watch = []
            for east in stride(from: 10.0, through: 60, by: 10) {
                step()
                navigator.ingest(fix(east: east, north: 150))
            }
            XCTAssertEqual(haptics, [.routeWarning])
            // The alarm goes at once; the updates around it may wait.
            let alarmed = try XCTUnwrap(watch.first { $0.glance?.alarm != nil })
            XCTAssertTrue(alarmed.urgent)
            XCTAssertEqual(watch.filter(\.urgent).count, 1)
            let offCourse = try XCTUnwrap(watch.last?.glance)
            XCTAssertTrue(offCourse.isOffCourse)
            XCTAssertEqual(offCourse.steer, .starboard)
            XCTAssertEqual(try XCTUnwrap(offCourse.crossTrack), 150, accuracy: 2)
            XCTAssertEqual(offCourse.eta, navigator.reading?.waypointArrivalTime)
            XCTAssertNotNil(offCourse.eta)
            let alarm = try XCTUnwrap(offCourse.alarm)
            XCTAssertEqual(alarm.kind, .offCourse)
            XCTAssertEqual(alarm.sequence, 1)
            XCTAssertEqual(alarm.haptic, .routeWarning)
            XCTAssertTrue(alarm.text.hasSuffix("Steer starboard."), alarm.text)
            XCTAssertEqual(offCourse.followID, onLeg.followID)
            // Back on the leg: the all-clear plays nothing on the watch and keeps the sequence.
            step()
            navigator.ingest(fix(east: 70, north: 0))
            let back = try XCTUnwrap(watch.last?.glance)
            XCTAssertFalse(back.isOffCourse)
            XCTAssertEqual(back.alarm?.sequence, 1)
        }

        /// The anchor alarm holds route alarms on the phone; the watch gets none to play either.
        func testWatchGlanceCarriesNoAlarmHeldForTheAnchorAlarm() {
            let navigator = makeNavigator(speak: false)
            navigator.start(routeID: UUID(), name: "R", waypoints: [wp1, wp2], tick: false)
            navigator.ingest(fix(east: -500, north: 0))
            anchorAlarm = true
            step(10)
            navigator.tick()
            XCTAssertEqual(watch.last?.glance?.isGPSLost, true)
            XCTAssertNil(watch.last?.glance?.alarm)
            anchorAlarm = false
            step(60)
            navigator.tick()
            XCTAssertEqual(watch.last?.glance?.alarm?.kind, .gpsLost)
            XCTAssertEqual(watch.last?.urgent, true)
        }

        func testWatchGlanceFinishesEndsOnStopAndRestartsTheSequence() throws {
            let navigator = makeNavigator(speak: false)
            navigator.start(routeID: UUID(), name: "R", waypoints: [wp1, wp2], at: 1, tick: false)
            navigator.ingest(fix(east: 0, north: 0))
            let first = try XCTUnwrap(watch.last?.glance?.followID)
            step()
            navigator.ingest(fix(east: 1000, north: 0))
            let finished = try XCTUnwrap(watch.last?.glance)
            XCTAssertTrue(finished.isFinished)
            XCTAssertEqual(finished.alarm?.kind, .routeEnd)
            XCTAssertEqual(finished.alarm?.haptic, .routeArrival)
            XCTAssertNil(finished.distance)
            navigator.stop()
            XCTAssertNil(watch.last?.glance)
            XCTAssertEqual(watch.last?.urgent, true)
            XCTAssertNil(navigator.glance())
            navigator.start(routeID: UUID(), name: "R", waypoints: [wp1, wp2], at: 1, tick: false)
            navigator.ingest(fix(east: 0, north: 0))
            let second = try XCTUnwrap(watch.last?.glance)
            XCTAssertNotEqual(second.followID, first)
            XCTAssertNil(second.alarm)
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

    /// A stand-in for the system's Live Activities. Its first list call can be held until
    /// `finishListing()`, to force a cleanup to list after an activity starts.
    private final class ActivityLog: @unchecked Sendable {
        private let lock = NSLock()
        private var live: [String]
        private var endedIDs: [String] = []
        /// Whether each ended activity got a final state.
        private var finals: [String: Bool] = [:]
        private var count = 0
        private var holdsListing: Bool
        private var listingEntered: CheckedContinuation<Void, Never>?
        private var hasEntered = false
        private var listingRelease: CheckedContinuation<Void, Never>?
        private var isReleased = false

        init(existing: [String], holdsListing: Bool = true) {
            live = existing
            self.holdsListing = holdsListing
        }

        var all: [String] { lock.withLock { live } }
        var ended: [String] { lock.withLock { endedIDs } }
        var finalStates: [String: Bool] {
            lock.withLock { finals.filter { !$0.key.hasPrefix("old") } }
        }

        var activities: VoyageActivityController.Activities {
            VoyageActivityController.Activities(
                request: { [self] _, _ in add("new") },
                ids: { [self] in await list() },
                update: { _, _, _ in },
                end: { [self] id, state in end(id, final: state != nil) },
                areEnabled: { true })
        }

        /// Waits until a cleanup is inside its list call.
        func waitUntilListing() async {
            await withCheckedContinuation { continuation in
                let ready = lock.withLock {
                    if hasEntered { return true }
                    listingEntered = continuation
                    return false
                }
                if ready { continuation.resume() }
            }
        }

        func finishListing() {
            let waiting = lock.withLock {
                isReleased = true
                defer { listingRelease = nil }
                return listingRelease
            }
            waiting?.resume()
        }

        private func list() async -> [String] {
            let hold = lock.withLock {
                let first = holdsListing
                holdsListing = false
                return first
            }
            if hold {
                await withCheckedContinuation { continuation in
                    let (entered, released) = lock.withLock {
                        hasEntered = true
                        defer { listingEntered = nil }
                        if !isReleased { listingRelease = continuation }
                        return (listingEntered, isReleased)
                    }
                    entered?.resume()
                    if released { continuation.resume() }
                }
            }
            return all
        }

        private func add(_ base: String) -> String {
            lock.withLock {
                count += 1
                let id = count == 1 ? base : "\(base)\(count)"
                live.append(id)
                return id
            }
        }

        private func end(_ id: String, final: Bool) {
            lock.withLock {
                // Every call, so a second end of one activity shows in `ended`.
                endedIDs.append(id)
                finals[id] = final
                live.removeAll { $0 == id }
            }
        }
    }
#endif
