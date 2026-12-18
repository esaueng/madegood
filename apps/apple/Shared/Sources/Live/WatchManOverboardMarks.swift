#if MADEGOOD_VOYAGES
    import Foundation

    /// The watch's man-overboard marks for the iPhone outside a mirrored session (#126,
    /// docs/voyage-recording.md, "On the watch"): during a voyage the iPhone records and the
    /// watch runs no session, so the workout mirror (`WorkoutMirrorSnapshot`) is not there to
    /// carry them. The watch sends its marks and the ones it cleared whenever they change,
    /// as a WatchConnectivity message while the iPhone is in reach and queued
    /// (`transferUserInfo`, delivered in order) otherwise or when the message fails. The
    /// iPhone follows them as it follows a mirrored session's (`ManOverboard.applyMirrored`),
    /// with `link` as the session and `sequence` as its order: a mark is adopted once, by
    /// ID; an adopted one is cleared only by a later snapshot that says the watch cleared it.
    struct WatchManOverboardMarks: Codable, Equatable, Sendable {
        /// This watch's link to the iPhone, kept across launches, so its sequence goes on.
        var link: UUID
        var sequence: UInt64
        var marks: [ManOverboard.Mark]
        var cleared: [UUID]

        static let messageKey = "watchManOverboard"
        /// The iPhone's reply: it applied the snapshot.
        static let appliedKey = "watchManOverboardApplied"

        var message: [String: Any] {
            guard let data = try? JSONEncoder().encode(self) else { return [:] }
            return [Self.messageKey: data]
        }

        /// The snapshot in a message or queued transfer; nil when there is none or it holds
        /// what no watch sends (more marks than `ManOverboard.markLimit`, a position off the
        /// globe).
        static func read(_ message: [String: Any]) -> WatchManOverboardMarks? {
            guard let data = message[messageKey] as? Data, data.count < 64 << 10,
                let snapshot = try? JSONDecoder().decode(WatchManOverboardMarks.self, from: data),
                snapshot.marks.count <= ManOverboard.markLimit, snapshot.cleared.count <= 4 * ManOverboard.memoryLimit,
                snapshot.marks.allSatisfy({
                    (-90...90).contains($0.latitude) && (-180...180).contains($0.longitude)
                })
            else { return nil }
            return snapshot
        }
    }
#endif
