import Foundation
import WaterKit

extension SessionLibrary {
    /// Each analyzed session's record values (docs/metrics.md "Personal records"): its summary,
    /// which is what session detail shows (the trim included). Sessions still being analyzed,
    /// or that can't be, are left out; Recently Deleted is not in `items`.
    nonisolated static func recordSessions(_ items: [Item]) -> [PersonalRecordSession] {
        items.compactMap { item in
            guard let summary = item.summary, let meta = item.entry.meta else { return nil }
            return PersonalRecordSession(
                sessionId: meta.sessionId, sport: summary.sport, startedAt: meta.startedAt, metrics: summary.metrics,
                upwindVMG: summary.upwindVMG)
        }
    }
}

/// Keeps the iPhone's records (`PersonalRecordsStore`) and the watch's copy in step with
/// History.
@MainActor
enum PersonalRecordsSync {
    struct Input: Equatable {
        var sessions: [PersonalRecordSession]
        /// History has analyzed every recording it can: the records are not missing any.
        var complete: Bool

        init(sessions: [PersonalRecordSession], complete: Bool) {
            self.sessions = sessions
            self.complete = complete
        }

        @MainActor init(_ library: SessionLibrary) {
            self.init(
                sessions: SessionLibrary.recordSessions(library.items),
                complete: library.hasLoaded && !library.isAnalyzing)
        }
    }

    /// Recomputes the records once History is complete (a partial library would make a
    /// record look beatable when it is not), and sends them to the watch when they changed.
    static func update(_ input: Input, store: PersonalRecordsStore = .shared, now: Date = .now) {
        guard input.complete else { return }
        let snapshot = PersonalRecordsSnapshot(
            records: PersonalRecords(input.sessions), sessions: input.sessions, now: now.timeIntervalSince1970)
        if store.replace(with: snapshot, now: now) { RecordingTransfer.shared.pushSettings() }
    }
}
