import Foundation

/// Gets the workout HealthKit kept running back after the app stopped (#315).
///
/// HealthKit may answer late or not at all, and every answer is a handle on the same workout:
/// ending one ends it for good. So a retry waits for the request already made, only a call after
/// that one was given up asks anew, and an answer nobody waits for any more ends the workout only if
/// the app has none of its own (`isInUse`), decided and done in one step on the main actor.
///
/// Requests are numbered, because several can be out. A workout counts whichever request it
/// answers; "none" and errors count only from the latest.
///
/// Until HealthKit has said whether there is a workout, it is asked again each time the app
/// becomes active (`appBecameActive`, #422): one could be running with nothing recording it.
@MainActor
final class WorkoutRecovery<Session: Sendable> {
    /// The workout, nil when there is none, or why HealthKit could not tell.
    typealias Reply = @Sendable (Result<Session?, any Error>) -> Void

    /// Asks once. The answer may come on any queue, at any time, or never.
    private let ask: @Sendable (@escaping Reply) -> Void
    /// Whether the app has a workout running, starting or prepared.
    private let isInUse: () -> Bool
    private let end: (Session) -> Void
    /// Keeps `needsAnswer` for the next launch.
    private let save: (Bool) -> Void

    private enum Answer {
        case workout(Session)
        case noWorkout
        case failed
        case timedOut
    }

    /// HealthKit was asked and has not said whether there is a workout: no answer, an error,
    /// or a workout left alone because the app was using one.
    private(set) var needsAnswer: Bool {
        didSet { if needsAnswer != oldValue { save(needsAnswer) } }
    }

    /// The number of the latest request.
    private var latest = 0
    /// The latest request when a workout was last left alone. "None" from it or an older one
    /// does not take that workout back.
    private var leftAlone = 0
    /// The latest request is out and not given up.
    private var isAsking = false
    /// `take()` is running.
    private var isWaiting = false
    /// The user would rather not wait (`stopWaiting`).
    private var hasStoppedWaiting = false
    /// A workout that came as the user stopped waiting for it, for `endUnused`.
    private var declined: Session?
    private var waiter: CheckedContinuation<Answer, Never>?
    private var timer: Task<Void, Never>?
    /// An answer that came while `take()` was between two waits.
    private var early: Answer?

    /// `needsAnswer`: as the last launch saved it.
    init(
        ask: @escaping @Sendable (@escaping Reply) -> Void, isInUse: @escaping () -> Bool,
        end: @escaping (Session) -> Void, needsAnswer: Bool = false, save: @escaping (Bool) -> Void = { _ in }
    ) {
        self.ask = ask
        self.isInUse = isInUse
        self.end = end
        self.needsAnswer = needsAnswer
        self.save = save
    }

    /// The workout, which is the caller's from here on; nil when there is none, or no answer
    /// in time. Asked again after an answer of none: right after a launch it can still be on
    /// its way.
    func session(
        attempts: Int = 3, timeout: Duration = .seconds(10), pause: Duration = .seconds(1)
    ) async -> Session? {
        let session = await take(attempts: attempts, timeout: timeout, pause: pause)
        if session != nil { needsAnswer = false }
        return session
    }

    /// Ends the wait of `session()`, which then returns nil even if a workout has just come: the
    /// user would rather start anew. `endUnused` ends the workout, which the caller asks for once
    /// it no longer holds one itself.
    func stopWaiting() {
        guard isWaiting else { return }
        hasStoppedWaiting = true
        if waiter != nil { resume(.timedOut) }
    }

    /// Ends a workout nothing records (the app stopped during a countdown, or its recording
    /// can't go on): nothing else would.
    func endUnused(
        attempts: Int = 3, timeout: Duration = .seconds(10), pause: Duration = .seconds(1)
    ) async {
        if declined == nil, let session = await take(attempts: attempts, timeout: timeout, pause: pause) {
            return endIfUnused(session)
        }
        guard let declined else { return }
        self.declined = nil
        endIfUnused(declined)
    }

    /// Asks again for a workout to end, if HealthKit still owes an answer and the app has no
    /// workout of its own. Holds nothing: a session can start while the request is out, and
    /// its workout is then left alone.
    func appBecameActive(
        attempts: Int = 3, timeout: Duration = .seconds(10), pause: Duration = .seconds(1)
    ) async {
        guard needsAnswer, !isInUse() else { return }
        await endUnused(attempts: attempts, timeout: timeout, pause: pause)
    }

    /// Left alone while the app has a workout. It may be that one or the one left over (a
    /// countdown that is canceled ends only its own), so HealthKit is asked again after it.
    private func endIfUnused(_ session: Session) {
        guard !isInUse() else {
            needsAnswer = true
            leftAlone = latest
            return
        }
        end(session)
        needsAnswer = false
    }

    private func take(attempts: Int, timeout: Duration, pause: Duration) async -> Session? {
        guard !isWaiting else { return nil }
        isWaiting = true
        hasStoppedWaiting = false
        declined = nil
        defer {
            isWaiting = false
            // The latest request may never be answered: a later call makes its own. An answer
            // to this one that still comes goes to whoever waits then if it is a workout, or
            // ends the workout if it is unused.
            isAsking = false
            // At most another handle on the workout returned, whose fate it shares.
            early = nil
        }
        var found: Session?
        for attempt in 1...attempts where found == nil && !hasStoppedWaiting {
            switch await answer(within: timeout) {
            case .workout(let session): found = session
            case .noWorkout, .failed: if attempt < attempts { try? await Task.sleep(for: pause) }
            case .timedOut: break
            }
        }
        // It came just as the last wait ended.
        if found == nil, case .workout(let session)? = early { found = session }
        guard hasStoppedWaiting, found != nil else { return found }
        declined = found
        needsAnswer = true
        return nil
    }

    private func answer(within timeout: Duration) async -> Answer {
        if let early {
            self.early = nil
            return early
        }
        if !isAsking {
            isAsking = true
            needsAnswer = true
            latest += 1
            let request = latest
            ask { @Sendable result in
                Task { @MainActor in self.received(result, for: request) }
            }
        }
        return await withCheckedContinuation { continuation in
            waiter = continuation
            timer = Task {
                try? await Task.sleep(for: timeout)
                if !Task.isCancelled { resume(.timedOut) }
            }
        }
    }

    private func received(_ result: Result<Session?, any Error>, for request: Int) {
        if request == latest { isAsking = false }
        switch result {
        case .success(let session?):
            if waiter != nil {
                resume(.workout(session))
            } else if isWaiting {
                early = .workout(session)
            } else {
                endIfUnused(session)
            }
        case .success(nil), .failure:
            // An older request's says nothing about what the latest will find.
            guard request == latest else { return }
            var answer = Answer.failed
            if case .success = result {
                answer = .noWorkout
                if request > leftAlone { needsAnswer = false }
            }
            if waiter != nil {
                resume(answer)
            } else if isWaiting, early == nil {
                // None does not take back a workout.
                early = answer
            }
        }
    }

    private func resume(_ answer: Answer) {
        timer?.cancel()
        timer = nil
        waiter?.resume(returning: answer)
        waiter = nil
    }
}
