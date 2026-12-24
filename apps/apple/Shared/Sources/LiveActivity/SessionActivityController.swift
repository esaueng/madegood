#if os(iOS)
    import ActivityKit
    import Foundation
    import WaterKit

    /// Starts, updates and ends the session Live Activity. Updates are throttled: the
    /// system budgets them, and the timer on the Lock Screen ticks by itself.
    @MainActor
    final class SessionActivityController {
        nonisolated static let minimumUpdateInterval: TimeInterval = 5
        /// Man-overboard guidance on the Lock Screen is stale after this long without an
        /// update, s, so a suspended or ended app never leaves an old distance showing.
        nonisolated static let manOverboardStaleAfter: TimeInterval = 10

        private var activity: Activity<SessionActivityAttributes>?
        private var lastUpdate = Date.distantPast
        private var lastState: SessionActivityAttributes.ContentState?
        /// Activity operations run one after another, in the order the recorder made them.
        private var queue: Task<Void, Never>?

        /// A resumed session whose activity could not be taken over or started yet: iOS starts
        /// one only for an app on screen.
        private var isMissing = false

        /// Ends activities left by an earlier run of the app (for example after iOS ended
        /// the process mid-session) whose session does not go on.
        func endLeftovers() {
            guard activity == nil else { return }
            endOthers()
        }

        /// Goes on with the activity an earlier run of the app left for the session that started
        /// at `startedAt` (#423), whose timer therefore still counts from the session's start;
        /// starts one when it left none. Any other is ended.
        func resume(_ metrics: LiveMetrics?, sport: Sport, startedAt: Date, note: String? = nil) {
            guard activity == nil else { return }
            let left = Activity<SessionActivityAttributes>.activities.first {
                ($0.activityState == .active || $0.activityState == .stale)
                    && Self.belongs($0.attributes, to: sport, startedAt: startedAt)
            }
            guard let left else {
                start(metrics, sport: sport, startedAt: startedAt, note: note)
                isMissing = activity == nil
                return
            }
            isMissing = false
            activity = left
            lastState = nil
            lastUpdate = .distantPast
            endOthers(than: left.id)
            update(metrics, sport: sport, note: note)
        }

        /// The app is on screen: `resume` again if it had to go without an activity.
        func appBecameActive(_ metrics: LiveMetrics?, sport: Sport, startedAt: Date, note: String?) {
            if isMissing { resume(metrics, sport: sport, startedAt: startedAt, note: note) }
        }

        nonisolated static func belongs(
            _ attributes: SessionActivityAttributes, to sport: Sport, startedAt: Date
        ) -> Bool {
            attributes.sportName == sport.displayName && abs(attributes.startedAt.timeIntervalSince(startedAt)) < 1
        }

        func start(_ metrics: LiveMetrics? = nil, sport: Sport, startedAt: Date, note: String? = nil) {
            guard ActivityAuthorizationInfo().areActivitiesEnabled, activity == nil else { return }
            let attributes = SessionActivityAttributes(
                sportName: sport.displayName, sportIcon: sport.iconName, startedAt: startedAt)
            let state = Self.state(metrics, sport: sport, note: note)
            do {
                let content = ActivityContent(state: state, staleDate: Self.staleDate(for: state))
                let activity = try Activity.request(attributes: attributes, content: content)
                self.activity = activity
                lastState = state
                lastUpdate = Date()
                endOthers(than: activity.id)
            } catch {
                print("SessionActivityController: could not start: \(error)")
            }
        }

        /// Called with every new snapshot, including the recorder's 1 s tick, so a state
        /// held back by the throttle (or a speed blanked when GPS goes quiet) goes out on a
        /// later call.
        func update(_ metrics: LiveMetrics?, sport: Sport, note: String? = nil) {
            guard let activity else { return }
            let state = Self.state(metrics, sport: sport, note: note)
            let now = Date()
            guard Self.shouldSend(state, after: lastState, lastUpdate: lastUpdate, now: now) else { return }
            lastUpdate = now
            lastState = state
            let id = activity.id
            let staleDate = Self.staleDate(for: state)
            enqueue {
                // Look the activity up inside the task: Activity is not Sendable.
                for activity in Activity<SessionActivityAttributes>.activities where activity.id == id {
                    await activity.update(.init(state: state, staleDate: staleDate))
                }
            }
        }

        func end(_ metrics: LiveMetrics?, sport: Sport) {
            isMissing = false
            guard let activity else { return }
            self.activity = nil
            lastState = nil
            let final = Self.finalState(Self.state(metrics, sport: sport))
            let id = activity.id
            enqueue {
                for activity in Activity<SessionActivityAttributes>.activities where activity.id == id {
                    await activity.end(.init(state: final, staleDate: nil), dismissalPolicy: .default)
                }
            }
        }

        /// Ends the activities there are now, except `keep`. Chosen here and not when the queue
        /// gets to it: a session can have started its own by then.
        private func endOthers(than keep: String? = nil) {
            let others = Set(Activity<SessionActivityAttributes>.activities.map(\.id).filter { $0 != keep })
            guard !others.isEmpty else { return }
            enqueue {
                for activity in Activity<SessionActivityAttributes>.activities where others.contains(activity.id) {
                    await activity.end(nil, dismissalPolicy: .immediate)
                }
            }
        }

        /// Internal for tests, which hold the queue up.
        func enqueue(_ operation: @escaping @Sendable () async -> Void) {
            let previous = queue
            queue = Task.detached {
                await previous?.value
                await operation()
            }
        }

        /// `note`: why nothing is being measured, shown in the pause's place while not paused.
        static func state(
            _ metrics: LiveMetrics?, sport: Sport, note: String? = nil
        ) -> SessionActivityAttributes.ContentState {
            let display = UserSettings.display(for: sport)
            return SessionActivityAttributes.ContentState(
                speed: display.speed(metrics?.speed),
                speedNumber: metrics?.speed.map { String(display.speed.display($0).text.split(separator: " ")[0]) }
                    ?? "–",
                distance: display.distance(metrics?.distance ?? 0),
                movingTime: Formatting.elapsed(metrics?.movingTime ?? 0),
                pauseLabel: metrics.flatMap { LiveDisplay.pauseLabel($0.pauseState) } ?? note
            )
            .withManOverboard(ManOverboard.shared, display: display)
        }

        /// Pause and man-overboard changes (marked, guidance lost or back, a location
        /// problem, cleared) go out at once; otherwise at most every few seconds. Each new
        /// fix changes the state (its time), so guidance and its stale date keep moving.
        nonisolated static func shouldSend(
            _ state: SessionActivityAttributes.ContentState, after last: SessionActivityAttributes.ContentState?,
            lastUpdate: Date, now: Date
        ) -> Bool {
            guard let last else { return true }
            if state.pauseLabel != last.pauseLabel || state.manOverboardKind != last.manOverboardKind { return true }
            guard now.timeIntervalSince(lastUpdate) >= minimumUpdateInterval else { return false }
            return state != last
        }

        /// Man-overboard guidance goes stale `manOverboardStaleAfter` after the fix it was
        /// computed from was measured, not after it was sent.
        nonisolated static func staleDate(for state: SessionActivityAttributes.ContentState) -> Date? {
            guard state.manOverboardHasGuidance == true, let fixAt = state.manOverboardFixAt else { return nil }
            return fixAt.addingTimeInterval(manOverboardStaleAfter)
        }

        /// The content an ended activity keeps: no man-overboard guidance, which would
        /// otherwise stay on the Lock Screen with nothing updating it.
        nonisolated static func finalState(
            _ state: SessionActivityAttributes.ContentState
        ) -> SessionActivityAttributes.ContentState {
            var final = state
            final.manOverboard = nil
            final.manOverboardHasGuidance = nil
            final.manOverboardLocationIssue = nil
            final.manOverboardNote = nil
            final.manOverboardFixAt = nil
            return final
        }
    }

    extension SessionActivityAttributes.ContentState {
        @MainActor
        func withManOverboard(
            _ manOverboard: ManOverboard, display: LiveDisplay
        ) -> SessionActivityAttributes.ContentState {
            withManOverboard(
                isActive: manOverboard.isActive, guidance: manOverboard.guidance(),
                fixAt: manOverboard.position?.at, mark: manOverboard.mark,
                locationIssue: manOverboard.locationIssue, positionAge: manOverboard.positionAge(), display: display)
        }

        /// Adds distance and true bearing back to the man-overboard target, a location
        /// problem, or a waiting message, when a mark is set or a press waits for one,
        /// with how far to trust the mark and the fix time for the stale date.
        func withManOverboard(
            isActive: Bool, guidance: ManOverboard.Guidance?, fixAt: Date?, mark: ManOverboard.Mark?,
            locationIssue: ManOverboard.LocationIssue?, positionAge: TimeInterval? = nil, display: LiveDisplay
        ) -> SessionActivityAttributes.ContentState {
            var state = SessionActivityController.finalState(self)
            guard isActive else { return state }
            if let guidance, let fixAt {
                state.manOverboard = "\(display.distance(guidance.distance)) · \(LiveDisplay.course(guidance.bearing))"
                state.manOverboardHasGuidance = true
                state.manOverboardFixAt = fixAt
            } else if let locationIssue {
                state.manOverboard = ManOverboardNotes.locationIssue(locationIssue)
                state.manOverboardHasGuidance = false
                state.manOverboardLocationIssue = true
            } else {
                // "No GPS — last fix N s ago" once fixes stop, rather than a bare "waiting".
                state.manOverboard = ManOverboardNotes.waiting(positionAge: positionAge, hasMark: mark != nil)
                state.manOverboardHasGuidance = false
            }
            state.manOverboardNote = mark.flatMap(ManOverboardNotes.markQuality)
            return state
        }
    }
#endif
