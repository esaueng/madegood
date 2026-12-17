#if os(iOS) && MADEGOOD_VOYAGES
    import ActivityKit
    import Foundation

    /// The Lock Screen and Dynamic Island Live Activity while following a route (Voyages,
    /// Debug builds). Values are formatted for display, so the widget needs no units logic.
    /// Not for navigation.
    struct VoyageActivityAttributes: ActivityAttributes {
        struct ContentState: Codable, Hashable {
            /// The active waypoint's name; the last one once finished.
            var waypoint: String
            /// Distance to it, "0.42 nm", or "–" before a fix.
            var distance: String
            /// Bearing to it, "045°T" or "041°M", or "–".
            var bearing: String
            /// When the boat reaches it at the current VMC; nil while not closing.
            var eta: Date? = nil
            /// "GPS lost" or "Off course · 150 m" while that lasts.
            var alarm: String? = nil
            /// When the fix behind the values was measured; the stale date follows it.
            var fixAt: Date? = nil
            /// The route's last waypoint was reached.
            var isFinished = false
        }

        var routeName: String
    }
#endif
