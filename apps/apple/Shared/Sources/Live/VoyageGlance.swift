#if MADEGOOD_VOYAGES
    import Foundation
    import WaterKit

    /// What the watch shows of the voyage the iPhone is recording (#126, docs/voyage-recording.md,
    /// "On the watch"): the voyage, whether a leg is recording or the boat is moored waiting
    /// to leave, the leg's start and distance so far, the last fix's speed and course over
    /// ground, the latest log entry, whether the engine runs, and a problem that stopped
    /// recording. The iPhone sends it
    /// over WatchConnectivity while the watch app is reachable, at most every `interval`
    /// unless something the watch shows at once changed, and the watch asks for it when its
    /// app becomes active, as for the route glance (`RouteGlance`, ordered by
    /// `RouteGlance.Order`). SI units: m, m/s, degrees true, Unix s.
    struct VoyageGlance: Codable, Equatable, Sendable {
        enum Phase: String, Codable, Sendable {
            /// A leg is recording.
            case underway
            /// No leg: the voyage waits, moored, for the next leg to start by itself.
            case watching
        }

        struct Entry: Codable, Equatable, Sendable {
            var title: String
            var time: Double
        }

        var voyageID: UUID
        var voyageName: String
        var phase: Phase
        /// Where the boat stands for legs that start and end by themselves ("Under way",
        /// "Moored"), nil otherwise.
        var status: String?
        /// The leg recording: when it started, and its distance so far.
        var legStartedAt: Double?
        var legDistance: Double?
        /// The leg's last saved fix: Doppler speed over ground, course over ground (true), and
        /// when it was measured.
        var speed: Double?
        var course: Double?
        var fixAt: Double?
        /// The voyage's latest log entry.
        var lastEntry: Entry?
        /// Why the iPhone isn't recording (location off, say), in the phone's words.
        var problem: String?
        /// Whether the engine runs, as the voyage's log last gave it: the watch offers Engine
        /// Off while it does (`VoyageQuickEntry.kinds`). Nil from an iPhone build before it.
        var engineRunning: Bool? = nil

        /// How often the phone sends a glance whose changes can wait, s.
        static let interval: TimeInterval = 5
        /// The watch hides a glance it has heard nothing new about for this long, s.
        static let keptFor: TimeInterval = 5 * 60
        /// A fix older than this shows its speed and course as old, s.
        static let fixFreshFor: TimeInterval = 60

        /// "Leg recording · Under way" or "Waiting to leave · Moored"; "Recording stopped" or
        /// "Watching stopped" when the iPhone isn't (`problem`).
        var phaseText: String {
            if problem != nil { return phase == .underway ? "Recording stopped" : "Watching stopped" }
            let text = phase == .underway ? "Leg recording" : "Waiting to leave"
            return [text, status].compactMap { $0 }.joined(separator: " · ")
        }

        /// WatchConnectivity message keys.
        static let messageKey = "voyageGlance"
        static let endedKey = "voyageGlanceEnded"
        static let requestKey = "voyageGlanceRequest"

        /// The message the phone sends: the glance, or that nothing is recorded or watched,
        /// and its order.
        static func message(for glance: VoyageGlance?, order: RouteGlance.Order) -> [String: Any] {
            var message: [String: Any] =
                if let glance, let data = try? JSONEncoder().encode(glance) { [messageKey: data] } else {
                    [endedKey: true]
                }
            message[RouteGlance.linkKey] = order.link.uuidString
            message[RouteGlance.launchedKey] = order.launched
            message[RouteGlance.serialKey] = order.serial
            return message
        }

        enum Received: Equatable, Sendable {
            case glance(VoyageGlance)
            case ended
        }

        static func read(_ message: [String: Any]) -> Received? {
            if message[endedKey] as? Bool == true { return .ended }
            guard let data = message[messageKey] as? Data, data.count < 16 << 10,
                let glance = try? JSONDecoder().decode(VoyageGlance.self, from: data), glance.isValid
            else { return nil }
            return .glance(glance)
        }

        /// A message from the phone with its order: none without a valid order.
        static func readOrdered(_ message: [String: Any]) -> (received: Received, order: RouteGlance.Order)? {
            guard let received = read(message), let order = RouteGlance.Order(of: message) else { return nil }
            return (received, order)
        }

        /// Plain values only: short texts, distances from 0 to 100 000 km, speeds up to
        /// 100 m/s, a course from 0 to 360 and times from 1970 to 2286.
        var isValid: Bool {
            let texts = [voyageName, status ?? "", lastEntry?.title ?? "", problem ?? ""]
            let times = [legStartedAt, fixAt, lastEntry?.time].compactMap { $0 }
            return texts.allSatisfy { $0.count <= 200 } && times.allSatisfy { (0...1e10).contains($0) }
                && (legDistance.map { (0...1e8).contains($0) } ?? true)
                && (speed.map { (0...100).contains($0) } ?? true)
                && (course.map { (0...360).contains($0) } ?? true)
        }
    }
#endif
