import Foundation
import Observation
import SyncKit
import WaterKit

/// The recordings on this phone, newest first. Summaries and History previews share
/// a background analysis and cache keyed by the recording, analysis settings and trim.
@MainActor
@Observable
final class SessionLibrary {
    struct Summary: Sendable, Hashable {
        var sport: Sport
        var startedAt: Date
        var metrics: LiveMetrics
        /// The selection's total time, as session detail shows it, s.
        var totalTime: Double
        var historyRoute: HistoryRoute?
        var isTrimmed: Bool
        var trimUnavailable: Bool
        /// Sailing with the user's wind direction: the selection's mean upwind VMG, m/s, as
        /// session detail shows it (docs/metrics.md "Personal records"). Nil without one.
        var upwindVMG: Double?

        init(
            selection: SessionSelection, isTrimmed: Bool, trimUnavailable: Bool = false, upwindVMG: Double? = nil
        ) {
            sport = selection.track.sport
            startedAt = selection.track.startedAt
            metrics = selection.replay.metrics
            totalTime = selection.retainedDuration
            historyRoute = HistoryRoute(fixSpans: selection.replay.fixSpans)
            self.isTrimmed = isTrimmed
            self.trimUnavailable = trimUnavailable
            self.upwindVMG = upwindVMG
        }

        /// The summary of an analyzed recording.
        init(_ loaded: LoadedSession, windFromDegreesTrue wind: Double?) {
            self.init(
                selection: loaded.selection, isTrimmed: loaded.trim != nil, trimUnavailable: loaded.trimUnavailable,
                upwindVMG: Self.upwindVMG(loaded, windFromDegreesTrue: wind))
        }

        /// Upwind VMG needs the wind's side, which only a direction the user entered gives
        /// here (a forecast comparison is local to the detail screen). The untrimmed analysis
        /// is in the track file just written; a trim needs its own.
        static func upwindVMG(_ loaded: LoadedSession, windFromDegreesTrue wind: Double?) -> Double? {
            guard loaded.selection.track.sport == .sailing, let wind else { return nil }
            if loaded.trim == nil, case .object(let fields)? = loaded.originalAnalyzedTrack?.summary {
                if case .number(let value)? = fields["upwindVMG"] { return value }
                return nil
            }
            return loaded.selection.sailingAnalysis(windFromDegreesTrue: wind).upwindVMG
        }
    }

    struct Item: Identifiable, Hashable {
        var id: URL { entry.folder }
        var entry: RecordingStore.Entry
        var summary: Summary?
        /// The name and notes the user gave it; empty when there are none.
        var details = SessionDetails()
        /// A saved details file this version can't read (a newer app wrote it).
        /// It is kept, and editing waits until an update can read it.
        var detailsUnreadable = false

        /// The user's name for the session, or its sport's.
        var title: String {
            details.name.isEmpty ? entry.meta?.sport.displayName ?? "Receiving…" : details.name
        }
    }

    /// A session in Recently Deleted, with the name the user gave it.
    struct DeletedItem: Identifiable, Hashable {
        var id: String { entry.id }
        var entry: RecentlyDeleted.Entry
        var details = SessionDetails()

        var title: String {
            details.name.isEmpty ? entry.meta?.sport.displayName ?? "Incomplete recording" : details.name
        }
    }

    private(set) var items: [Item] = []
    /// Whether `items` reflects the recordings folder yet (false until the first reload).
    private(set) var hasLoaded = false
    /// Deleted sessions that can still be recovered, most recently deleted first.
    private(set) var deleted: [DeletedItem] = []
    /// Recordings are being analyzed: summaries, and so totals and records, are incomplete.
    private(set) var isAnalyzing = false
    enum SavedTrim: Hashable, Sendable {
        case original
        case trimmed(SessionTrim)
        case unreadable

        var trim: SessionTrim? {
            if case .trimmed(let trim) = self { return trim }
            return nil
        }
    }

    struct Source: Hashable, Sendable {
        var entry: RecordingStore.Entry
        var savedTrim: SavedTrim
        var windFromDegreesTrue: Double?

