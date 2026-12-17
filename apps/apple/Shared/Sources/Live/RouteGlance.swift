#if MADEGOOD_VOYAGES
    import Foundation
    import WaterKit

    /// What the watch shows of the route the iPhone is following (#381, docs/metrics.md,
    /// "Following a route"): the next waypoint, its bearing (as the phone's setting shows it,
    /// true or magnetic), distance, cross-track error with the side to steer, ETA, and the
    /// latest alarm. The iPhone sends it over WatchConnectivity while the watch app is
    /// reachable, at most every `interval` unless something changed; the watch asks for it when
    /// its app becomes active. Distances in m, times in Unix s. Not for navigation.
    struct RouteGlance: Codable, Equatable, Sendable {
        struct Alarm: Codable, Equatable, Sendable {
            enum Kind: String, Codable, Sendable {
                case offCourse
                case gpsLost
                case arrival
                case routeEnd
            }

            var kind: Kind
            /// Counts up within one following (`followID`): the watch plays each alarm once.
            var sequence: Int
            /// The phone's sentence, for the banner.
            var text: String
            var at: Double

            /// The same haptics as on the phone, through the watch's `HapticGate`.
            var haptic: Haptics.Event {
                switch kind {
                case .offCourse, .gpsLost: .routeWarning
                case .arrival, .routeEnd: .routeArrival
                }
            }
        }

        /// A new value each time the phone starts following a route.
        var followID: UUID
        var routeName: String
        var waypointName: String
        /// 1-based.
        var waypointNumber: Int
        var waypointCount: Int
        /// "045°T" or "041°M"; nil without a position.
        var bearing: String?
        var distance: Double?
        /// Off the leg, m (always ≥ 0), and which way to steer back.
        var crossTrack: Double?
        var steer: SteerSide?
        var eta: Double?
        /// The fix the reading comes from.
        var fixAt: Double?
        var isStale = false
        var isGPSLost = false
        var isOffCourse = false
        var isFinished = false
        var alarm: Alarm?

        /// How often the phone sends an unchanged glance, s.
        static let interval: TimeInterval = 2
        /// An alarm older than this when it reaches the watch plays no haptic, s.
        static let alarmFreshness: TimeInterval = 15
        /// The watch hides a glance it has heard nothing new about for this long, s.
        static let keptFor: TimeInterval = 5 * 60

        /// WatchConnectivity message keys.
        static let messageKey = "routeGlance"
        static let endedKey = "routeGlanceEnded"
        static let requestKey = "routeGlanceRequest"

        static let linkKey = "routeGlanceLink"
        static let serialKey = "routeGlanceSerial"

        /// Where a message stands among the phone's messages: pushes and replies to the
        /// watch's requests can arrive out of order, and the watch keeps only the newest.
        /// `link` is new each time the phone app starts; `serial` counts up within it.
        struct Order: Equatable, Sendable {
            var link: UUID
            var serial: Int

            init(link: UUID, serial: Int) {
                self.link = link
                self.serial = serial
            }

            /// A message's order, if it has a valid one.
            init?(of message: [String: Any]) {
                guard let text = message[RouteGlance.linkKey] as? String, let link = UUID(uuidString: text),
                    let serial = message[RouteGlance.serialKey] as? Int
                else { return nil }
                self.init(link: link, serial: serial)
            }
        }

        /// The message the phone sends: the glance, or that following ended, and its order.
        static func message(for glance: RouteGlance?, order: Order? = nil) -> [String: Any] {
            var message: [String: Any] =
                if let glance, let data = try? JSONEncoder().encode(glance) { [messageKey: data] } else {
                    [endedKey: true]
                }
            if let order {
                message[linkKey] = order.link.uuidString
                message[serialKey] = order.serial
            }
            return message
        }

        /// What a message from the phone says: a glance, `.ended`, or nothing this type knows.
        enum Received: Equatable, Sendable {
            case glance(RouteGlance)
            case ended
        }

        static func read(_ message: [String: Any]) -> Received? {
            if message[endedKey] as? Bool == true { return .ended }
            guard let data = message[messageKey] as? Data, data.count < 16 << 10,
                let glance = try? JSONDecoder().decode(RouteGlance.self, from: data), glance.isValid
            else { return nil }
            return .glance(glance)
        }

        /// Plain values only: short texts, a waypoint within the route, distances from 0 to
        /// 100 000 km and times from 1970 to 2286, so no value overflows a display.
        var isValid: Bool {
            let texts = [routeName, waypointName, bearing ?? "", alarm?.text ?? ""]
            let distances = [distance, crossTrack].compactMap { $0 }
            let times = [eta, fixAt, alarm?.at].compactMap { $0 }
            return texts.allSatisfy { $0.count <= 200 } && distances.allSatisfy { (0...1e8).contains($0) }
                && times.allSatisfy { (0...1e10).contains($0) }
                && (1...10_000).contains(waypointCount) && (1...waypointCount).contains(waypointNumber)
                && (alarm.map { $0.sequence >= 1 } ?? true)
        }
    }

    /// Which of the phone's messages the watch takes (#381): only one newer than the last it
    /// took from the same run of the phone app. One without an order is taken.
    struct RouteGlanceOrdering: Sendable {
        private var last: RouteGlance.Order?

        mutating func accept(_ order: RouteGlance.Order?) -> Bool {
            guard let order else { return true }
            if let last, last.link == order.link, order.serial <= last.serial { return false }
            last = order
            return true
        }
    }

    /// Which of the phone's alarms the watch plays (#381): each once per following, and none
    /// older than `RouteGlance.alarmFreshness` when it arrives (the watch app just opened,
    /// say), so a glance sent again or asked for never repeats a haptic.
    struct RouteAlarmJudge: Sendable {
        private var follow: UUID?
        private var sequence = 0

        /// Whether to play `alarm` of following `follow` at `now` (Unix s).
        mutating func shouldPlay(_ alarm: RouteGlance.Alarm, of follow: UUID, now: Double) -> Bool {
            if self.follow == follow, alarm.sequence <= sequence { return false }
            self.follow = follow
            sequence = alarm.sequence
            return abs(now - alarm.at) <= RouteGlance.alarmFreshness
        }
    }
#endif
