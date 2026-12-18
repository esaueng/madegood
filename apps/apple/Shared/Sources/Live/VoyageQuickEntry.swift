#if MADEGOOD_VOYAGES
    import Foundation
    import WaterKit

    /// A one-tap log entry made on the watch (#126, docs/voyage-recording.md, "On the
    /// watch"): the event and when it was tapped, for the voyage the watch's glance shows.
    /// The watch sends it as a WatchConnectivity message while the iPhone is in reach, and
    /// queued (`transferUserInfo`) otherwise or when the message fails. The iPhone saves it
    /// as a log entry with this `id`, so one sent both ways is logged once.
    struct VoyageQuickEntry: Codable, Equatable, Sendable {
        var id: UUID
        var voyageID: UUID
        var kind: VoyageLogKind
        /// When it was tapped, Unix s.
        var time: Double

        /// The kinds the watch offers: each one-tap event, the engine as the log last gave
        /// it (Engine Off while it runs). The hourly entry is the phone's own.
        static func kinds(engineRunning: Bool) -> [VoyageLogKind] {
            [engineRunning ? .engineOff : .engineOn, .reef, .shakeOutReef, .sailChange, .waypointPassed, .watchChange]
        }

        /// The iPhone takes an entry tapped at most this far ahead of its own clock, s.
        static let maxAhead: TimeInterval = 300

        /// WatchConnectivity keys: the entry, and the iPhone's reply.
        static let messageKey = "voyageQuickEntry"
        static let savedKey = "voyageQuickEntrySaved"
        static let errorKey = "voyageQuickEntryError"

        var message: [String: Any] {
            guard let data = try? JSONEncoder().encode(self) else { return [:] }
            return [Self.messageKey: data]
        }

        /// The entry in a message or queued transfer; nil when there is none or it isn't one
        /// the watch can make.
        static func read(_ message: [String: Any]) -> VoyageQuickEntry? {
            guard let data = message[messageKey] as? Data, data.count < 1 << 10,
                let entry = try? JSONDecoder().decode(VoyageQuickEntry.self, from: data),
                entry.kind != .hourly, (0...1e10).contains(entry.time)
            else { return nil }
            return entry
        }

        /// The iPhone's reply: saved (error nil), or why not.
        static func reply(error: String?) -> [String: Any] {
            if let error { [errorKey: String(error.prefix(200))] } else { [savedKey: true] }
        }

        enum Outcome: Equatable, Sendable {
            case saved
            case refused(String)
        }

        static func outcome(of reply: [String: Any]) -> Outcome? {
            if reply[savedKey] as? Bool == true { return .saved }
            return (reply[errorKey] as? String).map { .refused($0) }
        }
    }

    extension VoyageLogKind {
        /// A one-tap button's title.
        var buttonTitle: String {
            switch self {
            case .engineOn: "Engine On"
            case .engineOff: "Engine Off"
            case .reef: "Reef"
            case .shakeOutReef: "Shake Out"
            case .sailChange: "Sail Change"
            case .waypointPassed: "Waypoint"
            case .watchChange: "Watch Change"
            case .hourly: "Hourly"
            }
        }

        /// A one-tap button's SF Symbol.
        var symbol: String {
            switch self {
            case .engineOn, .engineOff: "engine.combustion"
            case .reef: "arrow.down.to.line"
            case .shakeOutReef: "arrow.up.to.line"
            case .sailChange: "sailboat"
            case .waypointPassed: "mappin.and.ellipse"
            case .watchChange: "person.2"
            case .hourly: "clock"
            }
        }
    }
#endif