        /// Replays the recording. Paddling moving time reads the motion evidence
        /// (docs/metrics.md "Moving time and auto-pause"), from the cache when it is there;
        /// `detectingStrokes` reads the motion stream anyway, for session detail's strokes.
        func analyze(detectingStrokes: Bool = false) -> LoadedSession? {
            guard let session = try? RawSessionReader.read(folder: entry.folder, includeMotion: false),
                session.meta == entry.meta
            else { return nil }
            let profile = SportProfile.recorded(for: session.meta.sport, settings: session.meta.analysisSettings)
            var detection: StrokeAnalysis.Detection?
            var hasMotion = false
            var activity: PaddlingActivity?
            if session.meta.sport.isPaddling {
                let sessionId = session.meta.sessionId
                let cache = SessionLibrary.activityCache
                activity = detectingStrokes ? nil : cache.activity(sessionId: sessionId, revision: entry.revision)
                if activity == nil {
                    // Streams the motion from disk rather than reading it whole (#222).
                    // `try?` would flatten "no motion" (nil) into "unreadable".
                    let read = Result { try StrokeAnalysis.detect(folder: entry.folder, session: session) }
                    if case .success(let streamed) = read {
                        hasMotion = streamed != nil
                        let detected = streamed ?? StrokeAnalysis.Detection(cycles: [], strokes: [])
                        detection = detected
                        activity = detected.activity
                        if session.meta.endedAt != nil {
                            cache.save(detected.activity, sessionId: sessionId, revision: entry.revision)
                        }
                    } else if detectingStrokes {
                        // Unreadable motion: no strokes, and moving time from GPS alone.
                        detection = StrokeAnalysis.Detection(cycles: [], strokes: [])
                    }
                }
            }
            guard let original = try? SessionSelection(session: session, profile: profile, activity: activity)
            else { return nil }
            let trimmed = savedTrim.trim.flatMap {
                try? SessionSelection(session: session, trim: $0, profile: profile, activity: activity)
            }
            let originalAnalyzedTrack: Track?
            if session.meta.endedAt != nil {
                let track = original.analyzedTrack(windFromDegreesTrue: windFromDegreesTrue)
                SessionLibrary.writeTrackFile(
                    track, source: self)
                originalAnalyzedTrack = track
            } else {
                originalAnalyzedTrack = nil
            }
            return LoadedSession(
                session: session, profile: profile, original: original, selection: trimmed ?? original,
                trim: trimmed == nil ? nil : savedTrim.trim,
                trimUnavailable: savedTrim == .unreadable || (savedTrim.trim != nil && trimmed == nil),
                originalAnalyzedTrack: originalAnalyzedTrack, activity: activity, strokeDetection: detection,
                hasMotion: hasMotion)
        }
    }

    struct LoadedSession: Sendable {
        let session: RawSession
        let profile: SportProfile
        let original: SessionSelection
        var selection: SessionSelection
        var trim: SessionTrim?
        var trimUnavailable: Bool
        let originalAnalyzedTrack: Track?
        /// Paddling: the motion evidence the selections used (nil for other sports).
        var activity: PaddlingActivity?
        /// With `detectingStrokes`: the strokes over the whole recording.
        var strokeDetection: StrokeAnalysis.Detection?
        var hasMotion = false
    }

    enum EditError: Error {
        case recordingChanged
        case detailsUnreadable
    }

    nonisolated static var trimStore: SessionTrimStore {
        let support =
            DemoOffWater.storage
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let trims = support.appendingPathComponent("SessionTrims", isDirectory: true)
        if let namespace = RecordingStore.demoNamespace {
            return SessionTrimStore(directory: trims.appendingPathComponent(namespace.uuidString, isDirectory: true))
        }
        return SessionTrimStore(directory: trims)
    }

    /// Paddling motion evidence, beside the trims and likewise outside the recording folders.
    nonisolated static var activityCache: PaddlingActivityCache {
        let support =
            DemoOffWater.storage
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let directory = support.appendingPathComponent("PaddlingActivity", isDirectory: true)
        if let namespace = RecordingStore.demoNamespace {
            return PaddlingActivityCache(
                directory: directory.appendingPathComponent(namespace.uuidString, isDirectory: true))
        }
        return PaddlingActivityCache(directory: directory)
    }

