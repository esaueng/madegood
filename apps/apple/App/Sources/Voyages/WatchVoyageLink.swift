#if MADEGOOD_VOYAGES
    import Foundation
    import WatchConnectivity
    import WaterKit

    /// Sends the voyage the iPhone is recording to the watch (#126): the `VoyageGlance` as a
    /// WatchConnectivity message while the watch app is reachable (open on the wrist), at
    /// most every `VoyageGlance.interval` unless the voyage, phase, status, latest entry, a
    /// problem or the leg's distance changed. Nothing is queued for later: the watch asks for the latest when its
    /// app becomes active (`reply`), as for the route glance (`WatchRouteLink`). Only the
    /// person's own paired watch receives it.
    @MainActor
    final class WatchVoyageLink {
        static let shared = WatchVoyageLink()

        /// The glance now, for the watch's request.
        private(set) var latest: VoyageGlance?
        private var lastSent: VoyageGlance?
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

        /// The recorder's glance (nil when no leg records and no voyage waits to leave).
        func send(_ glance: VoyageGlance?) {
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
            guard glance != lastSent else { return }
            let now = clock()
            let due =
                lastSent.map { Self.changed(from: $0, to: glance) } ?? true
                || lastSentAt.map { now.timeIntervalSince($0) >= VoyageGlance.interval || $0 > now } ?? true
            guard due else { return }
            transmit(message(for: glance))
            lastSent = glance
            lastSentAt = now
            sentEnded = false
        }

        /// Whether the watch app is in reach now: only then is the glance worth its cost.
        var canReach: Bool { isReachable() }

        /// Called when the watch asks, before the answer: the recorder publishes again, which
        /// starts reading the leg's distance if it is due now that the watch is in reach.
        var onRequest: (@MainActor () -> Void)?

        /// The answer to the watch's request: the glance now, or that there is none.
        func reply() -> [String: Any] {
            onRequest?()
            if latest != nil { sentEnded = false }
            return message(for: latest)
        }

        private func message(for glance: VoyageGlance?) -> [String: Any] {
            serial += 1
            return VoyageGlance.message(for: glance, order: .init(link: link, launched: launched, serial: serial))
        }

        /// A change the watch shows at once: another voyage, phase, status, entry, engine state
        /// or problem, or a leg distance read again (at most once a minute,
        /// `LegDistanceReader`, and after it no fix may come to carry it).
        private static func changed(from old: VoyageGlance, to new: VoyageGlance) -> Bool {
            old.voyageID != new.voyageID || old.phase != new.phase || old.status != new.status
                || old.legStartedAt != new.legStartedAt || old.lastEntry != new.lastEntry
                || old.problem != new.problem || old.legDistance != new.legDistance
                || old.engineRunning != new.engineRunning
        }
    }

    /// The iPhone's record of one-tap entries from the watch (#126), kept in user defaults:
    /// the IDs of those it saved, so one that arrives again (a message whose reply was lost,
    /// then queued) is not logged twice, even after the entry was deleted; and the queued
    /// ones it couldn't save yet, which the watch no longer holds, to try again.
    struct WatchEntryInbox: Codable, Equatable {
        /// Saved IDs remembered: far more than the watch could send twice.
        static let savedKept = 1000
        static let pendingKept = 200
        static let defaultsKey = "voyageWatchEntries"

        private(set) var saved: [UUID] = []
        private(set) var pending: [VoyageQuickEntry] = []

        func hasSaved(_ id: UUID) -> Bool { saved.contains(id) }

        mutating func saved(_ id: UUID) {
            pending.removeAll { $0.id == id }
            guard !hasSaved(id) else { return }
            saved.append(id)
            if saved.count > Self.savedKept { saved.removeFirst(saved.count - Self.savedKept) }
        }

        /// Keeps a queued entry that couldn't be saved yet.
        mutating func hold(_ entry: VoyageQuickEntry) {
            guard !hasSaved(entry.id), !pending.contains(where: { $0.id == entry.id }) else { return }
            pending.append(entry)
            if pending.count > Self.pendingKept { pending.removeFirst(pending.count - Self.pendingKept) }
        }

        /// Forgets an entry that will never be saved.
        mutating func drop(_ id: UUID) {
            pending.removeAll { $0.id == id }
        }

        static func load(from defaults: UserDefaults) -> WatchEntryInbox {
            defaults.data(forKey: defaultsKey).flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? .init()
        }

        func save(to defaults: UserDefaults) {
            guard let data = try? JSONEncoder().encode(self) else { return }
            defaults.set(data, forKey: Self.defaultsKey)
        }
    }

    extension VoyageQuickEntry {
        /// Why the iPhone doesn't save an entry from the watch.
        enum Refusal: Error, Equatable {
            case unknownVoyage
            case clockAhead
            /// The library changed after the records to change were chosen: try again.
            case changedMeanwhile
        }

        /// The log entry for this tap in `voyage`: the event at the time it was tapped, with
        /// the position, course and speed of `fixes` (the active leg's recent ones, when
        /// `voyage` is the one recording) and the barometer, as for a tap on the iPhone
        /// (`VoyageQuickLog.entry`), under this entry's ID. Nil when `voyage` already holds it:
        /// the watch may send one entry twice.
        func logEntry(
            in voyage: Voyage?, fixes: [VoyagePosition], barometer: VoyageQuickLog.Barometer?, now: TimeInterval
        ) throws(Refusal) -> VoyageLogEntry? {
            guard let voyage, voyage.id == voyageID else { throw .unknownVoyage }
            guard !voyage.log.contains(where: { $0.id == id }) else { return nil }
            guard time <= now + Self.maxAhead else { throw .clockAhead }
            let made = VoyageQuickLog.entry(kind, at: time, recent: fixes, log: voyage.log, barometer: barometer)
            return VoyageLogEntry(id: id, time: made.time, position: made.position, fields: made.fields, kind: made.kind)
        }

        /// The log entries saving this tap in `voyage` writes: its own, and the later ones
        /// whose reefs it counts again. Empty when it can't or needn't be saved.
        func records(
            in voyage: Voyage?, fixes: [VoyagePosition], barometer: VoyageQuickLog.Barometer?, now: TimeInterval
        ) -> Set<UUID> {
            guard let voyage, let entry = try? logEntry(in: voyage, fixes: fixes, barometer: barometer, now: now)
            else { return [] }
            return Set([entry.id] + VoyageQuickLog.reefCounts(after: entry, addedTo: voyage.log).map(\.id))
        }

        /// Saves this tap in `store` as it stands now (in the repository's edit, under its
        /// lock, so a version sync wrote a moment ago counts), with the later reefs it counts
        /// again, in one write. False when the voyage already holds it. Throws a `Refusal`,
        /// `changedMeanwhile` when it would write a log entry outside `records` (chosen
        /// before the edit, for the sync ledger), or the store's error.
        func save(
            in store: inout VoyageStore, fixes: [VoyagePosition], barometer: VoyageQuickLog.Barometer?,
            now: TimeInterval, records: Set<UUID>
        ) throws -> Bool {
            let voyage = store.voyages.first { $0.id == voyageID }
            guard let entry = try logEntry(in: voyage, fixes: fixes, barometer: barometer, now: now), let voyage
            else { return false }
            // A tap that arrives late counts the reefs of one-tap entries made after it again.
            let recounted = VoyageQuickLog.reefCounts(after: entry, addedTo: voyage.log)
            guard Set([entry.id] + recounted.map(\.id)).isSubset(of: records) else { throw Refusal.changedMeanwhile }
            try store.addLogEntry(entry, to: voyageID, recounted: recounted)
            return true
        }
    }

    extension VoyageGlance {
        /// The glance for the voyage whose leg records (`leg`), or that waits, moored, for
        /// its next leg (`watching`); nil with neither. `problem` is why recording stopped;
        /// `legDistance` the leg's distance so far.
        static func make(
            voyage: Voyage?, leg: VoyageLeg?, watching: Voyage?, status: String?, lastFix: VoyagePosition?,
            legDistance: Double?, problem: String?
        ) -> VoyageGlance? {
            let phase: Phase
            let shown: Voyage
            if let voyage, let leg, leg.endedAt == nil {
                phase = .underway
                shown = voyage
            } else if let watching {
                phase = .watching
                shown = watching
            } else {
                return nil
            }
            let fix = phase == .underway ? lastFix : nil
            let entry = shown.log.last.map { Entry(title: Self.clipped(Self.title($0)), time: $0.time) }
            var glance = VoyageGlance(
                voyageID: shown.id, voyageName: Self.clipped(shown.name), phase: phase, status: status.map(Self.clipped),
                legStartedAt: phase == .underway ? leg?.startedAt : nil,
                legDistance: phase == .underway ? legDistance : nil,
                speed: fix?.speed.map { min(max($0, 0), 100) }, course: fix?.course.flatMap(Self.course),
                fixAt: fix?.timestamp, lastEntry: entry, problem: problem.map(Self.clipped),
                engineRunning: VoyageQuickLog.engineRunning(shown.log, at: .infinity))
            // A value a glance can't carry is left out rather than the glance.
            if !glance.isValid {
                glance.legDistance = nil
                glance.legStartedAt = glance.legStartedAt.flatMap { (0...1e10).contains($0) ? $0 : nil }
                glance.fixAt = glance.fixAt.flatMap { (0...1e10).contains($0) ? $0 : nil }
                glance.lastEntry = glance.lastEntry.flatMap { (0...1e10).contains($0.time) ? $0 : nil }
            }
            return glance.isValid ? glance : nil
        }

        /// A one-tap entry's event, or a typed or spoken entry's first line of note.
        static func title(_ entry: VoyageLogEntry) -> String {
            if entry.kind != nil { return VoyageLogText.title(entry) }
            let line = entry.text.split(whereSeparator: \.isNewline).first.map(String.init)?
                .trimmingCharacters(in: .whitespaces)
            return line.flatMap { $0.isEmpty ? nil : $0 } ?? "Entry"
        }

        /// A course in 0..<360, nil when unknown.
        private static func course(_ degrees: Double) -> Double? {
            guard degrees.isFinite, degrees >= 0 else { return nil }
            return degrees.truncatingRemainder(dividingBy: 360)
        }

        /// At most 200 Unicode scalars (so at most 200 characters, and 800 bytes, whatever
        /// combining marks the text holds): the watch refuses a message of 16 KiB or more.
        static func clipped(_ text: String) -> String {
            guard text.unicodeScalars.count > 200 else { return text }
            var scalars = String.UnicodeScalarView()
            scalars.append(contentsOf: text.unicodeScalars.prefix(199))
            return String(scalars) + "…"
        }
    }

    /// The active leg's distance so far for the watch's glance (#126), read from the leg's
    /// fixes off the main actor, only while the watch can show it (`wanted`), and at most
    /// every `refreshEvery`: a multi-day leg's journal is long, and the recorder calls this
    /// on every fix. Until a read finishes, the last one's distance (or none) is shown.
    @MainActor
    final class LegDistanceReader {
        static let refreshEvery: TimeInterval = 60

        private var known: (leg: UUID, metres: Double)?
        /// The last read started, failed or not: a journal that can't be read is tried again
        /// a minute later, not on every fix.
        private var tried: (leg: UUID, at: TimeInterval)?
        private var reading = false
        private let read: @Sendable (VoyageLeg) async -> Double?
        /// Called on the main actor once a read has finished with a distance.
        var onRead: (@MainActor () -> Void)?

        /// `read` runs off the main actor.
        init(read: @escaping @Sendable (VoyageLeg) async -> Double?) {
            self.read = read
        }

        /// The distance known for `leg` at `now` (Unix s), starting a read when `wanted` and
        /// the last read of this leg started `refreshEvery` or more ago (or none did).
        func distance(for leg: VoyageLeg, now: TimeInterval, wanted: Bool) -> Double? {
            let last = tried?.leg == leg.id ? tried : nil
            let due = last.map { !(0..<Self.refreshEvery).contains(now - $0.at) } ?? true
            if wanted, due, !reading {
                reading = true
                tried = (leg.id, now)
                let read = self.read
                Task { [weak self] in
                    let metres = await read(leg)
                    guard let self else { return }
                    self.reading = false
                    guard let metres else { return }
                    self.known = (leg.id, metres)
                    self.onRead?()
                }
            }
            return known?.leg == leg.id ? known?.metres : nil
        }
    }
#endif
