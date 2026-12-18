#if DEBUG && MADEGOOD_VOYAGES
    import Foundation
    import WaterKit

    /// UI tests (`-demoVoyageAuto`, Debug builds): a scripted departure and arrival in
    /// place of Core Location, so a voyage's legs start and end by themselves without
    /// location access. Fixes are 5 s apart on their own clock, which ends before the
    /// script starts (a leg can't hold a fix from the future), and arrive every 0.1 s, so
    /// the 10-minute arrival hold passes in about 15 s. From 10°N 30°W: moored for 2
    /// minutes, 1.2 km east at 3 m/s, stopped for 11 minutes, then moored.
    enum VoyageAutoDemo {
        static let launchArgument = "-demoVoyageAuto"
        static let interval = Duration.milliseconds(100)
        static let step = 5.0

        static var isRequested: Bool { ProcessInfo.processInfo.arguments.contains(launchArgument) }

        /// Each stretch's number of fixes and Doppler speed (m/s), all on a course of 90°.
        private static let stretches: [(count: Int, speed: Double)] = [(24, 0.05), (80, 3), (130, 0.1), (30, 0)]

        static func fixes(endingBefore now: TimeInterval) -> [VoyagePosition] {
            let total = stretches.reduce(0) { $0 + $1.count }
            var time = now - Double(total + 1) * step
            var east = 0.0
            var fixes: [VoyagePosition] = []
            for (count, speed) in stretches {
                for _ in 0..<count {
                    time += step
                    if speed >= 1 { east += speed * step }
                    let point = Geo.destination(lat: 10, lon: -30, bearing: 90, distance: east)
                    fixes.append(
                        VoyagePosition(
                            timestamp: time, latitude: point.lat, longitude: point.lon, horizontalAccuracy: 5,
                            speed: speed, course: 90))
                }
            }
            return fixes
        }
    }
#endif