    /// Names and notes, beside the trims and likewise outside the recording folders, so
    /// sharing a raw recording never carries them.
    nonisolated static var detailsStore: SessionDetailsStore {
        let support =
            DemoOffWater.storage
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let details = support.appendingPathComponent("SessionDetails", isDirectory: true)
        if let namespace = RecordingStore.demoNamespace {
            return SessionDetailsStore(
                directory: details.appendingPathComponent(namespace.uuidString, isDirectory: true))
        }
        return SessionDetailsStore(directory: details)
    }

    /// The recordings on this phone except the one it is recording, or may go on with after a
    /// crash (`SessionController.recoverSession`): that one can't be shown, edited, deleted or
    /// analyzed as a session until it stops.
    nonisolated static func stoppedRecordings() -> [RecordingStore.Entry] {
        RecordingStore.list().filter { !RecordingTransfer.shared.isRecording($0.folder) }
    }

    private var cache: [URL: (key: Source, summary: Summary)] = [:]
    private var inFlight: Set<Source> = []

    func reload() {
        Self.purgeExpired()
        deleted = RecentlyDeleted.shared.list().map { entry in
            var item = DeletedItem(entry: entry)
            if let sessionId = entry.meta?.sessionId,
                case .success(let details?) = Self.loadDetails(sessionId: sessionId)
            {
                item.details = details
            }
            return item
        }
        let entries = Self.stoppedRecordings()
        let folders = Set(entries.map(\.folder))
        cache = cache.filter { folders.contains($0.key) }
        let currentKeys = Self.sources(for: entries)
        updateItems(entries, sources: currentKeys)
        // A recording that arrived from the watch or a session that ended joins device sync.
        if !Self.isDemoLibrary { SyncModel.shared.libraryChanged() }
        let missing = currentKeys.values.filter { key in
            cache[key.entry.folder]?.key != key && inFlight.insert(key).inserted
        }
        isAnalyzing = !inFlight.isEmpty
        guard !missing.isEmpty else { return }
        let queue = Self.analysisOrder(missing)
        Task {
            // One recording at a time, newest first as History lists them, handing results
            // over as they come rather than after the whole batch (#244).
            for (index, key) in queue.enumerated() {
                let summary = await Task.detached(priority: .userInitiated) {
                    key.analyze().map { Summary($0, windFromDegreesTrue: key.windFromDegreesTrue) }
                }.value
                handOver.add((key, summary), isLast: index == queue.count - 1)
            }
        }
    }

    /// Newest first, the order History lists them, so the rows on screen fill in first.
    nonisolated static func analysisOrder(_ keys: some Collection<Source>) -> [Source] {
        keys.sorted {
            ($0.entry.startedAt ?? .distantPast, $0.entry.folder.path) > ($1.entry.startedAt ?? .distantPast, $1.entry.folder.path)
        }
    }

    @ObservationIgnored private lazy var handOver = AnalysisHandOver<(Source, Summary?)> { [weak self] results in
        self?.deliver(results)
    }

    private func deliver(_ results: [(Source, Summary?)]) {
        let current = Self.stoppedRecordings()
        let currentKeys = Self.sources(for: current)
        // A recording, setting or trim can change while the replay is running.
        for (key, summary) in results {
            inFlight.remove(key)
            let folder = key.entry.folder
            guard let summary, currentKeys[folder] == key else { continue }
            cache[folder] = (key, summary)
            // Siri and Shortcuts reuse the analysis rather than replaying it again.
            if let digest = SessionDigest(entry: key.entry, summary: summary) {
                DigestCache.shared.remember(digest, for: key)
            }
        }
        updateItems(current, sources: currentKeys)
        isAnalyzing = !inFlight.isEmpty
    }

    func updateTrim(
        _ trim: SessionTrim?, for session: RawSession, source: Source, summary: Summary
    ) throws -> Source {
        guard Self.source(for: source.entry.folder) == source else { throw EditError.recordingChanged }
        // Under the transfer's lock, as device sync writes incoming trims under it.
        try RecordingTransfer.storageLock.withLock {
            let id = SyncRecordID(.sessionTrim, session.meta.sessionId)
            try Self.journalingSyncChange(id) {
                if let trim {
                    try Self.trimStore.save(trim, for: session)
                } else {
                    try Self.trimStore.restoreOriginal(sessionId: session.meta.sessionId)
                }
            }
            Self.recordSyncChange(id)
        }
        var updated = source
        updated.savedTrim = trim.map(SavedTrim.trimmed) ?? .original
        // The editor's summary has no upwind VMG (it needs the sailing analysis with the
        // user's wind): such a session is analyzed again, so its record follows the trim.
        if summary.sport == .sailing, source.windFromDegreesTrue != nil {
            cache[source.entry.folder] = nil
        } else {
            cache[source.entry.folder] = (updated, summary)
        }
        reload()
        return updated
    }

