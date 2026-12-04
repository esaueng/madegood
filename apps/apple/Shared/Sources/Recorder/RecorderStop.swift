import Synchronization
import WaterKit

/// How `SessionRecorder` hands the end of a recording to the engine and to the HealthKit
/// workout (docs/metrics.md "Apple Health"), apart from the sensors so the order can be
/// tested.
enum RecorderStop {
    /// What the HealthKit workout's manual pauses follow for a sample the engine has read.
    enum WorkoutPauseUpdate: Equatable {
        /// Nothing: not recording, or the engine has read the stop.
        case none
        /// The Health route's pause intervals, dated to the sample. While stopping, a
        /// `session.pause()` or `session.resume()` would be dated when it is issued, after
        /// the workout's end, so a pause or resume `stop()` releases from behind held fixes
        /// leaves HealthKit's own pause state as it was until the end.
        case routeOnly
        /// The route's pause intervals, and HealthKit's session (dated when issued).
        case sessionAndRoute
    }

    static func workoutPauseUpdate(isRecording: Bool, isStopping: Bool, engineFinished: Bool) -> WorkoutPauseUpdate {
        guard !engineFinished else { return .none }
        if isRecording { return .sessionAndRoute }
        return isStopping ? .routeOnly : .none
    }

    /// Whether a fix or heart-rate reading at `t` reaches the engine, with the recording
    /// stopped at `stoppedAt` (nil while recording; both on the engine's clock). Session
    /// detail counts one at the stop time (it replays it before the stop), and none after.
    static func isUpToTheStop(_ t: Double, stoppedAt: Double?) -> Bool {
        stoppedAt.map { t <= $0 } ?? true
    }

    /// The end of a recording, in order; returns `stopWorkout`'s result.
    /// 0. `finishMotion`: the stroke and foot-strike detectors close their last bins
    ///    (`LiveStrokes.finish()`), so what they find there reaches the engine with the fixes
    ///    still held behind it, as session detail replays it with them.
    /// 1. `releaseHeld`: the fixes delivered so far (`DeliveryInbox`) and those held for
    ///    motion, with the taps behind them, reach the engine (and the route the workout
    ///    saves).
    /// 2. `automaticPauses`: the engine's automatic pauses, for the route, read before the
    ///    stop: one still open stays open (no upper bound), so a fix at the stop time inside
    ///    it stays out of the route.
    /// 3. `stopWorkout`: ends HealthKit's collection.
    /// 4. `ingestDelivered`, then `releaseHeld` again: heart rate the workout delivered and
    ///    any fix that came in meanwhile reach the engine, as they reach the recording.
    /// 5. `ingestStop`: the engine reads the stop and finishes.
    @MainActor
    static func run(
        finishMotion: () -> Void, releaseHeld: () -> Void, automaticPauses: () -> [ClosedRange<Double>],
        stopWorkout: ([ClosedRange<Double>]) async -> Bool, ingestDelivered: () -> Void, ingestStop: () -> Void
    ) async -> Bool {
        finishMotion()
        releaseHeld()
        let pauses = automaticPauses()
        let saved = await stopWorkout(pauses)
        ingestDelivered()
        releaseHeld()
        ingestStop()
        return saved
    }
}

/// Lines a sensor callback has delivered, and written to the recording, that the engine
/// has not read yet. Each delivery also hops to the main actor to read them, but a hop can
/// run after `stop()`'s own (HealthKit can deliver heart rate while its collection ends):
/// `stop()` reads what is left before the engine reads the stop.
final class DeliveryInbox<Line: Sendable>: Sendable {
    private let lines = Mutex<[Line]>([])

    func post(_ line: Line) {
        lines.withLock { $0.append(line) }
    }

    /// The lines posted since the last call, oldest first.
    func take() -> [Line] {
        lines.withLock { lines in
            defer { lines = [] }
            return lines
        }
    }
}

/// Hands each line to all its destinations (say, the recording and the engine's inbox) under
/// one lock, until `close()`: a line being made or sent when `close()` is called reaches them
/// all before `close()` returns, and a later one none of them.
final class DeliveryGate<Line: Sendable>: Sendable {
    private let deliver: Mutex<(@Sendable (Line) -> Void)?>

    init(_ deliver: @escaping @Sendable (Line) -> Void) {
        self.deliver = Mutex(deliver)
    }

    /// Whether `line` was delivered (false once closed).
    @discardableResult
    func send(_ line: Line) -> Bool {
        send { line }
    }

    /// Makes a line (nil for none) and delivers it, both under the lock, so `close()` waits for
    /// a callback that is reading its line. Whether a line was delivered.
    @discardableResult
    func send(making make: () -> Line?) -> Bool {
        deliver.withLock { deliver in
            guard let deliver, let line = make() else { return false }
            deliver(line)
            return true
        }
    }

    func close() {
        deliver.withLock { $0 = nil }
    }
}
