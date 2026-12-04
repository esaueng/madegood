import Foundation

@testable import WaterKit

/// Synthetic non-paddling wrist motion for the activity tests: a boat rolling in swell or
/// chop, and walking with the boat (arm swing plus a jolt at each foot strike).
enum ActivityMotion {
    /// Swell: the wrist rolls with the boat at `frequency`, peak `rotation` rad/s, and heaves
    /// with peak `heave` m/s² along gravity, plus sensor noise.
    static func swell(
        from start: Double, duration: Double, frequency: Double, rotation: Double, heave: Double,
        rate: Double = 50, seed: UInt64 = 7
    ) -> [MotionSample] {
        var random = SplitMix64(seed: seed)
        let pose = PaddleMotionSimulator.pose(side: 0)
        var samples: [MotionSample] = []
        var t = start
        while t < start + duration {
            let angle = 2 * Double.pi * frequency * (t - start)
            let rot = PaddleMotionSimulator.apply(pose, [rotation * sin(angle), 0.3 * rotation * sin(angle + 1), 0])
            let g = PaddleMotionSimulator.apply(pose, [0, 0, -RawFormat.standardGravity])
            let down = PaddleMotionSimulator.apply(pose, [0, 0, -1])
            let a = heave * cos(angle)
            samples.append(
                MotionSample(
                    t: t,
                    userAcceleration: Vector3(
                        x: a * down[0] + random.gaussian() * 0.2, y: a * down[1] + random.gaussian() * 0.2,
                        z: a * down[2] + random.gaussian() * 0.2),
                    gravity: Vector3(x: g[0], y: g[1], z: g[2]),
                    rotationRate: Vector3(
                        x: rot[0] + random.gaussian() * 0.05, y: rot[1] + random.gaussian() * 0.05,
                        z: rot[2] + random.gaussian() * 0.05),
                    attitude: .identity))
            t += 1 / rate
        }
        return samples
    }

    /// Walking at `cadence` steps per second: the arm swings once per two steps (peak
    /// `swing` rad/s and `swingAcceleration` m/s²), and each foot strike is a 80 ms jolt of
    /// peak `strike` m/s² along gravity. `gaps`, when given, sets the intervals between
    /// strikes in turn (the last repeating) instead of the cadence.
    static func walking(
        from start: Double, duration: Double, cadence: Double = 1.8, swing: Double = 1.5,
        swingAcceleration: Double = 3, strike: Double = 4, strikeWidth: Double = 0.08, rate: Double = 50,
        seed: UInt64 = 11, gaps: [Double]? = nil
    ) -> (samples: [MotionSample], strikes: [Double]) {
        var random = SplitMix64(seed: seed)
        let pose = PaddleMotionSimulator.pose(side: 0)
        var samples: [MotionSample] = []
        var strikes: [Double] = []
        var next = start + 0.2
        while next < start + duration {
            if let gaps {
                next += gaps[min(strikes.count, gaps.count - 1)]
                strikes.append(next - gaps[min(strikes.count, gaps.count - 1)])
                continue
            }
            strikes.append(next)
            next += 1 / cadence * (1 + 0.03 * random.uniform(-1, 1))
        }
        var t = start
        var index = 0
        while t < start + duration {
            while index + 1 < strikes.count, strikes[index + 1] <= t { index += 1 }
            let since = t - strikes[index]
            let jolt = since >= 0 && since < strikeWidth ? strike * sin(.pi * since / strikeWidth) : 0
            let angle = 2 * Double.pi * cadence / 2 * (t - start)
            let rot = PaddleMotionSimulator.apply(pose, [swing * sin(angle), 0.2 * swing * cos(angle), 0])
            let down = PaddleMotionSimulator.apply(pose, [0, 0, -1])
            let forward = PaddleMotionSimulator.apply(pose, [0, 1, 0])
            let g = down.map { $0 * RawFormat.standardGravity }
            let swingA = swingAcceleration * sin(angle + 0.5)
            let a = (0..<3).map { -jolt * down[$0] + swingA * forward[$0] + random.gaussian() * 0.3 }
            samples.append(
                MotionSample(
                    t: t, userAcceleration: Vector3(x: a[0], y: a[1], z: a[2]),
                    gravity: Vector3(x: g[0], y: g[1], z: g[2]),
                    rotationRate: Vector3(
                        x: rot[0] + random.gaussian() * 0.05, y: rot[1] + random.gaussian() * 0.05,
                        z: rot[2] + random.gaussian() * 0.05),
                    attitude: .identity))
            t += 1 / rate
        }
        return (samples, strikes)
    }
}

