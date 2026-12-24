import Foundation
import WaterKit

// The sessions Siri, Shortcuts and Spotlight can ask about (#293), kept free of App Intents
// so other features that answer questions about the logbook can reuse the same queries.
// The app computes every answer from the recordings on this phone; nothing leaves it.

/// One session in History, reduced to its headline numbers. Values stay SI (metres,
/// seconds) until display. It carries no position: no fixes, route or place.
struct SessionDigest: Sendable, Hashable, Identifiable {
    var id: UUID
    var sport: Sport
    var startedAt: Date
    /// Distance while not paused, m.
    var distance: Double
    /// The session's total time, as session detail shows it, s.
    var duration: Double
    /// Time not paused, s.
    var movingTime: Double
    /// Best 10 s mean Doppler speed, m/s.
    var maxSpeed10s: Double?

    init(
        id: UUID, sport: Sport, startedAt: Date, distance: Double, duration: Double, movingTime: Double,
        maxSpeed10s: Double? = nil
    ) {
        self.id = id
        self.sport = sport
        self.startedAt = startedAt
        self.distance = distance
        self.duration = duration
        self.movingTime = movingTime
        self.maxSpeed10s = maxSpeed10s
    }

    /// A History row with an analysis; nil while it is receiving or analyzing. Its date is the
    /// recording's start, which History shows and filters by, even when a trim starts later
    /// (possibly on the next day).
    init?(entry: RecordingStore.Entry, summary: SessionLibrary.Summary?) {
        guard let meta = entry.meta, let startedAt = entry.startedAt, let summary else { return nil }
        self.init(
            id: meta.sessionId, sport: summary.sport, startedAt: startedAt,
            distance: summary.metrics.distance, duration: summary.totalTime,
            movingTime: summary.metrics.movingTime, maxSpeed10s: summary.metrics.maxSpeed10s)
    }
}

/// Which sessions a question is about.
struct SessionFilter: Sendable, Hashable {
    /// Nil for every sport.
    var sports: Set<Sport>?
    /// Sessions that start in this range (as History's date filters use the start).
    var range: Range<Date>?

    init(sports: Set<Sport>? = nil, range: Range<Date>? = nil) {
        self.sports = sports
        self.range = range
    }

    func includes(sport: Sport, startedAt: Date) -> Bool {
        if let sports, !sports.contains(sport) { return false }
        if let range, !range.contains(startedAt) { return false }
        return true
    }
}

/// Periods a question can name: "this week", "last month".
enum SessionPeriod: String, CaseIterable, Sendable {
    case today, thisWeek, lastWeek, thisMonth, lastMonth, thisYear, last7Days, last30Days, allTime

    /// The words a spoken answer uses: "this week".
    var phrase: String {
        switch self {
        case .today: "today"
        case .thisWeek: "this week"
        case .lastWeek: "last week"
        case .thisMonth: "this month"
        case .lastMonth: "last month"
        case .thisYear: "this year"
        case .last7Days: "in the last 7 days"
        case .last30Days: "in the last 30 days"
        case .allTime: "in all"
        }
    }

    /// Local calendar periods, as History and Statistics count them; nil for all time.
    func range(on now: Date, calendar: Calendar) -> Range<Date>? {
        func interval(_ component: Calendar.Component, _ date: Date) -> Range<Date>? {
            calendar.dateInterval(of: component, for: date).map { $0.start..<$0.end }
        }
        switch self {
        case .today: return interval(.day, now)
        case .thisWeek: return interval(.weekOfYear, now)
        case .thisMonth: return interval(.month, now)
        case .thisYear: return HistoryDates.thisYear.range(on: now, calendar: calendar)
        case .last7Days: return HistoryDates.lastWeek.range(on: now, calendar: calendar)
        case .last30Days: return HistoryDates.lastMonth.range(on: now, calendar: calendar)
        case .allTime: return nil
        case .lastWeek, .lastMonth:
            // The period before the current one ends where the current one begins.
            let component: Calendar.Component = self == .lastWeek ? .weekOfYear : .month
            guard let current = interval(component, now), let previous = interval(component, current.lowerBound - 1)
            else { return nil }
            return previous.lowerBound..<current.lowerBound
        }
    }
}

/// Totals over the sessions a filter matches.
struct SessionTotals: Sendable, Hashable {
    var count = 0
    /// m
    var distance = 0.0
    /// s
    var movingTime = 0.0
    /// The sports of the sessions counted, newest first, for picking display units.
    var sports: [Sport] = []
}

/// Questions about the sessions in History. Sessions in Recently Deleted are never part of
/// it: deleting moves the recording out of the recordings folder `entries` lists.
struct SessionCatalog: Sendable {
    /// The recordings in History, newest first.
    var entries: @Sendable () -> [RecordingStore.Entry]
    /// The digest of one recording, or nil when it can't be analyzed (receiving, unreadable).
    var digest: @Sendable (RecordingStore.Entry) -> SessionDigest?
    /// The session IDs in History at one moment, read where deletes can't interleave.
    var membership: @Sendable () -> Set<UUID>
    /// A quick check that a recording is still in History once its digest is ready, so a
    /// deleted one doesn't take a place under `limit`.
    var isInHistory: @Sendable (RecordingStore.Entry) -> Bool = SessionCatalog.isStillInHistory

