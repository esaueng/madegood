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
        static let defaultsKey = "manOverboard.watchLinkSequences"
        /// Watches (links) whose last sequence is kept.
        static let linksKept = 8

        /// Applies `snapshot`. Returns whether it adopted a new mark.
        ///
        /// The app may stop after any write (#402), so an accepted snapshot is saved first,
        /// then its sequence, then what it changes, and goes last. Older snapshots are refused
        /// as soon as it is accepted, and `finish` completes it without another delivery.
        @discardableResult
        static func receive(
            _ snapshot: WatchManOverboardMarks, manOverboard: ManOverboard = .shared,
            defaults: UserDefaults = .standard,
            playHaptic: (Haptics.Event) -> Void = { Haptics.play($0) }
        ) -> Bool {
            finish(manOverboard: manOverboard, defaults: defaults, playHaptic: playHaptic)
            if let last = lastSequence(of: snapshot.link, in: defaults), snapshot.sequence <= last { return false }
            if let data = try? JSONEncoder().encode(snapshot) {
                defaults.set(data, forKey: ManOverboard.unfinishedWatchSnapshotKey)
            }
            return apply(snapshot, manOverboard: manOverboard, defaults: defaults, playHaptic: playHaptic)
        }

        /// Completes the snapshot the app stopped in the middle of, if any: at launch, before
        /// the user can change a mark, and before the next snapshot is judged. What it had
        /// saved is not done twice (`ManOverboard.applyMirrored`). One that can't be read is
        /// dropped, and so is one older than the saved sequence, left while a build that
        /// doesn't know it took newer ones. Returns whether it adopted a mark.
        @discardableResult
        static func finish(
            manOverboard: ManOverboard = .shared, defaults: UserDefaults = .standard,
            playHaptic: (Haptics.Event) -> Void = { Haptics.play($0) }
        ) -> Bool {
            let key = ManOverboard.unfinishedWatchSnapshotKey
            guard let saved = defaults.object(forKey: key) else { return false }
            guard let data = saved as? Data,
                let snapshot = try? JSONDecoder().decode(WatchManOverboardMarks.self, from: data),
                lastSequence(of: snapshot.link, in: defaults).map({ $0 <= snapshot.sequence }) ?? true
            else {
                defaults.removeObject(forKey: key)
                return false
            }
            return apply(snapshot, manOverboard: manOverboard, defaults: defaults, playHaptic: playHaptic)
        }

        /// Applies a snapshot that is saved as unfinished.
        private static func apply(
            _ snapshot: WatchManOverboardMarks, manOverboard: ManOverboard, defaults: UserDefaults,
            playHaptic: (Haptics.Event) -> Void
        ) -> Bool {
            if lastSequence(of: snapshot.link, in: defaults) != snapshot.sequence {
                let key = snapshot.link.uuidString
                let others = sequences(in: defaults).filter { $0.first != key }
                defaults.set(
                    Array((others + [[key, String(snapshot.sequence)]]).suffix(linksKept)), forKey: defaultsKey)
            }
            let adopted = manOverboard.applyMirroredMarks(
                snapshot.marks, clearedByWatch: snapshot.cleared, sessionID: snapshot.link, sequence: snapshot.sequence,
                keepRefused: true
            ).adopted
            defaults.removeObject(forKey: ManOverboard.unfinishedWatchSnapshotKey)
            if adopted { playHaptic(.manOverboard) }
            return adopted
        }

        private static func sequences(in defaults: UserDefaults) -> [[String]] {
            defaults.array(forKey: defaultsKey) as? [[String]] ?? []
        }

        private static func lastSequence(of link: UUID, in defaults: UserDefaults) -> UInt64? {
            sequences(in: defaults).first { $0.first == link.uuidString }.flatMap(\.last).flatMap(UInt64.init)
        }

        /// Offers again the marks refused at the limit, after the marks here changed and at
        /// launch, as the app may have stopped before it did (`ManOverboard.retryRefused`).
        /// Returns whether it adopted a mark.
        @discardableResult
        static func retry(
            manOverboard: ManOverboard = .shared, playHaptic: (Haptics.Event) -> Void = { Haptics.play($0) }
        ) -> Bool {
            let adopted = manOverboard.retryRefused()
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