    /// Saves a session's name and notes (empty details remove them). Refuses when the
    /// recording is gone (deleted from another screen), so no file outlives it, and while a
    /// newer app's file is there, so it isn't overwritten.
    func updateDetails(_ details: SessionDetails, sessionId: UUID, folder: URL) throws {
        try editDetails(sessionId: sessionId, folder: folder) { current in
            SessionDetails(name: details.name, notes: details.notes, windFromDegreesTrue: current.windFromDegreesTrue)
        }
    }

    func updateWind(_ wind: Double?, sessionId: UUID, folder: URL) throws {
        try editDetails(sessionId: sessionId, folder: folder) { current in
            SessionDetails(name: current.name, notes: current.notes, windFromDegreesTrue: wind)
        }
    }

    private func editDetails(
        sessionId: UUID, folder: URL, update: (SessionDetails) -> SessionDetails
    ) throws {
        defer { reload() }
        // Under the transfer's lock, as `delete` removes the folder under it: either the
        // recording is still there when this saves, or the delete removes the file after.
        try RecordingTransfer.storageLock.withLock {
            guard (try? RawSessionReader.readMeta(folder: folder))?.sessionId == sessionId else {
                throw EditError.recordingChanged
            }
            guard case .success(let details) = Self.loadDetails(sessionId: sessionId) else {
                throw EditError.detailsUnreadable
            }
            let id = SyncRecordID(.sessionDetails, sessionId)
            try Self.journalingSyncChange(id) {
                try Self.detailsStore.save(update(details ?? SessionDetails()), sessionId: sessionId)
            }
            Self.recordSyncChange(id)
        }
    }

    /// Moves a recording to Recently Deleted, unless its files changed since `item` was read
    /// (a file arrived from the watch): the user saw something else. The watch deletes its
    /// copy once the phone holds all of it, so deleting a "Receiving…" row that just
    /// completed would lose the recording on both devices once it expires. Its name, notes
    /// and trim stay until it is deleted for good.
    func delete(_ item: Item) throws {
        // Under the transfer's lock, so a file from the watch can't be stored (and the
        // recording acknowledged as complete) between this check and the move.
        do {
            try RecordingTransfer.storageLock.withLock {
                guard RecordingStore.entry(in: item.entry.folder) == item.entry else {
                    throw EditError.recordingChanged
                }
                let id = item.entry.meta.map { SyncRecordID(.sessionRecording, $0.sessionId) }
                let moved = try Self.journalingSyncChange(id, deletes: true) {
                    try RecentlyDeleted.shared.moveIn(item.entry.folder)
                }
                // A tombstone at the deletion time: the session moves to Recently Deleted on
                // the person's other devices too, with the same 30 days to undo it.
                if let id { Self.recordSyncChange(id, isTombstone: true, at: moved.deletedAt) }
            }
        } catch EditError.recordingChanged {
            reload()
            throw EditError.recordingChanged
        }
        forget(item.entry)
        cache[item.entry.folder] = nil
        reload()
    }

    /// What goes with a recording that left History: its prepared copies for sharing, and
    /// the start screen's last session when it is this recording.
    private func forget(_ entry: RecordingStore.Entry) {
        ZipExport.removePrepared(for: entry.folder)
        // The start screen's card shows the sport's saved last session when it is newer
        // than any summary here. When that session is this recording, it goes too (and
        // the card shows the library's latest instead, also after a recovery).
        if let sport = entry.meta?.sport, let saved = SettingsStore.shared.lastSessions[sport],
            Self.lastSession(saved, describes: entry, among: items.map(\.entry))
        {
            SettingsStore.shared.forgetLastSession(sport)
        }
    }

