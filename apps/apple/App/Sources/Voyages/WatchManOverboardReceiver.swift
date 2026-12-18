#if MADEGOOD_VOYAGES
    import Foundation
    import WaterKit

    /// Takes the watch's man-overboard marks sent outside a mirrored session (#126,
    /// `WatchManOverboardMarks`), as the phone takes a mirrored session's
    /// (`ManOverboard.applyMirrored`): a new mark becomes the phone's too, with the
    /// man-overboard haptic, and stays until cleared. A snapshot older than one already
    /// taken from the same watch is dropped: a queued one can arrive after a newer
    /// message, and must not bring back a mark the watch cleared in between. Each watch's
    /// last snapshot is kept: a mark refused at `ManOverboard.markLimit` is taken from it
    /// once a mark is cleared here (`retry`), since the watch sends again only on a change.
    @MainActor
    enum WatchManOverboardReceiver {
        static let defaultsKey = "manOverboard.watchLinkSnapshots"
        /// Watches (links) whose last snapshot is kept.
        static let linksKept = 8

        /// Applies `snapshot`. Returns whether it adopted a new mark.
        @discardableResult
        static func receive(
            _ snapshot: WatchManOverboardMarks, manOverboard: ManOverboard = .shared,
            defaults: UserDefaults = .standard,
            playHaptic: (Haptics.Event) -> Void = { Haptics.play($0) }
        ) -> Bool {
            var kept = snapshots(in: defaults)
            if let last = kept.first(where: { $0.link == snapshot.link }), snapshot.sequence <= last.sequence {
                return false
            }
            kept.removeAll { $0.link == snapshot.link }
            kept.append(snapshot)
            if let data = try? JSONEncoder().encode(Array(kept.suffix(linksKept))) {
                defaults.set(data, forKey: defaultsKey)
            }
            return apply(snapshot, manOverboard: manOverboard, playHaptic: playHaptic)
        }

        /// Applies each watch's last snapshot again, after the marks here changed: a mark
        /// refused at the limit is taken now if a mark was cleared since. Nothing else
        /// changes: a mark taken once, or cleared here, is not taken again, and a clear or
        /// a moved pin needs a later snapshot. Returns whether it adopted a mark.
        @discardableResult
        static func retry(
            manOverboard: ManOverboard = .shared, defaults: UserDefaults = .standard,
            playHaptic: (Haptics.Event) -> Void = { Haptics.play($0) }
        ) -> Bool {
            guard manOverboard.marks.count < ManOverboard.markLimit else { return false }
            var adopted = false
            for snapshot in snapshots(in: defaults) {
                adopted = apply(snapshot, manOverboard: manOverboard, playHaptic: playHaptic) || adopted
            }
            return adopted
        }

        private static func snapshots(in defaults: UserDefaults) -> [WatchManOverboardMarks] {
            defaults.data(forKey: defaultsKey).flatMap {
                try? JSONDecoder().decode([WatchManOverboardMarks].self, from: $0)
            }
                ?? []
        }

        private static func apply(
            _ snapshot: WatchManOverboardMarks, manOverboard: ManOverboard, playHaptic: (Haptics.Event) -> Void
        ) -> Bool {
            let adopted = manOverboard.applyMirrored(
                snapshot.marks, clearedByWatch: snapshot.cleared, sessionID: snapshot.link, sequence: snapshot.sequence)
            if adopted { playHaptic(.manOverboard) }
            return adopted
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
