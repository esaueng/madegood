#if MADEGOOD_VOYAGES
    import Foundation
    import WaterKit

    /// Takes the watch's man-overboard marks sent outside a mirrored session (#126,
    /// `WatchManOverboardMarks`), as the phone takes a mirrored session's
    /// (`ManOverboard.applyMirrored`): a new mark becomes the phone's too, with the
    /// man-overboard haptic, and stays until cleared. A snapshot older than one already
    /// taken from the same watch is dropped: a queued one can arrive after a newer
    /// message, and must not bring back a mark the watch cleared in between. A new mark
    /// refused at `ManOverboard.markLimit` is kept, and offered again once a mark is
    /// cleared here (`retry`), since the watch sends again only on a change.
    @MainActor
    enum WatchManOverboardReceiver {
        static let defaultsKey = "manOverboard.watchLinks"
        /// Watches (links) whose last sequence is kept.
        static let linksKept = 8

        /// One watch: its last snapshot's sequence, and the new marks in that snapshot
        /// refused at the limit.
        struct Link: Codable, Equatable {
            var link: UUID
            var sequence: UInt64
            var refused: [ManOverboard.Mark]
        }

        /// Applies `snapshot`. Returns whether it adopted a new mark.
        @discardableResult
        static func receive(
            _ snapshot: WatchManOverboardMarks, manOverboard: ManOverboard = .shared,
            defaults: UserDefaults = .standard,
            playHaptic: (Haptics.Event) -> Void = { Haptics.play($0) }
        ) -> Bool {
            var links = links(in: defaults)
            if let last = links.first(where: { $0.link == snapshot.link }), snapshot.sequence <= last.sequence {
                return false
            }
            let result = manOverboard.applyMirroredMarks(
                snapshot.marks, clearedByWatch: snapshot.cleared, sessionID: snapshot.link, sequence: snapshot.sequence)
            links.removeAll { $0.link == snapshot.link }
            links.append(Link(link: snapshot.link, sequence: snapshot.sequence, refused: result.refused))
            save(links, in: defaults)
            if result.adopted { playHaptic(.manOverboard) }
            return result.adopted
        }

        /// Offers again the marks refused at the limit, after the marks here changed: taken
        /// now if a mark was cleared since. One the watch has cleared since, as any
        /// snapshot said, is not taken (`ManOverboard.mirrorUpdate`). Returns whether it
        /// adopted a mark.
        @discardableResult
        static func retry(
            manOverboard: ManOverboard = .shared, defaults: UserDefaults = .standard,
            playHaptic: (Haptics.Event) -> Void = { Haptics.play($0) }
        ) -> Bool {
            var links = links(in: defaults)
            guard manOverboard.marks.count < ManOverboard.markLimit, links.contains(where: { !$0.refused.isEmpty })
            else { return false }
            var adopted = false
            for index in links.indices where !links[index].refused.isEmpty {
                let result = manOverboard.applyMirroredMarks(
                    links[index].refused, sessionID: links[index].link, sequence: links[index].sequence)
                links[index].refused = result.refused
                adopted = adopted || result.adopted
            }
            save(links, in: defaults)
            if adopted { playHaptic(.manOverboard) }
            return adopted
        }

        private static func links(in defaults: UserDefaults) -> [Link] {
            defaults.data(forKey: defaultsKey).flatMap { try? JSONDecoder().decode([Link].self, from: $0) } ?? []
        }

        private static func save(_ links: [Link], in defaults: UserDefaults) {
            if let data = try? JSONEncoder().encode(Array(links.suffix(linksKept))) {
                defaults.set(data, forKey: defaultsKey)
            }
        }
    }

    /// Man overboard in the voyage log (#126): each mark made or taken on the iPhone while
    /// it records a leg or waits for the next one goes in that voyage's log, under the
    /// mark's ID, at the time of the press and the pinned position. A pin moved toward the
    /// press later (`ManOverboard`'s refinement) moves the entry's position too; an entry
    /// the user deleted stays deleted.
    enum VoyageManOverboardLog {
        struct Changes: Equatable {
            var add: [VoyageLogEntry] = []
            var update: [VoyageLogEntry] = []
        }

        /// What to add to and update in `voyage`'s log for `marks`. `logged` are the marks
        /// logged before, in any voyage. Only marks pressed since the voyage's first leg
        /// started count: one left from before the voyage isn't its.
        private static let approximate = ", approximate position"
        /// The texts `entry` writes.
        private static let texts: Set<String> = {
            let plain = ["Man overboard", "Man overboard (Apple Watch)"]
            return Set(plain + plain.map { $0 + approximate })
        }()

        static func changes(for marks: [ManOverboard.Mark], in voyage: Voyage, logged: Set<UUID>) -> Changes {
            var changes = Changes()
            guard let start = voyage.legs.map(\.startedAt).min() else { return changes }
            for mark in marks {
                guard let id = mark.id, mark.markedAt.timeIntervalSince1970 >= start else { continue }
                let entry = entry(for: mark, id: id)
                if let existing = voyage.log.first(where: { $0.id == id }) {
                    var moved = existing
                    moved.position = entry.position
                    // "approximate position" goes with a refined pin, unless the user
                    // rewrote the text.
                    if texts.contains(existing.text) { moved.text = entry.text }
                    if moved != existing { changes.update.append(moved) }
                } else if !logged.contains(id) {
                    changes.add.append(entry)
                }
            }
            return changes
        }

        static func entry(for mark: ManOverboard.Mark, id: UUID) -> VoyageLogEntry {
            var text = "Man overboard"
            if mark.origin == .watch { text += " (Apple Watch)" }
            if mark.isApproximate == true { text += approximate }
            let position = VoyagePosition(
                timestamp: mark.positionAt.timeIntervalSince1970, latitude: mark.latitude, longitude: mark.longitude,
                horizontalAccuracy: mark.positionAccuracy ?? -1, speed: nil, course: nil)
            return VoyageLogEntry(id: id, time: mark.markedAt.timeIntervalSince1970, position: position, text: text)
        }
    }
#endif