    /// Sessions device sync moved to Recently Deleted (deleted on another device).
    static func forgetDeleted(_ entries: [RecordingStore.Entry]) {
        for entry in entries {
            ZipExport.removePrepared(for: entry.folder)
            if let sport = entry.meta?.sport, let saved = SettingsStore.shared.lastSessions[sport],
                lastSession(saved, describes: entry, among: RecordingStore.list(in: RecordingStore.recordingsRoot))
            {
                SettingsStore.shared.forgetLastSession(sport)
            }
        }
    }

    /// Puts a deleted session back in History. Throws `RecentlyDeleted.RestoreError` when
    /// History already has a recording with its ID (the watch sent it again).
    func recover(_ item: DeletedItem) throws {
        defer { reload() }
        // Under the transfer's lock, so a file from the watch can't start the same folder.
        try RecordingTransfer.storageLock.withLock {
            let sessionId = item.entry.meta?.sessionId
            try Self.journalingSyncChange(sessionId.map { SyncRecordID(.sessionRecording, $0) }, deletes: false) {
                try RecentlyDeleted.shared.restore(item.entry, to: RecordingStore.root)
            }
            // A newer version than the tombstone: it comes back on the other devices too,
            // with its trim and details.
            if let sessionId { Self.recordSyncRecovery(of: sessionId) }
        }
    }

    /// Whether this library is a demo one (UI tests, screenshots), which never syncs.
    nonisolated static var isDemoLibrary: Bool {
        DemoOffWater.storage != nil || RecordingStore.demoNamespace != nil
    }

    /// Runs a write that changes `id`, having written down in device sync's state that it is
    /// about to (if sync was ever set up here), with a trim's or details' body before it, so
    /// a crash between the write and `recordSyncChange` (or `recordSyncRecovery`), which
    /// clear it, still records the change at the next scan, and only if the write happened
    /// (`SessionSync`, #386). A write that throws changed nothing. Throws without writing
    /// when the note can't be saved, or a trim's or details' body can't be read. `deletes`:
    /// for a recording, whether the write deletes it or brings it back. Call under
    /// `RecordingTransfer.storageLock`.
    nonisolated static func journalingSyncChange<T>(
        _ id: SyncRecordID?, deletes: Bool? = nil, _ write: () throws -> T
    ) throws -> T {
        var journaled = false
        if let id, !isDemoLibrary, SyncModel.syncs(arguments: ProcessInfo.processInfo.arguments) {
            let before: Data? = try id.entity.flatMap { session in
                switch id.kind {
                case .sessionTrim: try SessionRecordBodies.encode(trimStore.load(sessionId: session))
                case .sessionDetails: try SessionRecordBodies.encode(detailsStore.load(sessionId: session))
                default: nil
                }
            }
            journaled = try SyncStateStore.app.intend(id, at: .now, bodyBefore: before, deletes: deletes)
        }
        do {
            return try write()
        } catch {
            if journaled, let id { SyncStateStore.app.abandon(id) }
            throw error
        }
    }

    /// Records a change to a session in device sync's ledger, if sync was ever set up here,
    /// and queues it to be sent. Call under `RecordingTransfer.storageLock`, right after the
    /// write, so an incoming version can't land between the two. Demo libraries never sync.
    nonisolated static func recordSyncChange(_ id: SyncRecordID, isTombstone: Bool = false, at date: Date = .now) {
        guard !isDemoLibrary, SyncModel.syncs(arguments: ProcessInfo.processInfo.arguments),
            SyncStateStore.app.recordLocalChange(to: id, isTombstone: isTombstone, now: date)
        else { return }
        SyncModel.recordedLocalChange()
    }

    /// Records in device sync's ledger that a session came back from Recently Deleted (see
    /// `SyncStateStore.recordRecovery`). Call under `RecordingTransfer.storageLock`, right
    /// after the restore.
    nonisolated static func recordSyncRecovery(of sessionId: UUID) {
        guard !isDemoLibrary, SyncModel.syncs(arguments: ProcessInfo.processInfo.arguments),
            SyncStateStore.app.recordRecovery(of: sessionId)
        else { return }
        SyncModel.recordedLocalChange()
    }

