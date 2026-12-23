import HealthKit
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
        private struct Unreachable: Error {}

        private let requests = Mutex<[WorkoutRecovery<String>.Reply]>([])
        var asked: Int { requests.withLock { $0.count } }

        func ask(_ answer: @escaping WorkoutRecovery<String>.Reply) { requests.withLock { $0.append(answer) } }

        func answer(_ request: Int, _ workout: String?) async { await answer([request], workout) }

        func answer(_ numbers: [Int], _ workout: String?) async { await reply(numbers, .success(workout)) }

        /// Answers without waiting for the answer to reach the main actor.
        func answerOnly(_ request: Int, _ workout: String?) {
            requests.withLock { $0[request] }(.success(workout))
        }

        func fail(_ request: Int) async { await reply([request], .failure(Unreachable())) }

        private func reply(_ numbers: [Int], _ result: Result<String?, any Error>) async {
            let answers = requests.withLock { requests in numbers.map { requests[$0] } }
            await withCheckedContinuation { done in
                DispatchQueue.global().async {
                    for answer in answers { answer(result) }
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

    /// What is kept for the next launch.
    private var saved = false

    private func makeRecovery(isInUse: (() -> Bool)? = nil) -> WorkoutRecovery<String> {
        WorkoutRecovery(
            ask: { [health] in health.ask($0) }, isInUse: isInUse ?? { [unowned self] in inUse },
            end: { [unowned self] in ended.append($0) }, needsAnswer: saved, save: { [unowned self] in saved = $0 })
    }

    /// A recovery at launch that gave up: HealthKit never answered request 0.
    private func makeUnansweredRecovery(isInUse: (() -> Bool)? = nil) async -> WorkoutRecovery<String> {
        let recovery = makeRecovery(isInUse: isInUse)
        let workout = await recovery.session(attempts: 2, timeout: .milliseconds(20), pause: .milliseconds(1))
        XCTAssertNil(workout)
        XCTAssertEqual(health.asked, 1)
        return recovery
    }

    /// The app becomes active.
    private func activate(
        _ recovery: WorkoutRecovery<String>, attempts: Int = 1, timeout: Duration = .seconds(10),
        pause: Duration = .milliseconds(1)
    ) -> Task<Void, Never> {
        Task { await recovery.appBecameActive(attempts: attempts, timeout: timeout, pause: pause) }
    }

    /// Becomes active and expects HealthKit not to be asked.
    private func activateWithoutAsking(_ recovery: WorkoutRecovery<String>, line: UInt = #line) async {
        let asked = health.asked
        await activate(recovery, timeout: .milliseconds(20)).value
        XCTAssertEqual(health.asked, asked, line: line)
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

    // MARK: Asking again (#422)

    func testAWorkoutLeftOverIsEndedWhenTheAppBecomesActive() async {
        let recovery = await makeUnansweredRecovery()
        // Still no answer the first time.
        await activate(recovery, timeout: .milliseconds(20)).value
        XCTAssertEqual(health.asked, 2)
        let retry = activate(recovery)
        await wait { health.asked == 3 }
        guard health.asked == 3 else { return retry.cancel() }
        await health.answer(2, "workout")
        await retry.value
        XCTAssertEqual(ended, ["workout"])
        await activateWithoutAsking(recovery)
    }

    func testNoneEndsTheAsking() async {
        let recovery = await makeUnansweredRecovery()
        let retry = activate(recovery)
        await wait { health.asked == 2 }
        guard health.asked == 2 else { return retry.cancel() }
        await health.answer(1, nil)
        await retry.value
        XCTAssertEqual(ended, [])
        await activateWithoutAsking(recovery)
    }

    /// The request given up is answered while the app is not active.
    func testALateAnswerEndsTheAsking() async {
        for workout in ["workout", nil] {
            ended = []
            saved = false
            let request = health.asked
            let recovery = makeRecovery()
            _ = await recovery.session(attempts: 1, timeout: .milliseconds(20))
            XCTAssertTrue(recovery.needsAnswer)
            await health.answer(request, workout)
            XCTAssertEqual(ended, workout.map { [$0] } ?? [])
            await activateWithoutAsking(recovery)
        }
    }

    func testARecoveryThatWasAnsweredIsNotAskedAgain() async {
        let recovery = makeRecovery()
        // Never asked: an ordinary launch.
        await activateWithoutAsking(recovery)
        let workout = Task { await recovery.session() }
        await wait { health.asked == 1 }
        await health.answer(0, "workout")
        let recovered = await workout.value
        XCTAssertEqual(recovered, "workout")
        await activateWithoutAsking(recovery)
        XCTAssertEqual(ended, [])
    }

    func testOneRequestAtATime() async {
        let recovery = await makeUnansweredRecovery()
        let retry = activate(recovery)
        await wait { health.asked == 2 }
        guard health.asked == 2 else { return retry.cancel() }
        await activateWithoutAsking(recovery)
        await health.answer(1, "workout")
        await retry.value
        XCTAssertEqual(ended, ["workout"])
    }

    /// The workout may be the session's own, or the one left over, which outlives a countdown
    /// that is canceled.
    func testASessionStartedWhileAskingAgainIsLeftAlone() async {
        let recovery = await makeUnansweredRecovery()
        let retry = activate(recovery)
        await wait { health.asked == 2 }
        guard health.asked == 2 else { return retry.cancel() }
        inUse = true
        await health.answer(1, "workout")
        await retry.value
        XCTAssertEqual(ended, [])
        // Not while the session goes on, and once after it.
        await activateWithoutAsking(recovery)
        inUse = false
        let after = activate(recovery)
        await wait { health.asked == 3 }
        guard health.asked == 3 else { return after.cancel() }
        await health.answer(2, nil)
        await after.value
        XCTAssertEqual(ended, [])
        await activateWithoutAsking(recovery)
    }

    /// Review of #434: the newer request's "none" had ended the asking when the older one
    /// handed over the workout, in the pause before the next attempt.
    func testAWorkoutLeftAloneAfterANewerNoneIsAskedForAgain() async {
        let recovery = await makeUnansweredRecovery()
        let retry = activate(recovery, attempts: 2, pause: .seconds(2))
        await wait { health.asked == 2 }
        guard health.asked == 2 else { return retry.cancel() }
        await health.answer(1, nil)
        // A countdown begins.
        inUse = true
        await health.answer(0, "workout")
        await retry.value
        XCTAssertEqual(health.asked, 2)
        XCTAssertEqual(ended, [])
        await endsTheWorkoutOnceUnused(recovery)
    }

    /// The other order: the newer request was given up, and says "none" only afterwards.
    func testALateNoneDoesNotTakeBackAWorkoutLeftAlone() async {
        let recovery = await makeUnansweredRecovery()
        await activate(recovery, timeout: .milliseconds(20)).value
        XCTAssertEqual(health.asked, 2)
        inUse = true
        await health.answer(0, "workout")
        await health.answer(1, nil)
        XCTAssertEqual(ended, [])
        await endsTheWorkoutOnceUnused(recovery)
    }

    /// The countdown is canceled: the next activation, request 2, ends the workout.
    private func endsTheWorkoutOnceUnused(_ recovery: WorkoutRecovery<String>) async {
        XCTAssertTrue(saved)
        inUse = false
        let after = activate(recovery)
        await wait { health.asked == 3 }
        guard health.asked == 3 else { return after.cancel() }
        await health.answer(2, "workout")
        await after.value
        XCTAssertEqual(ended, ["workout"])
        await activateWithoutAsking(recovery)
    }

    /// With the recorder's own word for a workout in use.
    func testNothingIsAskedOrEndedWhileTheRecorderRecovers() async {
        let recorder = SessionRecorder()
        let recovery = await makeUnansweredRecovery { recorder.holdsWorkout }
        XCTAssertTrue(recorder.beginRecovery())
        await activateWithoutAsking(recovery)
        await health.answer(0, "workout")
        XCTAssertEqual(ended, [])
        recorder.endRecovery()
        let retry = activate(recovery)
        await wait { health.asked == 2 }
        guard health.asked == 2 else { return retry.cancel() }
        await health.answer(1, "workout")
        await retry.value
        XCTAssertEqual(ended, ["workout"])
    }

    /// The next launch finds no recording to go on with, so only this makes it ask.
    func testTheNextLaunchAsksAgain() async {
        _ = await makeUnansweredRecovery()
        XCTAssertTrue(saved)
        let relaunched = makeRecovery()
        let retry = activate(relaunched)
        await wait { health.asked == 2 }
        guard health.asked == 2 else { return retry.cancel() }
        await health.answer(1, "workout")
        await retry.value
        XCTAssertEqual(ended, ["workout"])
        XCTAssertFalse(saved)
    }

    /// An error does not say there is no workout, and HealthKit can work again after any
    /// number of them.
    func testErrorsDoNotEndTheAsking() async {
        let recovery = await makeUnansweredRecovery()
        for request in 1...5 {
            let retry = activate(recovery)
            await wait { health.asked == request + 1 }
            guard health.asked == request + 1 else { return retry.cancel() }
            await health.fail(request)
            await retry.value
        }
        XCTAssertEqual(ended, [])
        let retry = activate(recovery)
        await wait { health.asked == 7 }
        guard health.asked == 7 else { return retry.cancel() }
        await health.answer(6, "workout")
        await retry.value
        XCTAssertEqual(ended, ["workout"])
    }

    /// As before #422: within one call an error is asked again, like none.
    func testAnErrorIsAskedAgainWithinOneRecovery() async {
        let recovery = makeRecovery()
        let workout = Task { await recovery.session(attempts: 2, timeout: .seconds(10), pause: .milliseconds(1)) }
        await wait { health.asked == 1 }
        await health.fail(0)
        await wait { health.asked == 2 }
        guard health.asked == 2 else { return workout.cancel() }
        await health.answer(1, "workout")
        let recovered = await workout.value
        XCTAssertEqual(recovered, "workout")
    }

    func testAnErrorFromHealthKitIsNotNone() {
        let noSession: HKWorkoutSession? = nil
        XCTAssertThrowsError(try WorkoutSource.activeSession(noSession, CocoaError(.fileNoSuchFile)).get())
        XCTAssertNil(try WorkoutSource.activeSession(noSession, nil).get())
    }

    // MARK: The iPhone (#423)

    /// A session as HealthKit hands one back.
    private struct FakeSession: RecoverableWorkout {
        var name: String
        var type: HKWorkoutSessionType = .primary
        var state: HKWorkoutSessionState = .running
    }

    func testOnlyThisDevicesRunningWorkoutIsHandedOver() throws {
        let own = try WorkoutSource.activeSession(FakeSession(name: "own"), nil).get()
        XCTAssertEqual(own?.name, "own")
        let paused = FakeSession(name: "own", state: .paused)
        XCTAssertEqual(try WorkoutSource.activeSession(paused, nil).get()?.name, "own")
        XCTAssertNil(try WorkoutSource.activeSession(FakeSession(name: "own", state: .ended), nil).get())
        for state in [HKWorkoutSessionState.running, .paused, .ended] {
            let mirrored = FakeSession(name: "watch", type: .mirrored, state: state)
            XCTAssertThrowsError(try WorkoutSource.activeSession(mirrored, nil).get(), "\(state.rawValue)") {
                XCTAssertTrue($0 is WorkoutSource.MirroredWorkout)
            }
        }
    }

    /// The watch is recording, and HealthKit hands its mirrored session to the iPhone's
    /// recovery: at launch, when iOS asks for one, and each time the app becomes active.
    func testTheWatchsMirroredWorkoutIsNeitherTakenNorEnded() async {
        var ended: [String] = []
        let answers = Mutex<[FakeSession?]>([])
        let mirrored = FakeSession(name: "watch", type: .mirrored)
        let recovery = WorkoutRecovery<FakeSession>(
            ask: { reply in
                let next = answers.withLock { $0.isEmpty ? mirrored : $0.removeFirst() }
                reply(WorkoutSource.activeSession(next, nil))
            }, isInUse: { false }, end: { ended.append($0.name) })
        let taken = await recovery.session(attempts: 3, timeout: .seconds(10), pause: .milliseconds(1))
        XCTAssertNil(taken)
        await recovery.endUnused(attempts: 3, timeout: .seconds(10), pause: .milliseconds(1))
        await recovery.appBecameActive(attempts: 3, timeout: .seconds(10), pause: .milliseconds(1))
        XCTAssertEqual(ended, [])
        // The iPhone's own may still be there: asked for again, and found behind the watch's.
        XCTAssertTrue(recovery.needsAnswer)
        answers.withLock { $0 = [mirrored, FakeSession(name: "phone")] }
        let own = await recovery.session(attempts: 3, timeout: .seconds(10), pause: .milliseconds(1))
        XCTAssertEqual(own?.name, "phone")
        XCTAssertEqual(ended, [])
    }

    /// "Don't Resume": the wait ends at once, with no further attempt, and a workout that comes
    /// later is ended unless a new session has one.
    func testTheUserCanStopWaiting() async {
        for startsAnother in [false, true] {
            ended = []
            saved = false
            inUse = true
            let request = health.asked
            let recovery = makeRecovery()
            let started = ContinuousClock.now
            let waiting = Task { await recovery.session() }
            await wait { health.asked == request + 1 }
            recovery.stopWaiting()
            let workout = await waiting.value
            XCTAssertNil(workout)
            XCTAssertLessThan(ContinuousClock.now - started, .seconds(5))
            XCTAssertEqual(health.asked, request + 1)
            inUse = startsAnother
            await health.answer(request, "workout")
            XCTAssertEqual(ended, startsAnother ? [] : ["workout"])
        }
    }

    /// Review of #435: a workout that came just as the user stopped the wait was handed over
    /// all the same. It is not, and it is not forgotten: it is ended, without asking HealthKit
    /// again, unless a new session or countdown has one by then.
    func testAWorkoutThatComesAsTheUserStopsWaitingIsDeclinedAndEnded() async {
        for answersFirst in [true, false] {
            for startsAnother in [false, true] {
                ended = []
                saved = false
                // The recorder is held while it recovers.
                inUse = true
                let request = health.asked
                let recovery = makeRecovery()
                let waiting = Task { await recovery.session() }
                await wait { health.asked == request + 1 }
                // Both are due before the wait goes on.
                if answersFirst {
                    health.answerOnly(request, "workout")
                    recovery.stopWaiting()
                } else {
                    recovery.stopWaiting()
                    health.answerOnly(request, "workout")
                }
                let workout = await waiting.value
                XCTAssertNil(workout, "resumed all the same")
                for _ in 0..<20 { await Task.yield() }
                XCTAssertEqual(ended, [], "the recorder still holds it")
                XCTAssertTrue(saved)
                inUse = startsAnother
                let ending = Task { await recovery.endUnused() }
                // Answered after the wait had ended, there is no handle to end: asked for again.
                try? await Task.sleep(for: .milliseconds(20))
                if health.asked > request + 1 { await health.answer(request + 1, "workout") }
                await ending.value
                if answersFirst { XCTAssertEqual(health.asked, request + 1) }
                XCTAssertEqual(ended, startsAnother ? [] : ["workout"])
                XCTAssertEqual(saved, startsAnother, "asked for again after that session")
            }
        }
    }

    /// A countdown's workout may not be prepared yet, or could not be.
    func testACountdownCountsAsUsingAWorkout() {
        let recorder = SessionRecorder()
        XCTAssertFalse(recorder.holdsWorkout)
        recorder.isCountingDown = { true }
        XCTAssertTrue(recorder.holdsWorkout)
    }

    func testStoppingAWaitDoesNotStopTheNext() async {
        let recovery = makeRecovery()
        recovery.stopWaiting()
        let waiting = Task { await recovery.session() }
        await wait { health.asked == 1 }
        await health.answer(0, "workout")
        let workout = await waiting.value
        XCTAssertEqual(workout, "workout")
    }

    func testAnOldRequestsNoneOrErrorDoesNotEndANewerWait() async {
        for fails in [false, true] {
            let old = health.asked
            let recovery = makeRecovery()
            _ = await recovery.session(attempts: 1, timeout: .milliseconds(20))
            let next = Task { await recovery.session(attempts: 1, timeout: .seconds(10)) }
            await wait { health.asked == old + 2 }
            guard health.asked == old + 2 else { return next.cancel() }
            if fails { await health.fail(old) } else { await health.answer(old, nil) }
            XCTAssertTrue(recovery.needsAnswer)
            await health.answer(old + 1, "workout")
            let workout = await next.value
            XCTAssertEqual(workout, "workout")
        }
    }

    /// The newer request found none, or is still out: the workout is the same live one.
    func testAnOldRequestsWorkoutIsEnded() async {
        for newerAnswered in [false, true] {
            ended = []
            saved = false
            let old = health.asked
            let recovery = makeRecovery()
            _ = await recovery.session(attempts: 1, timeout: .milliseconds(20))
            let retry = activate(recovery)
            await wait { health.asked == old + 2 }
            guard health.asked == old + 2 else { return retry.cancel() }
            if newerAnswered {
                await health.answer(old + 1, nil)
                await retry.value
            }
            await health.answer(old, "workout")
            await retry.value
            XCTAssertEqual(ended, ["workout"])
            await activateWithoutAsking(recovery)
        }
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
