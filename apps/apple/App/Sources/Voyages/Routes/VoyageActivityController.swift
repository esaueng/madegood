#if MADEGOOD_VOYAGES
    import ActivityKit
    import Foundation

    /// Starts, updates and ends the route Live Activity, throttled like the session's: a
    /// change of waypoint, alarm or finish goes out at once, other changes at most every 5 s.
    @MainActor
    final class VoyageActivityController {
        nonisolated static let minimumUpdateInterval: TimeInterval = 5
        /// The values are stale this long after their fix, s, so a suspended app never leaves
        /// an old distance showing as current.
        nonisolated static let staleAfter: TimeInterval = 15

        typealias State = VoyageActivityAttributes.ContentState

        /// The system's Live Activities, replaceable in tests. `request` runs on the main
        /// actor and returns the new activity's ID; the others run in order, off it.
        struct Activities: Sendable {
            var request: @MainActor (String, State) throws -> String
            var ids: @Sendable () async -> [String]
            var update: @Sendable (String, State, Date?) async -> Void
            /// Ends the activity with this ID, with a final state or immediately without one.
            var end: @Sendable (String, State?) async -> Void
            var areEnabled: @MainActor () -> Bool

            static let system = Activities(
                request: { routeName, state in
                    try Activity.request(
                        attributes: VoyageActivityAttributes(routeName: routeName),
                        content: ActivityContent(state: state, staleDate: nil)
                    ).id
                },
                ids: { Activity<VoyageActivityAttributes>.activities.map(\.id) },
                update: { id, state, staleDate in
                    // Look the activity up inside the task: Activity is not Sendable.
                    for activity in Activity<VoyageActivityAttributes>.activities where activity.id == id {
                        await activity.update(.init(state: state, staleDate: staleDate))
                    }
                },
                end: { id, state in
                    for activity in Activity<VoyageActivityAttributes>.activities where activity.id == id {
                        await activity.end(state.map { .init(state: $0, staleDate: nil) }, dismissalPolicy: .immediate)
                    }
                },
                areEnabled: { ActivityAuthorizationInfo().areActivitiesEnabled })
        }

        private let activities: Activities
        private(set) var activityID: String?
        /// Activities whose own end is queued, so a cleanup leaves them to it.
        private var ending: Set<String> = []
        private var lastUpdate = Date.distantPast
        private var lastState: State?
        private var queue: Task<Void, Never>?

        /// Ends activities left by an earlier run; following restarts its own.
        init(activities: Activities = .system) {
            self.activities = activities
            endOthers()
        }

        func start(routeName: String) {
            guard activities.areEnabled(), activityID == nil else { return }
            let state = State(waypoint: "", distance: "–", bearing: "–")
            do {
                activityID = try activities.request(routeName, state)
                lastState = state
                lastUpdate = Date()
                endOthers()
            } catch {
                print("VoyageActivityController: could not start: \(error)")
            }
        }

        func update(_ state: State) {
            guard let id = activityID else { return }
            let now = Date()
            guard Self.shouldSend(state, after: lastState, lastUpdate: lastUpdate, now: now) else { return }
            lastUpdate = now
            lastState = state
            let staleDate = Self.staleDate(for: state)
            let update = activities.update
            enqueue { await update(id, state, staleDate) }
        }

        func end(_ state: State) {
            guard let id = activityID else { return }
            activityID = nil
            lastState = nil
            ending.insert(id)
            let end = activities.end
            enqueue { [weak self] in
                await end(id, state)
                await self?.ended(id)
            }
        }

        private func ended(_ id: String) {
            ending.remove(id)
        }

        /// The activities this controller still owns: the current one and those ending.
        private var owned: Set<String> {
            ending.union(activityID.map { [$0] } ?? [])
        }

        /// Waits for the queued operations (tests).
        func settle() async {
            await queue?.value
        }

        /// Ends every activity this controller doesn't own (review of #384). The list is
        /// taken first and the owned ones read after it, both when the cleanup runs: an
        /// activity started before the list is owned by then, one started after it isn't in
        /// the list, and one whose end is queued is left to that end and its final state.
        private func endOthers() {
            let activities = activities
            enqueue { [weak self] in
                let listed = await activities.ids()
                // Released meanwhile: end nothing rather than an activity whose end is queued.
                guard let owned = await self?.owned else { return }
                for id in listed where !owned.contains(id) {
                    await activities.end(id, nil)
                }
            }
        }

        /// A new waypoint, alarm or finish at once; otherwise a changed state every 5 s.
        nonisolated static func shouldSend(_ state: State, after last: State?, lastUpdate: Date, now: Date) -> Bool {
            guard let last else { return true }
            guard state != last else { return false }
            if state.waypoint != last.waypoint || state.alarm != last.alarm || state.isFinished != last.isFinished {
                return true
            }
            return now.timeIntervalSince(lastUpdate) >= minimumUpdateInterval
        }

        nonisolated static func staleDate(for state: State) -> Date? {
            guard !state.isFinished else { return nil }
            return state.fixAt?.addingTimeInterval(staleAfter)
        }

        private func enqueue(_ operation: @escaping @Sendable () async -> Void) {
            let previous = queue
            queue = Task.detached {
                await previous?.value
                await operation()
            }
        }
    }
#endif