extension RawSession {
    /// A synthetic recording: 1 Hz fixes east at `speed(t)` (positions agree with it), plus
    /// motion (cut at the last fix, as a real recording's motion ends at its stop) and heart
    /// rate.
    static func synthetic(
        sport: Sport, duration: Int, speed: @escaping @Sendable (Double) -> Double, motion: [MotionSample],
        hr: [HRSample] = [], events: [SessionEvent] = []
    ) -> RawSession {
        var along = 0.0
        let fixes = (0..<duration).map { second -> GPSFix in
            let t = Double(second)
            if second > 0 { along += speed(t - 1) }
            let point = Geo.destination(lat: 10, lon: -30, bearing: 90, distance: along)
            return GPSFix(
                t: t, latitude: point.lat, longitude: point.lon, horizontalAccuracy: 5, speed: speed(t), course: 90)
        }
        let startUnix = 946_684_800.0
        let meta = RawFormat.Meta(
            sessionId: UUID(), sport: sport, startedAt: startUnix, endedAt: startUnix + Double(duration),
            device: .init(kind: "watch", model: "Watch0,0", os: "watchOS 26.0"), app: .init(version: "0", build: "0"),
            requestedRates: [:])
        return RawSession(
            meta: meta, gps: fixes, motion: motion.filter { $0.t < Double(duration - 1) }.sorted { $0.t < $1.t },
            hr: hr,
            events: events)
    }
}

/// Builds a recording's motion part by part, each starting where the last ended.
struct MotionScene {
    var sport: Sport
    var rate = 50.0
    var motion: [MotionSample] = []
    /// True wrist cycles of the paddling parts.
    var cycleTimes: [Double] = []
    var strikes: [Double] = []
    private var seed: UInt64 = 1

    init(sport: Sport) { self.sport = sport }

    var end: Double { motion.last.map { $0.t + 1 / rate } ?? 0 }
    var strokesPerCycle: Int { sport == .kayak ? 2 : 1 }

    /// Paddling at `strokeRate`; `amplitude` scales the simulator's wrist motion.
    mutating func paddle(_ seconds: Double, strokeRate: Double = 60, amplitude: Double = 1) {
        seed += 1
        var simulator = PaddleMotionSimulator(
            sport: sport, segments: [.init(duration: seconds, strokeRate: strokeRate)])
        simulator.sampleRate = rate
        simulator.startTime = end
        simulator.seed = seed
        simulator.rotationAmplitude *= amplitude
        simulator.accelerationAmplitude *= amplitude
        let output = simulator.generate()
        motion += output.samples
        cycleTimes += output.cycleTimes
    }

    /// Sensor noise only: the wrist still.
    mutating func rest(_ seconds: Double) {
        seed += 1
        var simulator = PaddleMotionSimulator(sport: sport, segments: [.init(duration: seconds, strokeRate: 0)])
        simulator.sampleRate = rate
        simulator.startTime = end
        simulator.seed = seed
        motion += simulator.generate().samples
    }

    mutating func swell(_ seconds: Double, frequency: Double, rotation: Double, heave: Double) {
        seed += 1
        motion += ActivityMotion.swell(
            from: end, duration: seconds, frequency: frequency, rotation: rotation, heave: heave, rate: rate, seed: seed
        )
    }

    mutating func walk(
        _ seconds: Double, cadence: Double = 1.8, swing: Double = 1.5, strike: Double = 4, gaps: [Double]? = nil
    ) {
        seed += 1
        let walk = ActivityMotion.walking(
            from: end, duration: seconds, cadence: cadence, swing: swing, strike: strike, rate: rate, seed: seed,
            gaps: gaps)
        motion += walk.samples
        strikes += walk.strikes
    }

    /// Adds a jolt like a foot strike (80 ms, peak `strike` m/s² along gravity) to the motion
    /// at each of `times`: the paddle knocking the boat.
    mutating func knock(at times: [Double], strike: Double = 4, width: Double = 0.08) {
        for index in motion.indices {
            let t = motion[index].t
            guard let time = times.last(where: { $0 <= t }), t - time < width else { continue }
            let jolt = strike * sin(.pi * (t - time) / width)
            let g = motion[index].gravity
            let norm = (g.x * g.x + g.y * g.y + g.z * g.z).squareRoot()
            guard norm > 0 else { continue }
            let a = motion[index].userAcceleration
            motion[index].userAcceleration = Vector3(
                x: a.x - jolt * g.x / norm, y: a.y - jolt * g.y / norm, z: a.z - jolt * g.z / norm)
        }
    }

    func trueStrokes(in range: Range<Double>) -> Int {
        cycleTimes.filter { range.contains($0) }.count * strokesPerCycle
    }
}
