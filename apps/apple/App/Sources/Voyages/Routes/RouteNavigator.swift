#if MADEGOOD_VOYAGES
    import Foundation
    import Observation
    import WaterKit

    /// Follows one route on the iPhone (docs/metrics.md, "Following a route"): WaterKit's
    /// `RouteFollower` and `RouteAlarms` fed with the active voyage leg's positions, a 1 s
    /// tick for stale readings and lost GPS, the alarms played below man overboard and the
    /// anchor alarm, and the next waypoint on a Live Activity. Times are Unix seconds. Not
    /// for navigation.
    @MainActor @Observable
    final class RouteNavigator {
        static let shared = RouteNavigator()

        /// The latest alarm, for the dashboard's banner.
        struct Banner: Equatable {
            var alarm: RouteAlarms.Alarm
            var text: String
            var at: Date
        }

        private(set) var routeID: UUID?
        private(set) var routeName = ""
        private(set) var waypoints: [Waypoint] = []
        /// The latest reading with its age now; the last one is kept once finished.
        private(set) var reading: RouteReading?
        /// The latest fix, for the boat on the chart.
        private(set) var position: GPSFix?
        private(set) var finishedAt: Date?
        private(set) var banner: Banner?
        private(set) var isGPSLost = false
        private(set) var isOffCourse = false
        var settings: RouteFollowSettings {
            didSet {
                settings.save(to: defaults)
                alarms?.config = settings.alarms
            }
        }

        var isFollowing: Bool { follower != nil }
        var activeIndex: Int { follower?.activeIndex ?? 0 }
        var isFinished: Bool { finishedAt != nil }

        private var follower: RouteFollower?
        private var alarms: RouteAlarms?
        private var tickTask: Task<Void, Never>?
        private let output: RouteAlarmOutput
        private let clock: () -> Date
        private let defaults: UserDefaults
        private let activity: VoyageActivityController?
        /// Where the watch's glance goes (`WatchRouteLink`): the glance, or nil once following
        /// stops, and whether it must go now (an alarm).
        private let watch: (@MainActor (RouteGlance?, _ urgent: Bool) -> Void)?
        /// One following of a route, for the watch.
        private var followID = UUID()
        private var lastAlarm: RouteGlance.Alarm?
        private var alarmSequence = 0
        /// An alarm was announced since the last publish: the watch hears now.
        private var urgent = false

        init(
            output: RouteAlarmOutput = RouteAlarmOutput(), clock: @escaping () -> Date = { Date() },
            defaults: UserDefaults = .standard, liveActivity: Bool = true,
            watch: (@MainActor (RouteGlance?, _ urgent: Bool) -> Void)? = { WatchRouteLink.shared.send($0, urgent: $1) }
        ) {
            self.output = output
            self.clock = clock
            self.defaults = defaults
            self.settings = RouteFollowSettings.load(from: defaults)
            self.activity = liveActivity ? VoyageActivityController() : nil
            self.watch = watch
        }

        // MARK: Following

        /// Follows `waypoints` of route `routeID` from the waypoint at `index`.
        func start(routeID: UUID, name: String, waypoints: [Waypoint], at index: Int = 0, tick: Bool = true) {
            guard let follower = RouteFollower(waypoints: waypoints, startingAt: index) else { return }
            stop()
            self.routeID = routeID
            self.routeName = name
            self.waypoints = waypoints
            self.follower = follower
            followID = UUID()
            lastAlarm = nil
            alarmSequence = 0
            alarms = RouteAlarms(config: settings.alarms, startedAt: now)
            remember()
            if tick { startTicking() }
            activity?.start(routeName: name)
            publish()
        }

        func stop() {
            tickTask?.cancel()
            tickTask = nil
            if follower != nil {
                activity?.end(state())
                watch?(nil, true)
            }
            follower = nil
            alarms = nil
            routeID = nil
            routeName = ""
            waypoints = []
            reading = nil
            position = nil
            finishedAt = nil
            banner = nil
            isGPSLost = false
            isOffCourse = false
            defaults.removeObject(forKey: Self.followingKey)
        }

        /// Makes the waypoint at `index` active; following resumes if it had finished.
        func select(_ index: Int) {
            guard follower != nil, waypoints.indices.contains(index) else { return }
            follower?.select(index)
            alarms?.restartLeg()
            finishedAt = nil
            remember()
            refresh()
        }

        /// Measures the cross-track error from the next fix.
        func restartLeg() {
            follower?.restartLeg()
            alarms?.restartLeg()
            refresh()
        }

        /// A position of the active leg that `VoyageStore` accepted.
        func ingest(_ position: VoyagePosition) {
            ingest(
                GPSFix(
                    t: position.timestamp, latitude: position.latitude, longitude: position.longitude,
                    horizontalAccuracy: position.horizontalAccuracy, speed: position.speed, course: position.course))
        }

        func ingest(_ fix: GPSFix) {
            guard var follower, var alarms, !follower.isFinished else { return }
            let arrived = follower.ingest(fix)
            self.follower = follower
            position = fix
            if follower.isFinished { finishedAt = clock() }
            let due = alarms.fix(follower.reading(at: fix.t) ?? follower.latest, arrivals: arrived, at: fix.t)
            self.alarms = alarms
            if follower.isFinished {
                // A finished route is not followed again after a relaunch (review of #384).
                defaults.removeObject(forKey: Self.followingKey)
            } else if !arrived.isEmpty {
                remember()
            }
            announce(due)
            refresh()
        }

        /// Once a second while following: the reading's age, lost GPS and repeats.
        func tick() {
            guard var alarms, let follower, !follower.isFinished else { return }
            let due = alarms.tick(at: now)
            self.alarms = alarms
            announce(due)
            refresh()
        }

        /// The bearing of `reading` as the settings show it, magnetic at the boat's position.
        func bearing(of reading: RouteReading) -> RouteBearing.Shown? {
            guard let bearing = reading.bearing else { return nil }
            let place =
                position.map { ($0.latitude, $0.longitude) } ?? (reading.waypoint.latitude, reading.waypoint.longitude)
            return RouteBearing.text(
                bearing, reference: settings.reference, latitude: place.0, longitude: place.1, date: clock())
        }

        // MARK: Restore

        /// The route and waypoint being followed, kept so a relaunch during a leg follows on.
        private static let followingKey = "routes.following"

        private func remember() {
            guard let routeID else { return }
            defaults.set(["route": routeID.uuidString, "index": activeIndex], forKey: Self.followingKey)
        }

        /// Follows on after a relaunch, if a route was being followed and still exists.
        func restore(from library: RouteLibrary) {
            guard follower == nil,
                let saved = defaults.dictionary(forKey: Self.followingKey),
                let id = (saved["route"] as? String).flatMap(UUID.init(uuidString:)),
                let route = library.route(id)
            else { return }
            let waypoints = library.waypoints(of: id)
            let index = min(max(saved["index"] as? Int ?? 0, 0), max(waypoints.count - 1, 0))
            start(routeID: id, name: route.name, waypoints: waypoints, at: index)
        }

        // MARK: Private

        private var now: Double { clock().timeIntervalSince1970 }

        private func startTicking() {
            tickTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled else { return }
                    self?.tick()
                }
            }
        }

        private func announce(_ due: [RouteAlarms.Alarm]) {
            guard let first = due.first else { return }
            let unit = UserSettings.display(for: .sailing).distance
            banner = Banner(alarm: first, text: first.sentence(unit: unit), at: clock())
            output.announce(first, unit: unit, speak: settings.speakAlarms)
            if let kind = Self.watchKind(of: first), !output.isAnchorAlarmActive() {
                alarmSequence += 1
                lastAlarm = RouteGlance.Alarm(
                    kind: kind, sequence: alarmSequence, text: first.sentence(unit: unit), at: now)
            }
            urgent = true
        }

        /// Updates what the screens show, and the Live Activity.
        private func refresh() {
            guard let follower else { return }
            if let current = follower.reading(at: now) { reading = current }
            isGPSLost = alarms?.isGPSLost ?? false
            isOffCourse = alarms?.isOffCourse ?? false
            publish()
        }

        private func publish() {
            activity?.update(state())
            watch?(glance(), urgent)
            urgent = false
        }

        /// The alarms the watch plays a haptic for: the all-clears have none, as here.
        private static func watchKind(of alarm: RouteAlarms.Alarm) -> RouteGlance.Alarm.Kind? {
            switch alarm {
            case .gpsLost: .gpsLost
            case .offCourse: .offCourse
            case .arrival: .arrival
            case .routeEnd: .routeEnd
            case .gpsRestored, .backOnCourse: nil
            }
        }

        /// The watch's glance (#381), or nil when not following.
        func glance() -> RouteGlance? {
            guard let follower else { return nil }
            let finished = isFinished || follower.isFinished
            let index = finished ? max(waypoints.count - 1, 0) : activeIndex
            let waypoint = reading.map(\.waypoint) ?? (waypoints.indices.contains(index) ? waypoints[index] : nil)
            var glance = RouteGlance(
                followID: followID, routeName: routeName, waypointName: waypoint?.name ?? "",
                waypointNumber: min(max(1, index + 1), max(1, waypoints.count)), waypointCount: max(1, waypoints.count),
                isGPSLost: isGPSLost, isOffCourse: isOffCourse, isFinished: finished, alarm: lastAlarm)
            if let reading, !finished {
                glance.waypointNumber = min(reading.waypointIndex + 1, glance.waypointCount)
                glance.bearing = bearing(of: reading)?.text
                glance.distance = reading.distance
                glance.crossTrack = reading.crossTrack.map(abs)
                glance.steer = reading.steer
                glance.eta = reading.waypointArrivalTime
                glance.fixAt = reading.t
                glance.isStale = reading.isStale
            }
            return glance
        }

        /// The Live Activity's content.
        func state() -> VoyageActivityAttributes.ContentState {
            let display = UserSettings.display(for: .sailing)
            let date = clock()
            if isFinished || follower?.isFinished == true {
                return VoyageActivityAttributes.ContentState(
                    waypoint: waypoints.last?.name ?? "", distance: "", bearing: "", isFinished: true)
            }
            guard let reading else {
                let next = waypoints.indices.contains(activeIndex) ? waypoints[activeIndex].name : ""
                return .init(waypoint: next, distance: "–", bearing: "–", alarm: isGPSLost ? "GPS lost" : nil)
            }
            let bearing = self.bearing(of: reading)?.text
            var alarm: String?
            if isGPSLost {
                alarm = "GPS lost"
            } else if isOffCourse, let crossTrack = reading.crossTrack {
                alarm = "Off course · \(display.distance.display(abs(crossTrack)).text)"
            }
            return .init(
                waypoint: reading.waypoint.name, distance: display.distance.display(reading.distance).text,
                bearing: bearing ?? "–",
                // From the fix's time, so it holds still while no new fix comes (review of #384).
                eta: reading.waypointArrivalTime.map { Date(timeIntervalSince1970: $0) },
                alarm: alarm, fixAt: Date(timeIntervalSince1970: reading.t))
        }
    }

    /// Where route alarms go: one haptic through `HapticGate` (routine, so man overboard and
    /// its guard window drop it) and, if on, the sentence through `CueSpeaker` (which holds
    /// it for man overboard, a countdown and the anchor alarm). Nothing plays while the
    /// anchor alarm is due or sounding.
    struct RouteAlarmOutput {
        var playHaptic: @MainActor (Haptics.Event) -> Bool = { Haptics.play($0) }
        var speak: @MainActor (String) -> Bool = { CueSpeaker.shared.speak($0) }
        var isAnchorAlarmActive: @MainActor () -> Bool = { AnchorWatch.shared.ownsAudio }

        /// Plays `alarm`, the most urgent of an update: only one, so a second haptic never
        /// cuts off the first. The all-clears have no haptic.
        @MainActor
        func announce(_ alarm: RouteAlarms.Alarm, unit: DistanceUnit, speak: Bool) {
            guard !isAnchorAlarmActive() else { return }
            switch alarm {
            case .gpsLost, .offCourse: _ = playHaptic(.routeWarning)
            case .arrival, .routeEnd: _ = playHaptic(.routeArrival)
            case .gpsRestored, .backOnCourse: break
            }
            if speak { _ = self.speak(alarm.sentence(unit: unit)) }
        }
    }
#endif
