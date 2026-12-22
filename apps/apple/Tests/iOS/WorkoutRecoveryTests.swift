import Synchronization
import XCTest

@testable import MadeGood

/// Review of #421: HealthKit's answer to a recovery request could come after its timeout, when
/// a retry had already taken the workout back, and then ended the workout being recorded.
@MainActor
final class WorkoutRecoveryTests: XCTestCase {
    /// HealthKit, answering when the test says so, on a background queue. Every answer is
    /// another handle on the same workout.
    private final class Health: Sendable {
        private let requests = Mutex<[@Sendable (String?) -> Void]>([])
        var asked: Int { requests.withLock { $0.count } }

        func ask(_ answer: @escaping @Sendable (String?) -> Void) { requests.withLock { $0.append(answer) } }

        func answer(_ request: Int, _ workout: String?) async { await answer([request], workout) }

        func answer(_ numbers: [Int], _ workout: String?) async {
            let answers = requests.withLock { requests in numbers.map { requests[$0] } }
            await withCheckedContinuation { done in
                DispatchQueue.global().async {
                    for answer in answers { answer(workout) }
                    done.resume()
                }
            }
            // The answer hops to the main actor.
            for _ in 0..<20 { await Task.yield() }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    private let health = Health()
    private var inUse = false
    private var ended: [String] = []

    private func makeRecovery() -> WorkoutRecovery<String> {
        WorkoutRecovery(
            ask: { [health] in health.ask($0) }, isInUse: { [unowned self] in inUse },
            end: { [unowned self] in ended.append($0) })
    }

    private func wait(until condition: () -> Bool) async {
        for _ in 0..<500 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition())
    }

    func testALateAnswerDoesNotEndTheWorkoutARetryTookBack() async throws {
        let recovery = makeRecovery()
        let workout = Task { await recovery.session(attempts: 40, timeout: .milliseconds(50), pause: .milliseconds(1)) }
        await wait { health.asked > 0 }
        // Well into the retries.
        try await Task.sleep(for: .milliseconds(200))
        // HealthKit answers whatever it was asked, the latest first.
        for request in (0..<health.asked).reversed() {
            await health.answer(request, "workout")
            // Whoever gets it records with it from here on.
            inUse = true
        }
        let recovered = await workout.value
        XCTAssertEqual(recovered, "workout")
        XCTAssertEqual(ended, [])
    }

    func testALateAnswerNothingTookIsEnded() async {
        let recovery = makeRecovery()
        let workout = await recovery.session(attempts: 2, timeout: .milliseconds(20), pause: .milliseconds(1))
        XCTAssertNil(workout)
        await health.answer(0, "workout")
        XCTAssertEqual(ended, ["workout"])
    }

    func testALateAnswerLeavesASessionTheUserStartedMeanwhile() async {
        let recovery = makeRecovery()
        let workout = await recovery.session(attempts: 2, timeout: .milliseconds(20), pause: .milliseconds(1))
        XCTAssertNil(workout)
        inUse = true
        await health.answer(0, "workout")
        XCTAssertEqual(ended, [])
    }

    func testAnUnusedWorkoutIsEndedUnlessASessionStartedMeanwhile() async {
        for started in [false, true] {
            ended = []
            inUse = false
            let asked = health.asked
            let recovery = makeRecovery()
            let ending = Task { await recovery.endUnused() }
            await wait { health.asked > asked }
            inUse = started
            await health.answer(asked, "workout")
            await ending.value
            XCTAssertEqual(ended, started ? [] : ["workout"])
        }
    }

    /// Re-check of #421: a request HealthKit never answers blocked every later one, so the
    /// workout went on with nothing recording it.
    func testARequestNeverAnsweredDoesNotBlockTheNext() async {
        let recovery = makeRecovery()
        let first = await recovery.session(attempts: 2, timeout: .milliseconds(20), pause: .milliseconds(1))
        XCTAssertNil(first)
        XCTAssertEqual(health.asked, 1)
        let ending = Task { await recovery.endUnused() }
        await wait { health.asked == 2 }
        guard health.asked == 2 else { return ending.cancel() }
        await health.answer(1, "workout")
        await ending.value
        XCTAssertEqual(ended, ["workout"])
    }

    /// The given-up request is answered after all, while the next call waits: that call takes
    /// the workout, and the answer to its own request must not end it.
    func testTheLateFirstAnswerServesTheNextCall() async {
        let recovery = makeRecovery()
        _ = await recovery.session(attempts: 1, timeout: .milliseconds(20))
        let next = Task {
            let workout = await recovery.session()
            // Taken without a pause, as the recorder is `.starting` all along.
            inUse = true
            return workout
        }
        await wait { health.asked == 2 }
        guard health.asked == 2 else { return next.cancel() }
        await health.answer(0, "workout")
        let workout = await next.value
        XCTAssertEqual(workout, "workout")
        await health.answer(1, "workout")
        XCTAssertEqual(ended, [])
    }

    /// Both answers at once: the second arrives before the caller has the workout from the
    /// first. It neither ends it nor is handed to a later call.
    func testAnAnswerBeforeTheWorkoutIsTakenIsDropped() async {
        let recovery = makeRecovery()
        _ = await recovery.session(attempts: 1, timeout: .milliseconds(20))
        // A recovering recorder is `.starting`, so in use, from before the call.
        inUse = true
        let next = Task { await recovery.session() }
        await wait { health.asked == 2 }
        guard health.asked == 2 else { return next.cancel() }
        await health.answer([0, 1], "workout")
        let workout = await next.value
        XCTAssertEqual(workout, "workout")
        XCTAssertEqual(ended, [])
        let later = Task { await recovery.session(attempts: 1, timeout: .milliseconds(20)) }
        await wait { health.asked == 3 }
        let stale = await later.value
        XCTAssertNil(stale)
    }

    func testNoWorkoutIsAskedForAgain() async {
        let recovery = makeRecovery()
        let workout = Task { await recovery.session(attempts: 2, timeout: .seconds(10), pause: .milliseconds(1)) }
        await wait { health.asked == 1 }
        await health.answer(0, nil)
        await wait { health.asked == 2 }
        await health.answer(1, "workout")
        let recovered = await workout.value
        XCTAssertEqual(recovered, "workout")
        XCTAssertEqual(ended, [])
    }

    /// What the recorder counts as a workout of its own.
    func testARecoveringRecorderHoldsTheWorkout() {
        let recorder = SessionRecorder()
        XCTAssertFalse(recorder.holdsWorkout)
        XCTAssertTrue(recorder.beginRecovery())
        XCTAssertTrue(recorder.holdsWorkout)
        recorder.endRecovery()
        XCTAssertFalse(recorder.holdsWorkout)
    }
}
