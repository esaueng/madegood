#if MADEGOOD_VOYAGES
    import Foundation
    import WatchConnectivity

    /// Sends the watch's man-overboard marks to the iPhone whenever they change (#126,
    /// `WatchManOverboardMarks`): as a message while the iPhone is in reach, queued with
    /// `transferUserInfo` otherwise or when the message fails, so a mark made during a
    /// voyage, with no session mirrored, still reaches the iPhone. During a session the
    /// mirror carries them too; the iPhone takes each mark once, by ID.
    @MainActor
    final class WatchManOverboardLink {
        static let shared = WatchManOverboardLink()

        private enum Key {
            static let link = "manOverboard.phoneLink"
            static let sequence = "manOverboard.phoneLinkSequence"
        }

        private let defaults: UserDefaults
        private let link: UUID
        /// What was last sent: the same marks and cleared ones aren't sent again.
        private var lastSent: (marks: [ManOverboard.Mark], cleared: [UUID])?

        init(defaults: UserDefaults = .standard) {
            self.defaults = defaults
            if let saved = defaults.string(forKey: Key.link).flatMap(UUID.init(uuidString:)) {
                link = saved
            } else {
                link = UUID()
                defaults.set(link.uuidString, forKey: Key.link)
            }
        }

        /// Sends the marks from now on whenever they change, and once now (an earlier
        /// launch's last change may not have gone out).
        func start(_ manOverboard: ManOverboard = .shared) {
            manOverboard.marksDidChange = { [weak self, weak manOverboard] in
                guard let manOverboard else { return }
                self?.send(marks: manOverboard.marks, cleared: manOverboard.clearedMarkIDs)
            }
            send(marks: manOverboard.marks, cleared: manOverboard.clearedMarkIDs, always: true)
        }

        private func send(marks: [ManOverboard.Mark], cleared: [UUID], always: Bool = false) {
            // The watch's own marks: a mirrored session's sessions never adopt the phone's.
            let own = marks.filter { $0.origin == nil && $0.id != nil }
            if !always, let lastSent, lastSent.marks == own, lastSent.cleared == cleared { return }
            // Nothing to say on a first launch with no marks ever.
            if always, own.isEmpty, cleared.isEmpty { return }
            #if DEBUG
                if ProcessInfo.processInfo.arguments.contains("-demoSession") { return }
            #endif
            let session = WCSession.default
            guard WCSession.isSupported(), session.activationState == .activated else { return }
            lastSent = (own, cleared)
            let sequence = UInt64(max(defaults.integer(forKey: Key.sequence), 0)) + 1
            defaults.set(Int(sequence), forKey: Key.sequence)
            let snapshot = WatchManOverboardMarks(link: link, sequence: sequence, marks: own, cleared: cleared)
            let message = snapshot.message
            guard !message.isEmpty else { return }
            guard session.isReachable else {
                session.transferUserInfo(message)
                return
            }
            session.sendMessage(
                message, replyHandler: { _ in },
                errorHandler: { _ in
                    // Not delivered, or the reply was lost: queued too. The iPhone takes each
                    // mark once, and an older snapshot never undoes a newer one.
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { _ = WCSession.default.transferUserInfo(message) }
                    }
                })
        }
    }
#endif