    /// Deletes a session from Recently Deleted for good, with its name, notes and trim. Its
    /// tombstone stays in device sync's ledger for good, so an older copy can't come back.
    func deletePermanently(_ item: DeletedItem) throws {
        defer { reload() }
        try Self.removePermanently(item.entry)
    }

    /// Removes deleted sessions whose 30 days are up. Safe off the main actor; the app
    /// calls it at launch and on every reload.
    nonisolated static func purgeExpired(now: Date = .now) {
        let store = RecentlyDeleted.shared
        store.removeAbandoned()
        for entry in store.expired(now: now) {
            do {
                try removePermanently(entry)
            } catch {
                print("SessionLibrary: could not remove an expired deleted session: \(error)")
            }
        }
    }

    /// Removes the name, notes and trim unless another copy of the session (back in
    /// History, or deleted again) still uses them, then the recording. In that order, so a
    /// stop in between leaves the entry to retry, never files no entry points to.
    private nonisolated static func removePermanently(_ entry: RecentlyDeleted.Entry) throws {
        // Under the transfer's lock, as `updateDetails` and `recover` check History under it.
        try RecordingTransfer.storageLock.withLock {
            let store = RecentlyDeleted.shared
            if let sessionId = entry.meta?.sessionId ?? UUID(uuidString: entry.folderName),
                !RecordingStore.list().contains(where: {
                    $0.meta?.sessionId == sessionId || $0.folder.lastPathComponent == entry.folderName
                }),
                !store.list().contains(where: {
                    $0.id != entry.id && ($0.meta?.sessionId == sessionId || $0.folderName == entry.folderName)
                })
            {
                // Each forgotten in sync's ledger right after its own removal, so the ledger
                // never claims a name or trim that is gone, and a failed removal keeps its file
                // and its entry together (if the session comes back, sync pulls them).
                let syncs = !isDemoLibrary && SyncModel.syncs(arguments: ProcessInfo.processInfo.arguments)
                func dropped(_ kind: SyncRecordID.Kind) {
                    if syncs { SyncStateStore.app.forgetDropped(SyncRecordID(kind, sessionId)) }
                }
                // Try both, so a failed trim removal doesn't leave the name and notes behind.
                let details = Result { try detailsStore.remove(sessionId: sessionId) }
                if case .success = details { dropped(.sessionDetails) }
                activityCache.remove(sessionId: sessionId)
                try trimStore.restoreOriginal(sessionId: sessionId)
                dropped(.sessionTrim)
                try details.get()
            }
            try store.remove(entry)
        }
    }

    /// How long after a recording ends its saved last session may be dated: this device saves
    /// it when the recording finishes, just after writing the end time.
    static let lastSessionSaveTolerance: TimeInterval = 120

    /// Whether the sport's saved last session is `entry`'s: dated between its start and just
    /// after its end. A recording without an end time was never saved as a last session.
    /// A later recording of the sport that started before the save is the one saved, so
    /// back-to-back outings within the tolerance don't both match.
    static func lastSession(
        _ saved: UserSettings.LastSession, describes entry: RecordingStore.Entry, among entries: [RecordingStore.Entry] = []
    ) -> Bool {
        guard let meta = entry.meta, let endedAt = meta.endedAt else { return false }
        let date = saved.date.timeIntervalSince1970
        guard date >= meta.startedAt && date <= endedAt + lastSessionSaveTolerance else { return false }
        return !entries.contains { other in
            guard other.folder != entry.folder, let otherMeta = other.meta, otherMeta.sport == meta.sport else {
                return false
            }
            return otherMeta.startedAt > meta.startedAt && otherMeta.startedAt <= date
        }
    }

    /// The library is newest first. Skip pending transfers and unfinished recordings,
    /// but allow a finished outing to appear while its summary is being analyzed.
    static func lastOuting(in items: [Item]) -> Item? {
        items.first { $0.entry.meta?.endedAt != nil }
    }

    /// Totals over the given items with summaries.
    static func totals(_ items: [Item]) -> (count: Int, distance: Double, movingTime: Double) {
        let summaries = items.compactMap(\.summary)
        return (
            summaries.count, summaries.reduce(0) { $0 + $1.metrics.distance },
            summaries.reduce(0) { $0 + $1.metrics.movingTime }
        )
    }

