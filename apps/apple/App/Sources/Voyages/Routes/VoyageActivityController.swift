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

        private var activityID: String?
        private var lastUpdate = Date.distantPast
        private var lastState: VoyageActivityAttributes.ContentState?
        private var queue: Task<Void, Never>?

        /// Ends activities left by an earlier run; following restarts its own.
        init() {
            enqueue { await Self.endAll(except: nil) }
        }

        func start(routeName: String) {
            guard ActivityAuthorizationInfo().areActivitiesEnabled, activityID == nil else { return }
            let state = VoyageActivityAttributes.ContentState(waypoint: "", distance: "–", bearing: "–")
            do {
                let activity = try Activity.request(
                    attributes: VoyageActivityAttributes(routeName: routeName),
                    content: ActivityContent(state: state, staleDate: nil))
                activityID = activity.id
                lastState = state
                lastUpdate = Date()
                let id = activity.id
                enqueue { await Self.endAll(except: id) }
            } catch {
                print("VoyageActivityController: could not start: \(error)")
            }
        }

        func update(_ state: VoyageActivityAttributes.ContentState) {
            guard let id = activityID else { return }
            let now = Date()
            guard Self.shouldSend(state, after: lastState, lastUpdate: lastUpdate, now: now) else { return }
            lastUpdate = now
            lastState = state
            let staleDate = Self.staleDate(for: state)
            enqueue {
                for activity in Activity<VoyageActivityAttributes>.activities where activity.id == id {
                    await activity.update(.init(state: state, staleDate: staleDate))
                }
            }
        }

        func end(_ state: VoyageActivityAttributes.ContentState) {
            guard let id = activityID else { return }
            activityID = nil
            lastState = nil
            enqueue {
                for activity in Activity<VoyageActivityAttributes>.activities where activity.id == id {
                    await activity.end(.init(state: state, staleDate: nil), dismissalPolicy: .immediate)
                }
            }
        }

        /// A new waypoint, alarm or finish at once; otherwise a changed state every 5 s.
        nonisolated static func shouldSend(
            _ state: VoyageActivityAttributes.ContentState, after last: VoyageActivityAttributes.ContentState?,
            lastUpdate: Date, now: Date
        ) -> Bool {
            guard let last else { return true }
            guard state != last else { return false }
            if state.waypoint != last.waypoint || state.alarm != last.alarm || state.isFinished != last.isFinished {
                return true
            }
            return now.timeIntervalSince(lastUpdate) >= minimumUpdateInterval
        }

        nonisolated static func staleDate(for state: VoyageActivityAttributes.ContentState) -> Date? {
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

        private nonisolated static func endAll(except keep: String?) async {
            for activity in Activity<VoyageActivityAttributes>.activities where activity.id != keep {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
        }
    }
#endif
