import CoreLocation
import CoreMotion
import Foundation
import Synchronization
import WaterKit

// Sensor sources for the raw recorder. Each writes sensor-native timestamps straight to
// its RawStreamWriter (docs/formats.md) and never touches the main actor from a callback.

// MARK: Location

/// 1 Hz location via `CLLocationUpdate.liveUpdates(.fitness)`.
final class LocationSource: Sendable {
    private let writer: RawStreamWriter
    private let clock: RecorderClock
    private let notBefore: Double
    private let onFix: @Sendable (RawFormat.GPSLine) -> Void
    private let onIssue: @Sendable (ManOverboard.LocationIssue?) -> Void
    private let onNotInUse: @Sendable (Bool) -> Void
    private let task = Mutex<Task<Void, Never>?>(nil)

    /// `onFix` receives every line written, on a background task, for live analysis.
    /// `onIssue` receives Core Location's diagnostics (denied, restricted, approximate,
    /// unavailable, or nil when fine) whenever they change.
    /// `onNotInUse` receives whether fixes are held back because the app doesn't count as in
    /// use, whenever that changes.
    /// `notBefore`: a fix measured before this monotonic time is left out. A recovered
    /// session's gap ends there, and Core Location may start with a fix from inside it.
    init(
        writer: RawStreamWriter, clock: RecorderClock, notBefore: Double = -.infinity,
        onFix: @escaping @Sendable (RawFormat.GPSLine) -> Void = { _ in },
        onIssue: @escaping @Sendable (ManOverboard.LocationIssue?) -> Void = { _ in },
        onNotInUse: @escaping @Sendable (Bool) -> Void = { _ in }
    ) {
        self.writer = writer
        self.clock = clock
        self.notBefore = notBefore
        self.onFix = onFix
        self.onIssue = onIssue
        self.onNotInUse = onNotInUse
    }

    func start() {
        let writer = writer
        let clock = clock
        let notBefore = notBefore
        let onFix = onFix
        let onIssue = onIssue
        let onNotInUse = onNotInUse
        let newTask = Task.detached(priority: .userInitiated) {
            var lastIssue: ManOverboard.LocationIssue?
            var wasNotInUse = false
            do {
                for try await update in CLLocationUpdate.liveUpdates(.fitness) {
                    if Task.isCancelled { break }
                    let issue = ManOverboard.issue(from: update)
                    if issue != lastIssue {
                        lastIssue = issue
                        onIssue(issue)
                    }
                    if update.insufficientlyInUse != wasNotInUse {
                        wasNotInUse = update.insufficientlyInUse
                        onNotInUse(wasNotInUse)
                    }
                    guard let location = update.location, var line = Self.line(for: location) else { continue }
                    let mono = clock.sampleTime(unix: line.ts)
                    guard mono >= notBefore else { continue }
                    line.mono = mono
                    writer.append(line)
                    onFix(line)
                }
            } catch {
                print("LocationSource: updates ended: \(error)")
                onIssue(.unavailable)
            }
        }
        task.withLock { $0 = newTask }
    }

    @discardableResult
    func stop() -> Task<Void, Never>? {
        task.withLock { task in
            let stopped = task
            stopped?.cancel()
            task = nil
            return stopped
        }
    }

    /// CoreLocation reports invalid values as negative numbers; they are left out.
    static func line(for location: CLLocation) -> RawFormat.GPSLine? {
        guard location.horizontalAccuracy >= 0 else { return nil }
        func valid(_ value: Double) -> Double? { value >= 0 && value.isFinite ? value : nil }
        let hasAltitude = location.verticalAccuracy > 0
        return RawFormat.GPSLine(
            ts: location.timestamp.timeIntervalSince1970,
            lat: location.coordinate.latitude,
            lon: location.coordinate.longitude,
            alt: hasAltitude ? location.altitude : nil,
            hacc: location.horizontalAccuracy,
            vacc: hasAltitude ? location.verticalAccuracy : nil,
            spd: valid(location.speed),
            spdacc: valid(location.speedAccuracy),
            crs: valid(location.course),
            crsacc: valid(location.courseAccuracy))
    }
}

// MARK: Motion

/// Device motion at the requested rate (50 Hz, `SessionRecorder.motionRate`). Accelerations are converted from g to m/s².
@MainActor
final class MotionSource {
    private let manager = CMMotionManager()
    private let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "app.madegood.recorder.motion"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated
        return queue
    }()
    private let writer: RawStreamWriter
    private let clock: RawFormat.MonotonicClock
    private let onSample: @Sendable (RawFormat.MotionLine) -> Void

    /// `onSample` receives every line written, on the motion queue, for live analysis. Lines
    /// carry the sample time on the session's monotonic `clock`, never the uptime reading.
    init(
        writer: RawStreamWriter, clock: RawFormat.MonotonicClock,
        onSample: @escaping @Sendable (RawFormat.MotionLine) -> Void = { _ in }
    ) {
        self.writer = writer
        self.clock = clock
        self.onSample = onSample
    }

    var isAvailable: Bool { manager.isDeviceMotionAvailable }

    func start(rate: Double) {
        guard manager.isDeviceMotionAvailable else { return }
        manager.deviceMotionUpdateInterval = 1 / rate
        manager.startDeviceMotionUpdates(to: queue, withHandler: Self.handler(writer: writer, clock: clock, onSample: onSample))
    }

    func stop() {
        manager.stopDeviceMotionUpdates()
    }

    /// Returns once every update queued before it has been handled, so a sample already in
    /// flight at `stop()` has reached `onSample`.
    func drain() async {
        await withCheckedContinuation { continuation in
            queue.addBarrierBlock { continuation.resume() }
        }
    }

    /// Built outside the main actor so the closure is not main-actor isolated: CoreMotion
    /// calls it on `queue`.
    nonisolated private static func handler(
        writer: RawStreamWriter, clock: RawFormat.MonotonicClock,
        onSample: @escaping @Sendable (RawFormat.MotionLine) -> Void
    ) -> CMDeviceMotionHandler {
        { motion, _ in
            guard let motion else { return }
            let g = RawFormat.standardGravity
            let a = motion.userAcceleration
            let gravity = motion.gravity
            let r = motion.rotationRate
            let q = motion.attitude.quaternion
            let line = RawFormat.MotionLine(
                ts: clock.absolute(uptime: motion.timestamp),
                userAcceleration: Vector3(x: a.x * g, y: a.y * g, z: a.z * g),
                gravity: Vector3(x: gravity.x * g, y: gravity.y * g, z: gravity.z * g),
                rotationRate: Vector3(x: r.x, y: r.y, z: r.z),
                attitude: Quaternion(x: q.x, y: q.y, z: q.z, w: q.w))
            writer.append(line)
            onSample(line)
        }
    }
}