    private func updateItems(_ entries: [RecordingStore.Entry], sources: [URL: Source]) {
        hasLoaded = true
        items = entries.map { entry in
            let cached = cache[entry.folder]
            let summary = cached?.key == sources[entry.folder] ? cached?.summary : nil
            var item = Item(entry: entry, summary: summary)
            if let sessionId = entry.meta?.sessionId {
                switch Self.loadDetails(sessionId: sessionId) {
                case .success(let details): item.details = details ?? SessionDetails()
                case .failure: item.detailsUnreadable = true
                }
            }
            return item
        }
        // Spotlight follows History: sessions are indexed as they are analyzed, removed
        // when deleted, and indexed again when recovered.
        SessionSpotlight.shared.update(items)
    }

    private nonisolated static func loadDetails(sessionId: UUID) -> Result<SessionDetails?, Error> {
        Result { try detailsStore.load(sessionId: sessionId) }
    }

    nonisolated static func source(for folder: URL) -> Source? {
        stoppedRecordings().first { $0.folder == folder }.flatMap(source(for:))
    }

    private nonisolated static func sources(for entries: [RecordingStore.Entry]) -> [URL: Source] {
        Dictionary(
            uniqueKeysWithValues: entries.compactMap { entry in
                source(for: entry).map { (entry.folder, $0) }
            })
    }

    nonisolated static func source(for entry: RecordingStore.Entry) -> Source? {
        guard let meta = entry.meta else { return nil }
        let savedTrim: SavedTrim
        do {
            savedTrim = try trimStore.load(sessionId: meta.sessionId).map(SavedTrim.trimmed) ?? .original
        } catch {
            savedTrim = .unreadable
        }
        return Source(
            entry: entry, savedTrim: savedTrim,
            windFromDegreesTrue: meta.sport == .sailing ? savedWind(sessionId: meta.sessionId) : nil)
    }

    private nonisolated static func savedWind(sessionId: UUID) -> Double? {
        (try? detailsStore.load(sessionId: sessionId))?.windFromDegreesTrue
    }

    /// Serializes track-file writes, so the freshness check and the write happen together.
    private nonisolated static let trackWrites = NSLock()

    /// Only publish a track for the raw files and wind override used by its analysis.
    private nonisolated static func writeTrackFile(_ track: Track, source: Source) {
        let folder = source.entry.folder
        let url = folder.appendingPathComponent(RecordingStore.trackFileName)
        trackWrites.lock()
        defer { trackWrites.unlock() }
        guard FileManager.default.fileExists(atPath: folder.path),
            RawSessionReader.revision(of: folder) == source.entry.revision,
            track.sport != .sailing || source.windFromDegreesTrue == savedWind(sessionId: track.sessionId)
        else { return }
        do {
            let data = try TrackCodec.encode(track)
            if (try? Data(contentsOf: url)) != data { try data.write(to: url, options: .atomic) }
        } catch {
            print("SessionLibrary: could not write the track file: \(error)")
        }
    }
}

/// Hands analyzed recordings over to History in batches: the first at once, then at most
/// every `interval`, as each hand-over lists the recordings folder again (#244). A result
/// that arrives inside the window goes when the window ends, even while the next recording
/// is still being analyzed; the last of a run goes at once.
@MainActor
final class AnalysisHandOver<Result> {
    let interval: Duration
    private let deliver: ([Result]) -> Void
    private var waiting: [Result] = []
    private var last: ContinuousClock.Instant?
    private var timer: Task<Void, Never>?

    init(interval: Duration = .milliseconds(500), deliver: @escaping ([Result]) -> Void) {
        self.interval = interval
        self.deliver = deliver
    }

    func add(_ result: Result, isLast: Bool) {
        waiting.append(result)
        guard !isLast, let last, ContinuousClock.now - last < interval else {
            flush()
            return
        }
        guard timer == nil else { return }
        let due = last + interval
        timer = Task { [weak self] in
            try? await Task.sleep(until: due, clock: .continuous)
            guard !Task.isCancelled else { return }
            self?.flush()
        }
    }

    /// Hands over whatever is waiting now.
    func flush() {
        timer?.cancel()
        timer = nil
        guard !waiting.isEmpty else { return }
        let results = waiting
        waiting.removeAll()
        last = .now
        deliver(results)
    }
}
