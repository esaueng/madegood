import Foundation
import SyncKit
import Synchronization
import WaterKit

/// Where device sync reads and writes records: the same stores the app uses (History's
/// recording folders, Recently Deleted, trims and details) under the same lock
/// (`RecordingTransfer.storageLock` in the app), and the route library under its own
/// (`routes.lock`). Tests give each simulated device its own directories and locks.
struct SessionSyncStorage: Sendable {
    var recordingsRoot: URL
    var recentlyDeleted: RecentlyDeleted
    var trims: SessionTrimStore
    var details: SessionDetailsStore
    /// Where an incoming recording is unpacked before it moves into History, on the same
    /// volume and outside the recordings folder, so History never lists a partial one.
    var staging: URL
    var lock: NSLock
    /// Routes and waypoints, read and written under `routes.lock`.
    var routes: RouteRepository
    /// Voyages, legs and log entries, read and written under `voyages.lock` (#123); nil in
    /// builds without Voyages, which skip their records as an older build does.
    var voyages: VoyageRepository? = nil
    /// Converted copies of recordings from before raw format 2 (`sentCopy(of:)`).
    var sentCopies = SentCopies()

    /// Converted copies of recordings from before raw format 2, by the path of the folder
    /// each came from, kept from sizing a record to sealing it so a recording is converted
    /// once (nearby sync measures a recording, then seals it). A copy is used only while its
    /// source's files are unchanged.
    final class SentCopies: Sendable {
        struct Copy: Sendable {
            var revision: [RawSessionReader.FileRevision]
            var folder: URL
        }

        let copies = Mutex<[String: Copy]>([:])
    }

    /// The app's library: the stores `SessionLibrary` and `RouteLibrary` use, outside any
    /// demo library.
    @MainActor static var app: SessionSyncStorage {
        var storage = SessionSyncStorage(
            recordingsRoot: RecordingStore.recordingsRoot, recentlyDeleted: .shared,
            trims: SessionLibrary.trimStore, details: SessionLibrary.detailsStore,
            staging: SyncStateStore.appDirectory.appendingPathComponent("Incoming", isDirectory: true),
            lock: RecordingTransfer.storageLock, routes: .app)
        #if MADEGOOD_VOYAGES
            storage.voyages = .app
        #endif
        return storage
    }

    /// The lock a record is read and written under: the route library's for routes and
    /// waypoints, the voyage library's for voyages, legs and log entries, the session stores'
    /// for everything else.
    func lock(for id: SyncRecordID) -> NSLock {
        if id.isRouteLibrary { return routes.lock }
        if id.isVoyageLibrary, let voyages { return voyages.lock }
        return lock
    }

    /// A session as the local library holds it, for stamping what sync hasn't seen yet.
    struct LocalSession: Equatable, Sendable {
        var sessionId: UUID
        /// When it was moved to Recently Deleted; nil when it is in History.
        var deletedAt: Date?
        var hasTrim: Bool
        var hasDetails: Bool
        /// When the recording ended (History only).
        var endedAt: Date? = nil
    }

    /// What applying an incoming record did.
    enum Outcome: Equatable, Sendable {
        /// Written (or already so): commit it to the ledger, then record `restamp` (record →
        /// whether it is now a tombstone) as one change made here: waypoints a newer route
        /// brought back from a deletion. Then commit each of `collected` as a deletion at its
        /// stamp and send it: waypoints the version left unused, removed with a stamp every
        /// device derives alike (`SyncStamp.collecting`).
        case applied(Change, restamp: [SyncRecordID: Bool] = [:], collected: [SyncRecordID: SyncStamp] = [:])
        /// Not written, and not to be committed: a recording that differs from the one here,
        /// or a body this version can't read.
        case skipped
        /// Not written: this device keeps what it holds and records it as a change made here,
        /// ordered after the incoming version (a deleted waypoint that a newer route here
        /// still uses).
        case superseded

        enum Change: Equatable, Sendable {
            case none
            case added
            case deleted
            case restored
            case edited
        }
    }

    // MARK: Reading

