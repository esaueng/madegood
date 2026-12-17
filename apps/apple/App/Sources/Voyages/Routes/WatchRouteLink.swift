#if MADEGOOD_VOYAGES
    import Foundation
    import WatchConnectivity

    /// Sends the route the iPhone is following to the watch (#381): the `RouteGlance` as a
    /// WatchConnectivity message while the watch app is reachable (open on the wrist), at
    /// most every `RouteGlance.interval` unless the waypoint, an alarm or a state changed,
    /// and at once for an alarm. Nothing is queued for later: a glance that can't go now is
    /// stale by the time the watch could show it, and the watch asks for the latest when its
    /// app becomes active (`reply`). Only the person's own paired watch receives it.
    @MainActor
    final class WatchRouteLink {
        static let shared = WatchRouteLink()

        /// The glance now, for the watch's request.
        private(set) var latest: RouteGlance?
        private var lastSent: RouteGlance?
        private var lastSentAt: Date?
        private var sentEnded = true
        /// This run of the app's messages, in order (`RouteGlance.Order`).
        private let link = UUID()
        private let launched: Double
        private var serial = 0

        private let isReachable: @MainActor () -> Bool
        private let transmit: @MainActor ([String: Any]) -> Void
        private let clock: () -> Date

        init(
            isReachable: @escaping @MainActor () -> Bool = {
                WCSession.isSupported() && WCSession.default.activationState == .activated
                    && WCSession.default.isPaired && WCSession.default.isWatchAppInstalled
                    && WCSession.default.isReachable
            },
            transmit: @escaping @MainActor ([String: Any]) -> Void = {
                WCSession.default.sendMessage($0, replyHandler: nil, errorHandler: nil)
            },
            clock: @escaping () -> Date = { Date() }
        ) {
            self.isReachable = isReachable
            self.transmit = transmit
            self.clock = clock
            self.launched = clock().timeIntervalSince1970
        }

        /// The navigator's glance (nil once following stops); `urgent` for an alarm.
        func send(_ glance: RouteGlance?, urgent: Bool) {
            latest = glance
            guard isReachable() else { return }
            guard let glance else {
                if !sentEnded {
                    transmit(message(for: nil))
                    sentEnded = true
                    lastSent = nil
                    lastSentAt = nil
                }
                return
            }
            let now = clock()
            let due =
                urgent || lastSent.map { Self.changed(from: $0, to: glance) } ?? true
                || lastSentAt.map { now.timeIntervalSince($0) >= RouteGlance.interval || $0 > now } ?? true
            guard due else { return }
            transmit(message(for: glance))
            lastSent = glance
            lastSentAt = now
            sentEnded = false
        }

        /// The answer to the watch's request: the glance now, or that nothing is followed.
        func reply() -> [String: Any] {
            if latest != nil { sentEnded = false }
            return message(for: latest)
        }

        /// The next message in order.
        private func message(for glance: RouteGlance?) -> [String: Any] {
            serial += 1
            return RouteGlance.message(for: glance, order: .init(link: link, launched: launched, serial: serial))
        }

        /// A change the watch shows at once: another following, waypoint, alarm or state.
        private static func changed(from old: RouteGlance, to new: RouteGlance) -> Bool {
            old.followID != new.followID || old.waypointNumber != new.waypointNumber
                || old.alarm?.sequence != new.alarm?.sequence || old.isGPSLost != new.isGPSLost
                || old.isOffCourse != new.isOffCourse || old.isFinished != new.isFinished
                || old.isStale != new.isStale
        }
    }
#endif
