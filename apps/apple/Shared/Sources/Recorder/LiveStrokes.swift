import Foundation
import Synchronization
import WaterKit

/// The live paddle-stroke detector for kayak, canoe and SUP. Motion arrives on the motion
/// queue at the sensor rate, so the detector lives behind a lock there; the recorder reads
/// a snapshot about once a second on the main actor.
///
/// Detection runs on the session's monotonic clock (the motion lines' clock), never the
/// wall clock, so a system clock change cannot make the rate look stale.
///
/// The count is of strokes in moving time, as session detail counts them: cycles
/// `StrokeGate` leaves out (swell, chop) never count, and strokes in the engine's
/// auto-pauses, vehicle legs and portages are left out. Those are dated back when they are
/// confirmed, so the count can step down (and back up after an auto-resume), as distance
/// does. The engine and stroke detector both use elapsed time on the monotonic clock.
///
/// It also builds the motion evidence for moving time (`PaddlingActivity`: steady stroke
/// rhythms and foot strikes), which the recorder hands to the engine before each fix
/// (`takeActivity`), as session detail hands the replay the whole recording's.
final class LiveStrokes: Sendable {
    private struct State {
        var builder: PaddlingActivity.Builder
        /// How much of the builder's evidence has been handed to the engine.
        var handed = (cycles: 0, steps: 0)
        /// The latest motion sample, to close its bin at the end.
        var lastSample: MotionSample?
    }

    private let state: Mutex<State>
    /// The monotonic clock at the session start: a motion time minus this is session time.
    private let startMono: Double
    private let now: @Sendable () -> Double

    /// `now` returns the monotonic clock's current time (absolute, Unix s).
    init(sport: Sport, startMono: Double, now: @escaping @Sendable () -> Double) {
        state = Mutex(State(builder: PaddlingActivity.Builder(sport: sport)))
        self.startMono = startMono
        self.now = now
    }

    convenience init(sport: Sport, clock: RawFormat.MonotonicClock) {
        self.init(sport: sport, startMono: clock.startUnix) {
            clock.absolute(uptime: ProcessInfo.processInfo.systemUptime)
        }
    }

    func ingest(_ line: RawFormat.MotionLine) {
        let sample = MotionSample(
            t: line.ts - startMono,
            userAcceleration: Vector3(x: line.ax, y: line.ay, z: line.az),
            gravity: Vector3(x: line.gx, y: line.gy, z: line.gz),
            rotationRate: Vector3(x: line.rx, y: line.ry, z: line.rz),
            attitude: Quaternion(x: line.qx, y: line.qy, z: line.qz, w: line.qw))
        ingest(sample)
    }

    /// A sample at `t` monotonic seconds since the start: a live one, or a recorded one when a
    /// session is rebuilt (`RebuiltSession`).
    func ingest(_ sample: MotionSample) {
        state.withLock { state in
            state.builder.ingest(sample)
            state.lastSample = sample
        }
    }

    /// The user's manual pause or resume, now: strokes stop counting while paused, as all
    /// other accounting does. Auto-pause is not passed here; `snapshot(excluding:)` applies it.
    func userEvent(_ type: EventType) {
        ingest(SessionEvent(t: now() - startMono, type: type))
    }

    /// A manual pause or resume at `t` monotonic seconds since the start.
    func ingest(_ event: SessionEvent) {
        state.withLock { $0.builder.ingest(event) }
    }

    /// Ends the motion as session detail does: closes the last bin, so a stroke confirmed in
    /// it counts, and settles an axis still waiting for a full window, so strokes in a
    /// session shorter than that count too.
    func finish() {
        state.withLock { state in
            guard let last = state.lastSample else { return }
            state.builder.finish(after: last)
            state.lastSample = nil
        }
    }

    /// The metrics now, so the rate blanks when paddling stops. The count leaves out strokes
    /// in `excluded`: the engine's auto-pauses and vehicle legs, in monotonic seconds since the start.
    func snapshot(excluding excluded: [ClosedRange<Double>] = []) -> StrokeDetector.Metrics {
        let current = now() - startMono
        return state.withLock { state in
            state.builder.advance(to: current)
            let detector = state.builder.detector
            var metrics = detector.snapshot
            metrics.strokeCount = StrokeAnalysis.strokeCount(
                cycles: state.builder.admittedCycles, strokesPerCycle: detector.strokesPerCycle, excluding: excluded,
                isPaused: { detector.isPaused(at: $0) })
            return metrics
        }
    }

    /// The latest motion sample analyzed, in monotonic seconds since the start (the engine's
    /// clock); nil before the first.
    var motionTime: Double? {
        state.withLock { $0.lastSample?.t }
    }

    /// The motion evidence found since the last call, in monotonic seconds since the start
    /// (the engine's clock), for `SessionEngine.ingest(activity:)`.
    func takeActivity() -> PaddlingActivity {
        state.withLock { state in
            let activity = state.builder.activity
            let new = PaddlingActivity(
                cycles: Array(activity.cycles[state.handed.cycles...]),
                steps: Array(activity.steps[state.handed.steps...]))
            state.handed = (activity.cycles.count, activity.steps.count)
            return new
        }
    }
}