    /// Finished recordings in History and those in Recently Deleted, by session.
    func localSessions(isRecording: (URL) -> Bool = { _ in false }) -> [LocalSession] {
        var sessions: [UUID: LocalSession] = [:]
        for entry in recentlyDeleted.list().reversed() {
            guard let id = entry.meta?.sessionId else { continue }
            sessions[id] = LocalSession(
                sessionId: id, deletedAt: entry.deletedAt, hasTrim: hasTrim(id), hasDetails: hasDetails(id))
        }
        for entry in RecordingStore.list(in: recordingsRoot) {
            guard let meta = entry.meta, meta.endedAt != nil, !isRecording(entry.folder) else { continue }
            sessions[meta.sessionId] = LocalSession(
                sessionId: meta.sessionId, deletedAt: nil, hasTrim: hasTrim(meta.sessionId),
                hasDetails: hasDetails(meta.sessionId), endedAt: meta.endedAt.map(Date.init(timeIntervalSince1970:)))
        }
        return sessions.values.sorted { $0.sessionId.uuidString < $1.sessionId.uuidString }
    }

    /// The length of a recording's body (its container) from the sizes of its files, without
    /// reading them; nil when it is not in History. A recording from before raw format 2 is
    /// measured as its converted copy, which stays for `body(for:)` to seal under the same
    /// lock hold (or for `discardSentCopy(for:)`), so it is converted once.
    func recordingBodyLength(for session: UUID) throws -> Int? {
        guard let folder = historyFolder(for: session) else { return nil }
        return try RecordingContainer.packedLength(folder: sentCopy(of: folder) ?? folder)
    }

    /// Removes the converted copy `recordingBodyLength(for:)` kept, when the record won't be
    /// sealed after all (too large to send).
    func discardSentCopy(for session: UUID) {
        // By the folder's path, not a History lookup: the recording may have left History
        // since it was measured (moved in the Files app), and its copy must still go.
        discardSentCopy(of: recordingsRoot.appendingPathComponent(session.uuidString.lowercased(), isDirectory: true))
    }

    /// The content of a record as this device holds it, or nil when it has none to send (a
    /// recording that is not in History). Throws when it is there but can't be read now (so
    /// it is sent later, not dropped). Call under `lock(for: id)`.
    func body(for id: SyncRecordID) throws -> Data? {
        if id.isRouteLibrary { return try routes.body(for: id) }
        if id.isVoyageLibrary { return try voyages?.body(for: id) }
        guard let session = id.entity else { return nil }
        switch id.kind {
        case .sessionRecording:
            guard let folder = historyFolder(for: session) else {
                // A folder whose meta.json can't be read (yet) is there, not gone.
                let path = recordingsRoot.appendingPathComponent(session.uuidString.lowercased(), isDirectory: true)
                var isDirectory: ObjCBool = false
                if FileManager.default.fileExists(atPath: path.path, isDirectory: &isDirectory), isDirectory.boolValue {
                    throw CocoaError(.fileReadUnknown)
                }
                return nil
            }
            return try inSentForm(folder) { try RecordingContainer.pack(folder: $0) }
        case .sessionTrim:
            return try SessionRecordBodies.encode(trims.load(sessionId: session))
        case .sessionDetails:
            return try SessionRecordBodies.encode(details.load(sessionId: session))
        default:
            return nil
        }
    }

    /// Runs `body` on the recording in `folder` as sync sends it (#371), then removes any
    /// converted copy: see `sentCopy(of:)`.
    func inSentForm<T>(_ folder: URL, _ body: (URL) throws -> T) throws -> T {
        guard let sent = try sentCopy(of: folder) else { return try body(folder) }
        defer { discardSentCopy(of: folder) }
        return try body(sent)
    }

