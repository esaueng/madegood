#if DEBUG && MADEGOOD_VOYAGES
    import Foundation
    import WaterKit

    /// UI tests and screenshots (`-demoFollow`, Debug builds): follows a synthetic route in
    /// open water with a replayed track and no location access. The boat reaches the first
    /// waypoint, leaves the leg 150 m to the north for 7 s (off course), comes back, reaches
    /// the second waypoint, loses GPS for 20 s and finishes at the third. One fix every 0.5 s
    /// on the real clock, each moving the boat 15 to 25 m, so it runs in about a minute.
    @MainActor
    enum RouteFollowDemo {
        static let launchArgument = "-demoFollow"
        static let routeName = "Demo follow"
        private static var task: Task<Void, Never>?

        /// 1 km east, then 600 m north, from 10°N 30°W.
        static var points: [(Double, Double)] {
            let first = (10.0, -30.0)
            let second = Geo.destination(lat: first.0, lon: first.1, bearing: 90, distance: 1000)
            let third = Geo.destination(lat: second.lat, lon: second.lon, bearing: 0, distance: 600)
            return [first, (second.lat, second.lon), (third.lat, third.lon)]
        }

        enum Move {
            /// `count` fixes `step` m apart on `course`, degrees true.
            case course(Double, step: Double, count: Int)
            /// Up to `count` fixes `step` m apart toward the waypoint at `index`.
            case toward(Int, step: Double, count: Int)
            /// No fix for this long, s.
            case pause(Double)
        }

        static let moves: [Move] = [
            .course(90, step: 25, count: 12),  // from 300 m west to the first waypoint
            .course(90, step: 25, count: 8),
            .course(0, step: 25, count: 6),  // 150 m north of the leg
            .course(90, step: 15, count: 14),  // 7 s off course
            .course(180, step: 25, count: 6),  // back onto the leg
            .course(90, step: 25, count: 20),  // inside the second waypoint's radius
            .toward(2, step: 25, count: 8),
            .pause(20),  // lost GPS after 10 s, for 10 s
            .toward(2, step: 25, count: 40),
        ]

        static func startIfRequested(library: RouteLibrary, navigator: RouteNavigator) {
            guard ProcessInfo.processInfo.arguments.contains(launchArgument), task == nil else { return }
            library.open()
            guard let route = library.seedRoute(named: routeName, at: points) else { return }
            let waypoints = library.waypoints(of: route.id)
            navigator.start(routeID: route.id, name: route.name, waypoints: waypoints)
            let start = Geo.destination(lat: points[0].0, lon: points[0].1, bearing: 270, distance: 300)
            task = Task {
                await replay(from: (start.lat, start.lon), waypoints: waypoints, routeID: route.id, navigator)
            }
        }

        private static func replay(
            from start: (Double, Double), waypoints: [Waypoint], routeID: UUID, _ navigator: RouteNavigator
        ) async {
            var position = start
            for move in moves {
                switch move {
                case .pause(let seconds):
                    try? await Task.sleep(for: .seconds(seconds))
                case .course(let course, let step, let count):
                    for _ in 0..<count {
                        guard navigator.routeID == routeID, !navigator.isFinished else { return }
                        position = fix(from: position, course: course, step: step, navigator)
                        try? await Task.sleep(for: .milliseconds(500))
                    }
                case .toward(let index, let step, let count):
                    for _ in 0..<count {
                        guard navigator.routeID == routeID, !navigator.isFinished else { return }
                        let target = waypoints[index]
                        let course = Geo.bearing(
                            lat1: position.0, lon1: position.1, lat2: target.latitude, lon2: target.longitude)
                        position = fix(from: position, course: course, step: step, navigator)
                        try? await Task.sleep(for: .milliseconds(500))
                    }
                }
            }
        }

        /// Moves `step` m on `course` and hands the navigator a fix there, now, at a Doppler
        /// speed of 5 m/s.
        private static func fix(
            from position: (Double, Double), course: Double, step: Double, _ navigator: RouteNavigator
        ) -> (Double, Double) {
            let next = Geo.destination(lat: position.0, lon: position.1, bearing: course, distance: step)
            navigator.ingest(
                GPSFix(
                    t: Date().timeIntervalSince1970, latitude: next.lat, longitude: next.lon, horizontalAccuracy: 5,
                    speed: 5, course: course))
            return (next.lat, next.lon)
        }
    }
#endif
