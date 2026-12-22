import Foundation

/// Gets the workout HealthKit kept running back after the app stopped (#315).
///
/// HealthKit may answer late or not at all, and every answer is a handle on the same workout:
/// ending one ends it for good. So a retry waits for the request already made, only a call after
/// that one was given up asks anew, and an answer nobody waits for any more ends the workout only if
/// the app has none of its own (`isInUse`), decided and done in one step on the main actor.
@MainActor
final class WorkoutRecovery<Session: Sendable> {
    /// Asks once. The answer may come on any queue, at any time, or never.
    private let ask: @Sendable (@escaping @Sendable (Session?) -> Void) -> Void
    /// Whether the app has a workout running, starting or prepared.
    private let isInUse: () -> Bool
    private let end: (Session) -> Void

    private enum Answer {
        case session(Session?)
        case timedOut
    }

    private var isAsking = false
    /// `session()` is running.
    private var isWaiting = false
    private var waiter: CheckedContinuation<Answer, Never>?
    private var timer: Task<Void, Never>?
    /// An answer that came while `session()` was between two waits.
    private var early: Answer?

    init(
        ask: @escaping @Sendable (@escaping @Sendable (Session?) -> Void) -> Void, isInUse: @escaping () -> Bool,
        end: @escaping (Session) -> Void
    ) {
        self.ask = ask
        self.isInUse = isInUse
        self.end = end
    }

    /// The workout, which is the caller's from here on; nil when there is none, or no answer
    /// in time. Asked again after an answer of none: right after a launch it can still be on
    /// its way.
    func session(
        attempts: Int = 3, timeout: Duration = .seconds(10), pause: Duration = .seconds(1)
    ) async -> Session? {
        guard !isWaiting else { return nil }
        isWaiting = true
        defer {
            isWaiting = false
            // Another handle on the workout returned.
            early = nil
        }
        for attempt in 1...attempts {
            switch await answer(within: timeout) {
            case .session(let session?): return session
            case .session(nil): if attempt < attempts { try? await Task.sleep(for: pause) }
            case .timedOut: break
            }
        }
        // It came just as the last wait ended.
        if case .session(let session?)? = early { return session }
        // The request may never be answered: a later call makes its own. An answer to this one
        // that still comes goes to whoever waits then, or ends the workout if it is unused.
        isAsking = false
        return nil
    }

    /// Ends a workout nothing records (the app stopped during a countdown, or its recording
    /// can't go on): nothing else would.
    func endUnused() async {
        guard let session = await self.session() else { return }
        endIfUnused(session)
    }

    private func endIfUnused(_ session: Session) {
        guard !isInUse() else { return }
        end(session)
    }

    private func answer(within timeout: Duration) async -> Answer {
        if let early {
            self.early = nil
            return early
        }
        if !isAsking {
            isAsking = true
            ask { @Sendable session in
                Task { @MainActor in self.received(session) }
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

    private func received(_ session: Session?) {
        isAsking = false
        if waiter != nil {
            resume(.session(session))
        } else if isWaiting {
            // Two requests can be out: none does not take back a workout.
            if session != nil || early == nil { early = .session(session) }
        } else if let session {
            endIfUnused(session)
        }
    }

    private func resume(_ answer: Answer) {
        timer?.cancel()
        timer = nil
        waiter?.resume(returning: answer)
        waiter = nil
    }
}