    /// The form of the recording in `folder` that sync sends, when it isn't the folder itself.
    /// A recording made before raw format 2 holds device-uptime readings, so it goes converted
    /// to the current format, as sharing sends it (`RawFormatConversion`, docs/formats.md "Raw
    /// recording v1"): a copy in `staging`, with the derived track. The folder itself is never
    /// changed (a recording is immutable). Nil for any other recording, which goes as it is.
    /// The conversion's own reading of `meta.json` decides, and a `meta.json` it can't read
    /// throws, so nothing is sent rather than a recording that might hold uptime readings.
    func sentCopy(of folder: URL) throws -> URL? {
        let fm = FileManager.default
        let revision = RawSessionReader.revision(of: folder)
        if let copy = sentCopies.copies.withLock({ $0[folder.path] }), copy.revision == revision,
            fm.fileExists(atPath: copy.folder.path)
        {
            return copy.folder
        }
        discardSentCopy(of: folder)
        let converted = staging.appendingPathComponent("sent-" + UUID().uuidString.lowercased(), isDirectory: true)
        do {
            guard try RawFormatConversion.convertToCurrent(folder: folder, into: converted) else { return nil }
            let name = RecordingStore.trackFileName
            let track = folder.appendingPathComponent(name)
            if fm.fileExists(atPath: track.path) {
                try fm.copyItem(at: track, to: converted.appendingPathComponent(name))
            }
        } catch {
            try? fm.removeItem(at: converted)
            throw error
        }
        sentCopies.copies.withLock { $0[folder.path] = .init(revision: revision, folder: converted) }
        return converted
    }

    private func discardSentCopy(of folder: URL) {
        guard let copy = sentCopies.copies.withLock({ $0.removeValue(forKey: folder.path) }) else { return }
        try? FileManager.default.removeItem(at: copy.folder)
    }

    /// Whether `folder` holds the recording in `files`: the same raw files byte for byte, or
    /// the same once a recording made before raw format 2, on either side, is in the form
    /// sync sends (a device that sent it converted, or one on an older version that sent it
    /// as stored). False when the folder can't be read, or when either side isn't a recording
    /// that converts (unreadable, or values the conversion can't write). Throws when
    /// converting fails otherwise (a full disk, say), so the record is applied again later
    /// rather than skipped.
    func holdsRecording(_ folder: URL, _ files: [RecordingContainer.File]) throws -> Bool {
        guard let here = try? RecordingContainer.files(in: folder) else { return false }
        if RecordingContainer.sameRecording(here, files) { return true }
        guard Self.isBeforeFormat2(here) || Self.isBeforeFormat2(files) else { return false }
        do {
            let sentHere = try inSentForm(folder, RecordingContainer.files(in:))
            return RecordingContainer.sameRecording(sentHere, try sentForm(of: files))
        } catch let error where RawFormatConversion.isInvalidRecording(error) || error is EncodingError {
            return false
        }
    }

