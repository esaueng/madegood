import Foundation
import WaterKit

/// The personal records a live session on this device compares with (docs/metrics.md
/// "Personal records"). The iPhone computes them from its library (`replace(with:)` after
/// History finishes analyzing) and sends their values to the watch in its application
/// context (`receive(_:)` on the watch). Each device also remembers the sessions it recorded
/// itself until the iPhone's records include them, so a record set on the watch an hour ago
/// still counts before the recording has reached the phone.
///
/// Device-local and never synced as settings. A launch with an isolated demo library or
/// `-demoSession` keeps everything in memory, so UI tests never touch the real records.
@MainActor
final class PersonalRecordsStore {
    static let shared = PersonalRecordsStore(
        defaults: .standard, persists: persists(arguments: ProcessInfo.processInfo.arguments))

    enum Key {
        /// The iPhone's records (on the iPhone: its own; on the watch: the copy it received).
        static let snapshot = "records.snapshot"
        /// Sessions this device recorded that the snapshot may not include yet.
        static let local = "records.localSessions"
    }

    /// Whether a launch with these arguments reads and writes the stored records.
    static func persists(arguments: [String]) -> Bool {
        RecordingTransfer.syncsSettings(arguments: arguments) && RecordingStore.demoNamespace(arguments: arguments) == nil
    }

    private let defaults: UserDefaults
    private let persists: Bool
    private(set) var snapshot: PersonalRecordsSnapshot?
    private(set) var local: [PersonalRecordSession] = []

    init(defaults: UserDefaults, persists: Bool) {
        self.defaults = defaults
        self.persists = persists
        guard persists else { return }
        snapshot = PersonalRecordsSnapshot(propertyList: defaults.dictionary(forKey: Key.snapshot))
        local = (defaults.array(forKey: Key.local) ?? []).compactMap(PersonalRecordSession.init(propertyList:))
    }

    /// The records to send the watch: none from a demo library, which must never reach it.
    var snapshotForWatch: PersonalRecordsSnapshot? { persists ? snapshot : nil }

    /// The records a live session of `sport` has to beat: none until the iPhone has sent (or,
    /// on the iPhone, computed) its records.
    func records(for sport: Sport) -> [PersonalRecordKind: Double] {
        PersonalRecordsSnapshot.effective(snapshot, local: local, sport: sport)
    }

    /// Takes the iPhone's records: computed here, or received by the watch. Returns whether
    /// the values or the sessions they include changed (not just when they were computed).
    @discardableResult
    func replace(with new: PersonalRecordsSnapshot?, now: Date = .now) -> Bool {
        let changed = new?.values != snapshot?.values || new?.recentSessions != snapshot?.recentSessions
        snapshot = new
        local = PersonalRecordsSnapshot.pruned(local, snapshot: new, now: now.timeIntervalSince1970)
        save()
        return changed
    }

    /// The records from the iPhone's application context (watch). A context without them (an
    /// iPhone app from before records) leaves the copy here alone; records this build cannot
    /// read (a newer format) clear it, so a stale copy never announces a false record.
    func receive(_ propertyList: Any?, now: Date = .now) {
        guard let propertyList else { return }
        replace(with: PersonalRecordsSnapshot(propertyList: propertyList), now: now)
    }

    /// A session this device just finished recording.
    func remember(_ session: PersonalRecordSession, now: Date = .now) {
        local.removeAll { $0.sessionId == session.sessionId }
        local.append(session)
        local = PersonalRecordsSnapshot.pruned(local, snapshot: snapshot, now: now.timeIntervalSince1970)
        save()
    }

    private func save() {
        guard persists else { return }
        defaults.set(snapshot?.propertyList, forKey: Key.snapshot)
        defaults.set(local.map(\.propertyList), forKey: Key.local)
    }
}

/// One recording's new-record alert (docs/metrics.md "Personal records"): feed it every
/// engine snapshot. A record beaten plays two taps and returns the alert for a banner, and
/// the sentence is spoken through the session's cues when they are on. While a countdown,
/// man overboard, an anchor alarm or a safety cue owns the user's attention the alert is
/// dropped, never queued, so it can't compete with them or follow them late.
@MainActor
struct SessionRecordAlerts {
    private var watch: PersonalRecordWatch
    private let speaker: CueSpeaker?
    private let playHaptic: @MainActor (Haptics.Event) -> Void

    /// Nil when the sport's record alert is off, or there is no record to beat (none sent
    /// yet, or the sport's first session).
    init?(
        sport: Sport, settings: SportSettings, records: [PersonalRecordKind: Double], speaker: CueSpeaker? = nil,
        haptic: @escaping @MainActor (Haptics.Event) -> Void = { Haptics.play($0) }
    ) {
        guard settings.recordAlert else { return nil }
        let watch = PersonalRecordWatch(sport: sport, records: records)
        guard !watch.isEmpty else { return nil }
        self.watch = watch
        self.speaker = speaker
        playHaptic = haptic
    }

    /// The alert to show, with what became of its sentence (`notSpoken` with cues off), when
    /// `metrics` beat a record and it may play now.
    mutating func update(_ metrics: LiveMetrics, cues: inout SessionCues?) -> (
        alert: PersonalRecordAlert, cue: CueOutcome
    )? {
        guard let alert = watch.update(metrics) else { return nil }
        guard !(speaker ?? CueSpeaker.shared).safetyOwnsAttention else { return nil }
        playHaptic(.personalRecord)
        let cue = cues?.personalRecord(alert, metrics: metrics) ?? .notSpoken
        return (alert, cue)
    }
}