// MARK: Heading

/// Compass heading where the hardware has a magnetometer, written at about 1 Hz
/// (PLAN §4.2). With no heading filter CoreLocation delivers about 50 Hz; nothing reads
/// heading live, and the recording keeps one line per second (`RawFormat.HeadingThrottle`).
@MainActor
final class HeadingSource: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private let writer: RawStreamWriter
    nonisolated private let clock: RecorderClock
    private let throttle = Mutex(RawFormat.HeadingThrottle())

    init(writer: RawStreamWriter, clock: RecorderClock) {
        self.writer = writer
        self.clock = clock
        super.init()
        manager.delegate = self
        manager.headingFilter = kCLHeadingFilterNone
    }

    var isAvailable: Bool { CLLocationManager.headingAvailable() }

    func start() {
        guard CLLocationManager.headingAvailable() else { return }
        manager.startUpdatingHeading()
    }

    func stop() {
        manager.stopUpdatingHeading()
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateHeading heading: CLHeading) {
        guard heading.headingAccuracy >= 0 else { return }
        let ts = heading.timestamp.timeIntervalSince1970
        let mono = clock.sampleTime(unix: ts)
        guard throttle.withLock({ $0.admit(mono) }) else { return }
        writer.append(
            RawFormat.HeadingLine(
                ts: ts, mono: mono,
                mag: heading.magneticHeading,
                trueHeading: heading.trueHeading >= 0 ? heading.trueHeading : nil,
                acc: heading.headingAccuracy))
    }

    nonisolated func locationManagerShouldDisplayHeadingCalibration(_ manager: CLLocationManager) -> Bool {
        false
    }
}

/// The paired clock readings shared by sensor callbacks and recording events.
final class RecorderClock: Sendable {
    private struct State {
        var last: RawFormat.ClockAnchor
        var steps: [(before: RawFormat.ClockAnchor, after: RawFormat.ClockAnchor)] = []
    }

    let base: RawFormat.MonotonicClock
    private let state: Mutex<State>

    init(startedAt: Date, uptime: Double) {
        let unix = startedAt.timeIntervalSince1970
        base = .init(startUnix: unix, startUptime: uptime)
        state = Mutex(State(last: .init(unix: unix, mono: unix)))
    }

    /// A recovered session's clock, going on from `anchor` (`RecordingContinuation.resumed`)
    /// with the device uptime read at the same moment.
    init(resuming anchor: RawFormat.ClockAnchor, uptime: Double) {
        base = .init(startUnix: anchor.mono, startUptime: uptime)
        state = Mutex(State(last: anchor))
    }

    func readNow() -> RawFormat.ClockAnchor {
        state.withLock { observe(&$0) }
    }

    func sampleTime(unix: Double) -> Double {
        state.withLock { state in
            let receipt = observe(&state)
            return base.sampleTime(unix: unix, receivedAt: receipt, steps: state.steps)
        }
    }

    private func observe(_ state: inout State) -> RawFormat.ClockAnchor {
        let now = base.anchor(unix: Date().timeIntervalSince1970, uptime: ProcessInfo.processInfo.systemUptime)
        // Offsets normally vary by only the time between reading Date and uptime.
        // Remember the readings bracketing a step, including one first seen by a sensor.
        if abs((now.unix - state.last.unix) - (now.mono - state.last.mono)) > 0.5 {
            state.steps.append((before: state.last, after: now))
        }
        state.last = now
        return now
    }
}

/// The clock the windward mark's hold on the user's wind runs on: a `ContinuousClock`, which keeps counting while the device sleeps, in seconds from `origin`.
/// `RecorderClock` runs on the boot uptime, which stops while the device sleeps, and so do
/// session times (Sol re-checks of #306, bcb2d59 2 and 79f817e). Nothing else uses it: the
/// recording's times stay on the uptime clock.
struct HoldClock: Sendable {
    let origin: ContinuousClock.Instant

    init(origin: ContinuousClock.Instant = .now) {
        self.origin = origin
    }

    /// Seconds on this clock at `instant`.
    func seconds(at instant: ContinuousClock.Instant = .now) -> Double {
        let elapsed = origin.duration(to: instant)
        return Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) * 1e-18
    }

    /// The instant `seconds` s on this clock.
    func instant(_ seconds: Double) -> ContinuousClock.Instant {
        origin.advanced(by: .seconds(seconds))
    }
}