    /// `files` as sync sends them: written to `staging`, then read in their sent form.
    private func sentForm(of files: [RecordingContainer.File]) throws -> [RecordingContainer.File] {
        let folder = staging.appendingPathComponent("compare-" + UUID().uuidString.lowercased(), isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for file in files { try file.data.write(to: folder.appendingPathComponent(file.name)) }
        return try inSentForm(folder, RecordingContainer.files(in:))
    }

    /// Whether a recording's `meta.json` is from before raw format 2: it has the start's
    /// device-uptime `clock` anchor.
    static func isBeforeFormat2(_ files: [RecordingContainer.File]) -> Bool {
        files.first { $0.name == RawFormat.metaFileName }.map { isBeforeFormat2(meta: $0.data) } ?? false
    }

    private static func isBeforeFormat2(meta: Data) -> Bool {
        (try? JSONSerialization.jsonObject(with: meta) as? [String: Any])?["clock"] != nil
    }

    /// The recording folder in History for a session, if it is there and complete.
    func historyFolder(for session: UUID) -> URL? {
        let folder = recordingsRoot.appendingPathComponent(session.uuidString.lowercased(), isDirectory: true)
        guard RecordingStore.entry(in: folder).meta?.sessionId == session else { return nil }
        return folder
    }

    func deletedEntry(for session: UUID) -> RecentlyDeleted.Entry? {
        recentlyDeleted.list().first { $0.meta?.sessionId == session }
    }

    private func hasTrim(_ id: UUID) -> Bool { (try? trims.load(sessionId: id)) != nil }
    private func hasDetails(_ id: UUID) -> Bool { (try? details.load(sessionId: id)) != nil }

    /// Whether this device holds a trim or details file for the record's session.
    func holdsContent(_ id: SyncRecordID) -> Bool {
        guard let session = id.entity else { return false }
        switch id.kind {
        case .sessionTrim: return hasTrim(session)
        case .sessionDetails: return hasDetails(session)
        default: return false
        }
    }

    /// Removes a session's details and trim (it is deleted here for good), calling `forget`
    /// for each record right after its own removal succeeds, so a failed removal leaves that
    /// file and its ledger entry together. Tries both; throws the first error. Call under
    /// `lock`.
    func dropMetadata(of session: UUID, forget: (SyncRecordID) -> Void) throws {
        var failure: (any Error)?
        do {
            try details.remove(sessionId: session)
            forget(SyncRecordID(.sessionDetails, session))
        } catch {
            failure = error
        }
        do {
            try trims.restoreOriginal(sessionId: session)
            forget(SyncRecordID(.sessionTrim, session))
        } catch {
            failure = failure ?? error
        }
        if let failure { throw failure }
    }

    // MARK: Applying

    /// Writes an incoming version through the app's stores. Call under `lock(for:)`, between
    /// `SyncLedger.decide` (which said `.apply`) and `commit`; `ledger` is the ledger then.
    /// A trim or details for a session deleted here for good isn't written (a pull fetches it
    /// if the session returns).
    func apply(_ record: SyncRecord, ledger: SyncLedger) throws -> Outcome {
        if record.id.isRouteLibrary { return try routes.apply(record, ledger: ledger) }
        if record.id.isVoyageLibrary { return try voyages?.apply(record, ledger: ledger) ?? .skipped }
        guard let session = record.id.entity else { return .skipped }
        switch (record.id.kind, record.body) {
        case (.sessionRecording, .data(let body)):
            return try applyRecording(body, session: session)
        case (.sessionRecording, .tombstone):
            guard let folder = historyFolder(for: session) else {
                // Never here, or already deleted for good: `SessionSync` drops any name, notes
                // or trim that arrived for it (`dropMetadata`) first. One in Recently Deleted
                // keeps them.
                return .applied(.none)
            }
            // The deletion time is the tombstone's revision, so the 30 days to undo it run
            // from the same moment on every device.
            let deletedAt = Date(timeIntervalSince1970: Double(record.stamp.revision) / 1000)
            try recentlyDeleted.moveIn(folder, now: deletedAt)
            return .applied(.deleted)
        case (.sessionTrim, let body):
            // `try?` would flatten "no trim" (nil) into "unreadable".
            guard case .success(let trim) = Result(catching: { try SessionRecordBodies.decodeTrim(body) }) else {
                return .skipped
            }
            if let trim {
                try trims.save(trim, sessionId: session)
            } else {
                try trims.restoreOriginal(sessionId: session)
            }
            return .applied(.edited)
        case (.sessionDetails, let body):
            guard case .success(let details) = Result(catching: { try SessionRecordBodies.decodeDetails(body) }) else {
                return .skipped
            }
            try self.details.save(details ?? SessionDetails(), sessionId: session)
            return .applied(.edited)
        default:
            return .skipped
        }
    }

    /// A recording is immutable: one that is already here (in History or Recently Deleted)
    /// is never overwritten. The same recording in Recently Deleted comes back to History
    /// (it was recovered on another device); a different one with the same ID is skipped.
    private func applyRecording(_ body: Data, session: UUID) throws -> Outcome {
        guard let files = try? RecordingContainer.unpack(body) else { return .skipped }
        let fm = FileManager.default
        let destination = recordingsRoot.appendingPathComponent(session.uuidString.lowercased(), isDirectory: true)
        if fm.fileExists(atPath: destination.path) {
            return try holdsRecording(destination, files) ? .applied(.none) : .skipped
        }
        if let deleted = deletedEntry(for: session) {
            guard try holdsRecording(deleted.recording, files) else { return .skipped }
            try recentlyDeleted.restore(deleted, to: recordingsRoot)
            return .applied(.restored)
        }
        // Unpacked beside History, then moved in whole.
        let folder = staging.appendingPathComponent(UUID().uuidString.lowercased(), isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        do {
            for file in files {
                try file.data.write(to: folder.appendingPathComponent(file.name), options: .atomic)
            }
            // Only the session it was sent as: its ID names the folder and the record.
            guard (try? RawSessionReader.readMeta(folder: folder))?.sessionId == session else {
                try? fm.removeItem(at: folder)
                return .skipped
            }
            try fm.createDirectory(at: recordingsRoot, withIntermediateDirectories: true)
            try fm.moveItem(at: folder, to: destination)
        } catch {
            try? fm.removeItem(at: folder)
            throw error
        }
        return .applied(.added)
    }

    /// Puts a recording that reappeared in History (the watch sent it again after it was
    /// deleted) back in Recently Deleted, deleted at `deletedAt`, as on the devices that
    /// applied the deletion. A copy already there stays the only one. Call under `lock`.
    /// Returns the History entry it took away.
    func returnToRecentlyDeleted(_ session: UUID, deletedAt: Date) throws -> RecordingStore.Entry? {
        guard let folder = historyFolder(for: session) else { return nil }
        let entry = RecordingStore.entry(in: folder)
        if let existing = deletedEntry(for: session),
            let there = try? RecordingContainer.files(in: existing.recording),
            // Unknown now (a full disk): keep both copies rather than leave it in History.
            (try? holdsRecording(folder, there)) == true
        {
            try FileManager.default.removeItem(at: folder)
        } else {
            _ = try recentlyDeleted.moveIn(folder, now: deletedAt)
        }
        return entry
    }

    /// Clears unpacked recordings a stop left behind. Call at launch, before syncing.
    func removeStaging() {
        try? FileManager.default.removeItem(at: staging)
    }
}

extension SyncRecordID {
    /// A route or waypoint (the route library), not a session's record.
    var isRouteLibrary: Bool { kind == .route || kind == .waypoint }
}

/// The bodies of `session.trim` and `session.details` records (docs/formats.md, "Session
/// records"): small JSON objects with sorted keys and a version, or an empty body for "none"
/// (the original recording; no name, notes or wind).
enum SessionRecordBodies {
    enum Error: Swift.Error { case unsupportedVersion }

    private struct Trim: Codable {
        struct Span: Codable {
            var start: Double
            var end: Double
        }
        var version: Int
        var keptSpans: [Span]
    }

    private struct Details: Codable {
        var version: Int
        var name: String?
        var notes: String?
        var windFromDegreesTrue: Double?
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    static func encode(_ trim: SessionTrim?) throws -> Data {
        guard let trim else { return Data() }
        let spans = trim.retainedRanges.map { Trim.Span(start: $0.lowerBound, end: $0.upperBound) }
        return try encoder.encode(Trim(version: 1, keptSpans: spans))
    }

    static func encode(_ details: SessionDetails?) throws -> Data {
        guard let details, !details.isEmpty else { return Data() }
        return try encoder.encode(
            Details(
                version: 1, name: details.name.isEmpty ? nil : details.name,
                notes: details.notes.isEmpty ? nil : details.notes, windFromDegreesTrue: details.windFromDegreesTrue))
    }

    /// Nil for the original recording (an empty body, or a tombstone).
    static func decodeTrim(_ body: SyncRecord.Body) throws -> SessionTrim? {
        guard case .data(let data) = body, !data.isEmpty else { return nil }
        let trim = try JSONDecoder().decode(Trim.self, from: data)
        guard trim.version == 1 else { throw Error.unsupportedVersion }
        return try SessionTrim(retaining: trim.keptSpans.map { span in
            guard span.start <= span.end else { throw SessionTrim.Error.invalidBounds }
            return span.start...span.end
        })
    }

    /// Nil for no name, notes or wind (an empty body, or a tombstone).
    static func decodeDetails(_ body: SyncRecord.Body) throws -> SessionDetails? {
        guard case .data(let data) = body, !data.isEmpty else { return nil }
        let details = try JSONDecoder().decode(Details.self, from: data)
        guard details.version == 1 else { throw Error.unsupportedVersion }
        let value = SessionDetails(
            name: details.name ?? "", notes: details.notes ?? "", windFromDegreesTrue: details.windFromDegreesTrue)
        return value.isEmpty ? nil : value
    }
}