    /// History's session IDs, read under the lock History deletes and recovers under, so the
    /// set is History at one instant.
    static func liveMembership() -> Set<UUID> {
        RecordingTransfer.storageLock.withLock {
            Set(SessionLibrary.stoppedRecordings().compactMap { $0.meta?.sessionId })
        }
    }

    /// The folder is still in the recordings folder with the same session.
    static func isStillInHistory(_ entry: RecordingStore.Entry) -> Bool {
        guard let id = entry.meta?.sessionId else { return false }
        return (try? RawSessionReader.readMeta(folder: entry.folder))?.sessionId == id
    }

    /// The digest of a recording that is still in History, checked after the (slow) analysis.
    private func currentDigest(_ entry: RecordingStore.Entry) -> SessionDigest? {
        guard let digest = digest(entry), isInHistory(entry) else { return nil }
        return digest
    }

    /// The found sessions that are in History as the answer is returned: another recording's
    /// analysis can take long enough for an earlier one to be deleted meanwhile. History is
    /// read once, after all analysis, so no delete lands between the checks. A delete after
    /// this read can still reach the answer given now; the next question leaves it out.
    private func stillInHistory(_ found: [(entry: RecordingStore.Entry, digest: SessionDigest)]) -> [SessionDigest] {
        let inHistory = membership()
        return found.map(\.digest).filter { inHistory.contains($0.id) }
    }

    /// The phone's History.
    static let live = SessionCatalog(
        entries: { SessionLibrary.stoppedRecordings() }, digest: { DigestCache.shared.digest(for: $0) },
        membership: { SessionCatalog.liveMembership() })

    /// The matching sessions, newest first, up to `limit`. Sessions are analyzed only when
    /// their sport and date match.
    func sessions(matching filter: SessionFilter = SessionFilter(), limit: Int? = nil) -> [SessionDigest] {
        var found: [(entry: RecordingStore.Entry, digest: SessionDigest)] = []
        for entry in entries() {
            if let limit, found.count >= limit { break }
            guard let meta = entry.meta, let startedAt = entry.startedAt,
                filter.includes(sport: meta.sport, startedAt: startedAt),
                let digest = currentDigest(entry)
            else { continue }
            found.append((entry, digest))
        }
        return stillInHistory(found)
    }

    /// The sessions with these IDs that are still in History, in the order asked.
    func sessions(ids: [UUID]) -> [SessionDigest] {
        let wanted = Set(ids)
        let byId = Dictionary(
            entries().compactMap { entry -> (UUID, RecordingStore.Entry)? in
                guard let id = entry.meta?.sessionId, wanted.contains(id) else { return nil }
                return (id, entry)
            }, uniquingKeysWith: { first, _ in first })
        let found = ids.compactMap { id -> (entry: RecordingStore.Entry, digest: SessionDigest)? in
            guard let entry = byId[id], let digest = currentDigest(entry) else { return nil }
            return (entry, digest)
        }
        return stillInHistory(found)
    }

    /// The newest matching session.
    func latest(matching filter: SessionFilter = SessionFilter()) -> SessionDigest? {
        sessions(matching: filter, limit: 1).first
    }

    func totals(matching filter: SessionFilter) -> SessionTotals {
        sessions(matching: filter).reduce(into: SessionTotals()) { totals, session in
            totals.count += 1
            totals.distance += session.distance
            totals.movingTime += session.movingTime
            totals.sports.append(session.sport)
        }
    }
}

/// Digests by recording, so repeated questions don't replay the same recording. History
/// fills it as it analyzes; an entry is used only for the same files, trim and wind.
final class DigestCache: @unchecked Sendable {
    static let shared = DigestCache()

    private let lock = NSLock()
    private var digests: [URL: (source: SessionLibrary.Source, digest: SessionDigest)] = [:]

    func digest(for entry: RecordingStore.Entry) -> SessionDigest? {
        guard let source = SessionLibrary.source(for: entry) else { return nil }
        if let cached = lock.withLock({ digests[entry.folder] }), cached.source == source { return cached.digest }
        guard let loaded = source.analyze() else { return nil }
        let summary = SessionLibrary.Summary(
            selection: loaded.selection, isTrimmed: loaded.trim != nil, trimUnavailable: loaded.trimUnavailable)
        guard let digest = SessionDigest(entry: entry, summary: summary) else { return nil }
        remember(digest, for: source)
        return digest
    }

    func remember(_ digest: SessionDigest, for source: SessionLibrary.Source) {
        lock.withLock { digests[source.entry.folder] = (source, digest) }
    }
}
