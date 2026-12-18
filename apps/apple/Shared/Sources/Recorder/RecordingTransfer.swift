import Foundation
import Synchronization
import WatchConnectivity
import WaterKit

#if os(watchOS)
    import WatchKit
#endif

/// Moves finished recordings from the watch to the phone.
///
/// - The watch sends each file with `WCSession.transferFile` (each stream is already
///   gzipped): small files first, `meta.json` last, and files over 1 MB in parts
///   (`TransferParts`), which the phone joins. WatchConnectivity sends one file at a time and
///   slowly (a 35 MB motion stream takes many minutes), so parts keep an interruption from
///   starting a large file over.
/// - The phone stores each file durably (atomic replace for duplicates) and only then
///   acknowledges it with `transferUserInfo`, which is queued, delivered in order and
///   delivered even if the watch app isn't running. Each acknowledgment lists every
///   recording file the phone holds for that session right then, with its size.
/// - The watch deletes a recording only when one acknowledgment shows the phone holding
///   **every** file of it at the same size (`isDelivered`). Acknowledgments are not added
///   up over time: if the phone loses a file it acknowledged earlier (the user deletes a
///   half-received recording, or a replace fails), the next list shows it, and the watch
///   keeps the recording and sends it again on the next launch. An acknowledgment without
///   a list (a phone build from before it) never deletes anything.
/// - The recording in progress is never sent or deleted (`markActive`).
/// - WatchConnectivity can leave a transfer outstanding forever without calling back. Each
///   transfer carries the time it was queued. A recording whose transfers are moving is
///   never canceled; one whose transfers have not moved (`shouldRequeue`) is canceled and
///   queued again, at launch once queued for `stuckAfter`, on "Send again" right away.
///   Canceling never touches the recording's files, and the phone keeps duplicates.
/// - Each acknowledgment also lists the parts the phone holds of files still arriving. The
///   watch keeps the latest list (`PhoneHolds`) across launches and sends only what the
///   phone lacks; it never deletes on that list, only on a live acknowledgment.
/// - Progress in the background (docs/watch-transfer.md): every acknowledgment that does
///   not complete a recording sends the watch round again, which tops up its window of
///   parts; acknowledgments wake a suspended watch app (`finishBackgroundDelivery`). While
///   recordings wait the watch keeps a background app refresh scheduled
///   (`TransferPolicy.nextRefresh`, `resumeFromRefresh`), and a failed transfer goes again
///   after a backoff (`TransferPolicy.retryDelay`). Sends run one at a time on a serial
///   queue, so a part is never queued twice by callers racing.
/// - The fast path (`MessageTransfer`): while the watch app is open and the phone is
///   reachable, the watch sends the same units as message chunks instead (one unit at a
///   time), and queues no new file transfers. The phone assembles each unit and stores it
///   through the same path as a received file. Background sending is files only.
/// - The phone may be launched in the background to receive: the app activates the session
///   at launch, before any UI, and storing and joining run under an expiring background
///   activity. Joins cut short are finished, and acknowledged, at the next activation.
///
/// - Raw format versions (docs/formats.md): the phone advertises the versions it reads
///   (`rawVersions` in its application context; a phone build without it reads only 1).
///   The watch records in the latest version only once its phone reads it, and in version 2
///   until then (`recordingVersion`). It sends a recording only to a phone that reads its
///   version and otherwise keeps it, and the phone never acknowledges a `meta.json` whose
///   version it cannot read.
///
/// The watch never talks to the API (docs/PLAN.md §4.1); the phone is the hub.
final class RecordingTransfer: NSObject, WCSessionDelegate, Sendable {
    static let shared = RecordingTransfer()

    /// Posted on the main queue when the phone has stored a file.
    static let didReceiveFile = Notification.Name("RecordingTransfer.didReceiveFile")
    /// Posted on the main queue when the watch has removed a fully delivered recording.
    static let didDeliverRecording = Notification.Name("RecordingTransfer.didDeliverRecording")

    private enum Key {
        static let sessionId = "sessionId"
        static let file = "file"
        static let stored = "stored"
        static let settings = "settings"
        static let rawVersions = "rawVersions"
        static let messageTransfer = "messageTransfer"
        /// The iPhone's personal records, for the watch's new-record alert
        /// (`PersonalRecordsSnapshot`). Optional: older watch apps ignore it, and an older
        /// iPhone app never sends it, so that watch has no records and announces none.
        static let personalRecords = "personalRecords"
        static let queuedAt = "queuedAt"
        static let files = "files"
        static let expectedFiles = "expectedFiles"
        static let parts = "parts"
    }

    /// Which outstanding transfers a send cancels and queues again.
    enum Requeue {
        /// None: only files not in flight are queued.
        case none
        /// Those outstanding for `stuckAfter` (each launch).
        case stuck
        /// All of them ("Send again").
        case all
    }

    /// The recording files in `folder` and their sizes; nil if the folder cannot be read.
    /// The phone sends this with each acknowledgment, and the watch compares it with its own.
    static func recordingFiles(in folder: URL) -> [String: Int64]? {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: folder.path) else { return nil }
        var files: [String: Int64] = [:]
        for name in names where RecordingStore.isRecordingFileName(name) {
            let url = folder.appendingPathComponent(name)
            guard let attributes = try? fm.attributesOfItem(atPath: url.path),
                attributes[.type] as? FileAttributeType == .typeRegular,
                let size = (attributes[.size] as? NSNumber)?.int64Value
            else { return nil }
            files[name] = size
        }
        return files
    }

    /// The phone's list of stored files from an acknowledgment; nil if it has none (a phone
    /// build from before the list) or it is malformed.
    static func phoneFiles(fromAcknowledgement userInfo: [String: Any]) -> [String: Int64]? {
        guard let raw = userInfo[Key.files] as? [String: Any] else { return nil }
        var files: [String: Int64] = [:]
        for (name, value) in raw {
            guard let size = (value as? NSNumber)?.int64Value else { return nil }
            files[name] = size
        }
        return files
    }

    /// Whether the phone holds every file of a recording the watch holds as `local`, at the
    /// same size. An empty recording is never delivered.
    static func isDelivered(local: [String: Int64], phone: [String: Int64]) -> Bool {
        !local.isEmpty && local.allSatisfy { phone[$0.key] == $0.value }
    }

    /// Why `phone` does not cover `local` yet, one line per file, for the diagnostics; empty
    /// exactly when `isDelivered`.
    static func deliveryGaps(local: [String: Int64], phone: [String: Int64]) -> [String] {
        if local.isEmpty { return ["no recording files on the watch"] }
        return local.sorted { $0.key < $1.key }.compactMap { name, size in
            guard let held = phone[name] else { return "\(name) missing on iPhone" }
            return held == size ? nil : "\(name) is \(held) bytes on iPhone, \(size) on the watch"
        }
    }

    /// A file transfer still queued or in progress, for the diagnostics.
    struct Outstanding: Hashable, Sendable {
        var file: String
        var part: Int?
        var parts: Int?
        var queuedAt: Date?
        var fractionCompleted: Double
        var isTransferring: Bool

        var name: String {
            guard let part, let parts else { return file }
            return "\(file) part \(part + 1)/\(parts)"
        }
    }

    /// What the phone said it holds of a recording in its latest acknowledgment: whole files
    /// with their sizes, and the parts of files still arriving. The watch keeps it across
    /// launches to send only what the phone lacks; it never deletes on it.
    struct PhoneHolds: Codable, Equatable, Sendable {
        var files: [String: Int64] = [:]
        var parts: [String: [Int]] = [:]
    }

    /// The raw versions the phone build that sent an acknowledgment reads. Builds that
    /// leave them out predate version 3 and read at most 1 and 2.
    static func phoneRawVersions(fromAcknowledgement userInfo: [String: Any]) -> Set<Int> {
        (userInfo[Key.rawVersions] as? [Int]).map(Set.init) ?? [1, 2]
    }

    /// The phone's parts of files still arriving, from an acknowledgment; empty when it has
    /// none (or is from a build before parts).
    static func phoneParts(fromAcknowledgement userInfo: [String: Any]) -> [String: [Int]] {
        guard let raw = userInfo[Key.parts] as? [String: Any] else { return [:] }
        return raw.compactMapValues { value in
            (value as? [Any])?.compactMap { ($0 as? NSNumber)?.intValue }
        }
    }

    /// One transfer: a whole file, or one part of one.
    struct Unit: Hashable, Sendable {
        var file: String
        var part: TransferParts.Part?
        var length: Int64

        var key: UnitKey { part.map(UnitKey.init) ?? .whole(file) }
    }

    /// A transfer's file and part (with the part's layout, so parts cut another way are told
    /// apart), to tell what is in flight.
    struct UnitKey: Hashable, Sendable {
        var file: String
        var part: Int?
        var layout: String?

        static func whole(_ file: String) -> UnitKey { UnitKey(file: file, part: nil, layout: nil) }

        init(file: String, part: Int?, layout: String?) {
            self.file = file
            self.part = part
            self.layout = layout
        }

        init(_ part: TransferParts.Part) {
            self.init(file: part.file, part: part.index, layout: TransferParts.layoutKey(part))
        }
    }

    /// What to send of a recording whose files are `local`, in order: smallest first and
    /// `meta.json` last, so the phone sees a recording complete only when all of it is
    /// there, and a large file never holds up the small ones. Files over a part's size go in
    /// parts. Leaves out what is in flight (a whole file in flight covers its parts) and what
    /// `holds` says the phone has (parts only of the same layout), and what is in `handedOver`
    /// (delivered, the phone's acknowledgment not in yet). `meta.json` goes unless it is in
    /// flight or the phone holds it at this size while something else of the recording is
    /// in flight, handed over or queued (their acknowledgments tell the watch what the phone
    /// holds). So when `holds` claims everything, `meta.json` goes alone and its
    /// acknowledgment corrects a stale `holds`; and an acknowledgment of `meta.json` that
    /// arrives while the last parts are still on their way does not queue it again, and
    /// again. At most `window` parts are in flight at once; `meta.json` waits until
    /// everything else is queued or handed over.
    static func units(
        local: [String: Int64], holds: PhoneHolds?, inFlight: Set<UnitKey>, handedOver: Set<UnitKey> = [],
        partSize: Int64 = TransferParts.partSize, window: Int = TransferPolicy.largestWindow
    ) -> [Unit] {
        var units: [Unit] = []
        for (name, size) in local {
            let isMeta = name == RawFormat.metaFileName
            if !isMeta, holds?.files[name] == size { continue }
            if inFlight.contains(.whole(name)) { continue }
            // Only the fast path hands over whole files (a reply that says stored); a file
            // transfer's handover is recorded for parts only.
            if handedOver.contains(.whole(name)) { continue }
            let parts = isMeta ? [] : TransferParts.plan(file: name, size: size, partSize: partSize)
            if parts.isEmpty {
                units.append(Unit(file: name, part: nil, length: size))
                continue
            }
            let held = Set(holds?.parts[TransferParts.layoutKey(parts[0])] ?? [])
            for part in parts where !held.contains(part.index) {
                let key = UnitKey(part)
                guard !inFlight.contains(key), !handedOver.contains(key) else { continue }
                units.append(Unit(file: name, part: part, length: part.length))
            }
        }
        let sorted = units.sorted { a, b in
            let aMeta = a.file == RawFormat.metaFileName
            let bMeta = b.file == RawFormat.metaFileName
            if aMeta != bMeta { return bMeta }
            if a.length != b.length { return a.length < b.length }
            if a.file != b.file { return a.file < b.file }
            return (a.part?.index ?? 0) < (b.part?.index ?? 0)
        }
        var budget = max(0, window - inFlight.filter { $0.part != nil }.count)
        var leftOut = false
        let queued = sorted.filter { unit in
            if unit.file == RawFormat.metaFileName { return !leftOut }
            guard unit.part != nil else { return true }
            guard budget > 0 else {
                leftOut = true
                return false
            }
            budget -= 1
            return true
        }
        let meta = RawFormat.metaFileName
        let metaHeld = local[meta].map { holds?.files[meta] == $0 } ?? false
        // Handed-over parts the phone already lists are not waiting for an acknowledgment
        // (for example all parts held while the join waits for background time on the phone:
        // meta.json then goes, and brings the phone back to the join).
        let awaitingAcknowledgement = handedOver.contains { key in
            guard key.file != meta, holds?.files[key.file] != local[key.file] else { return false }
            guard let layout = key.layout, let index = key.part else { return true }
            return holds?.parts[layout]?.contains(index) != true
        }
        let othersMoving =
            queued.contains { $0.file != meta } || inFlight.contains { $0.file != meta } || awaitingAcknowledgement
        return metaHeld && othersMoving ? queued.filter { $0.file != meta } : queued
    }

    /// How a recording's outstanding transfers have moved (watch side). Kept across launches
    /// (each background wake is a short look, often in a new process), so a later look can
    /// tell a transfer that has sat at the same progress since an earlier one from a transfer
    /// it sees for the first time.
    struct ProgressTracker: Codable, Equatable, Sendable {
        /// The last progress seen of each outstanding transfer (by a key naming the transfer,
        /// including when it was queued). Only the transfers of the latest look are kept.
        private var fractions: [String: Double] = [:]
        /// The last time a transfer was seen moving: progress that grew, a transfer first seen
        /// with progress, or a transfer that finished.
        private(set) var lastChange: Date?

        /// Notes each transfer's progress; returns whether any has progress, and the last time
        /// one was seen moving.
        mutating func observe(_ samples: [(key: String, fraction: Double)], now: Date) -> (
            anyProgress: Bool, since: Date?
        ) {
            var anyProgress = false
            var seen: [String: Double] = [:]
            for (key, fraction) in samples {
                if fraction > 0 {
                    anyProgress = true
                    if fraction > (fractions[key] ?? 0) { lastChange = now }
                }
                seen[key] = fraction
            }
            fractions = seen
            return (anyProgress, lastChange)
        }

        mutating func finished(at date: Date) {
            lastChange = date
        }
    }

    /// Serializes storing received files with deleting recordings on the phone, so a
    /// recording deleted as its last file is stored can't be acknowledged as complete (and
    /// then deleted on the watch too).
    static let storageLock = NSLock()

    /// How long a recording's transfers may stay outstanding without moving before a launch
    /// treats them as stuck and queues them again.
    static let stuckAfter: TimeInterval = 15 * 60
    /// How long transfers that have started may go without moving before "Send again"
    /// treats them as stalled.
    static let stalledAfter: TimeInterval = 2 * 60

    /// Whether to cancel a recording's outstanding transfers and queue them again.
    /// - Never while they move: some has progress (`anyProgress`) and `progressSince` (the
    ///   last time they were seen moving, or first seen, kept across launches) is under
    ///   `stalledAfter` ago.
    /// - "Send again" (`.all`): otherwise, yes.
    /// - Launch and background refresh (`.stuck`): if some has started, only once none has
    ///   moved for `stuckAfter` (a transfer first seen with progress counts as moving then,
    ///   so a first look never cancels a started transfer); if none has started, once the
    ///   oldest has waited `stuckAfter`. A transfer without a time (queued by a build before
    ///   times) counts as waited, as does one whose time is that far in the future (the clock
    ///   was changed).
    static func shouldRequeue(
        oldestQueuedAt: Date?, anyProgress: Bool, progressSince: Date?, now: Date, requeue: Requeue
    ) -> Bool {
        if requeue == .none { return false }
        if anyProgress, let progressSince, abs(now.timeIntervalSince(progressSince)) < stalledAfter { return false }
        if requeue == .all { return true }
        if anyProgress {
            guard let progressSince else { return false }
            return abs(now.timeIntervalSince(progressSince)) >= stuckAfter
        }
        guard let oldestQueuedAt else { return true }
        return abs(now.timeIntervalSince(oldestQueuedAt)) >= stuckAfter
    }

    /// Whether a transfer ended because it was canceled (by `send` restarting it or by
    /// the recording being delivered), which is no reason to retry.
    static func isCancellation(_ error: NSError) -> Bool {
        error.domain == NSCocoaErrorDomain && error.code == NSUserCancelledError
    }

    /// "45 s" or "15 min", for the log.
    static func describe(_ interval: TimeInterval) -> String {
        interval < 90 ? "\(Int(interval.rounded())) s" : "\(Int((interval / 60).rounded())) min"
    }

    /// The time a transfer was queued, from its metadata.
    static func queuedAt(metadata: [String: Any]?) -> Date? {
        (metadata?[Key.queuedAt] as? Double).map(Date.init(timeIntervalSince1970:))
    }

    /// The raw recording versions this build reads, as it tells the other device.
    static let readableRawVersions = RawFormat.readableVersions.sorted()

    /// The raw versions a phone reads, from its application context. Builds from before raw
    /// format 2 do not say, and read only version 1.
    static func phoneRawVersions(fromContext context: [String: Any]) -> Set<Int> {
        (context[Key.rawVersions] as? [Int]).map(Set.init) ?? [1]
    }

    /// The raw format version a recording on a watch paired with a phone that reads `phone`
    /// is written in: the latest writable version the phone reads. A phone that reads none of
    /// them (a build from before raw format 2) gets the oldest, 2, which waits on the watch
    /// until the phone app is updated, as before. So a watch updated before its phone never
    /// records a version the phone cannot take.
    static func recordingVersion(phoneReads phone: Set<Int>) -> Int {
        let writable = RawFormat.writableVersions.sorted()
        return writable.last { phone.contains($0) } ?? writable[0]
    }

    /// The raw format version for a recording starting now on this device. The phone reads
    /// everything it writes, so it writes the latest; the watch asks `recordingVersion(phoneReads:)`
    /// with the phone's last application context (empty before the first one arrives).
    static func recordingVersion() -> Int {
        #if os(watchOS)
            recordingVersion(phoneReads: phoneRawVersions(fromContext: WCSession.default.receivedApplicationContext))
        #else
            RawFormat.version
        #endif
    }

    /// Whether the phone's app takes recordings by message (`MessageTransfer`), from its
    /// application context: only a build that says it speaks this build's chunk version.
    static func phoneTakesMessages(fromContext context: [String: Any]) -> Bool {
        (context[Key.messageTransfer] as? Int) == MessageTransfer.version
    }

    /// Whether a recording of `version` may go to a phone that reads `phone`. Fails closed:
    /// a recording whose version could not be read stays on the watch (a phone build that
    /// predates the check would acknowledge it, and the watch would delete it).
    static func mayDeliver(version: Int?, toPhoneReading phone: Set<Int>) -> Bool {
        guard let version else { return false }
        return phone.contains(version)
    }

    /// Whether the recording in `folder` may go to a phone that reads `phone`: its
    /// `meta.json` names a raw format version the phone advertises.
    static func mayDeliver(folder: URL, toPhoneReading phone: Set<Int>) -> Bool {
        let data = try? Data(contentsOf: folder.appendingPathComponent(RawFormat.metaFileName))
        return mayDeliver(version: data.flatMap(metaVersion), toPhoneReading: phone)
    }

    /// The raw format version a `meta.json` declares, read from its header alone so a
    /// version this build cannot decode is still known; nil if it is not a raw recording's.
    static func metaVersion(_ data: Data) -> Int? {
        struct Header: Decodable {
            var format: String?
            var version: Int?
        }
        guard let header = try? JSONDecoder().decode(Header.self, from: data),
            header.format == RawFormat.formatName
        else { return nil }
        return header.version
    }

    /// Whether the phone may acknowledge this `meta.json`: only a version it reads. Until
    /// then the watch keeps the recording.
    static func acknowledgesMeta(_ data: Data) -> Bool {
        guard let version = metaVersion(data) else { return false }
        return RawFormat.readableVersions.contains(version)
    }

    /// Whether settings go to and come from the other device. A Debug launch with
    /// `-demoSession` (UI tests, screenshots) keeps its settings to itself: it neither applies
    /// the paired device's settings (which would undo `-resetSettings` and leak one test's
    /// edits into the next) nor sends its own (which would overwrite the paired device's).
    let syncsSettings: Bool

    /// Whether a launch with these arguments syncs settings (`syncsSettings`).
    static func syncsSettings(arguments: [String]) -> Bool {
        !DemoFeed.isEnabled(arguments: arguments)
    }

    init(syncsSettings: Bool = RecordingTransfer.syncsSettings(arguments: ProcessInfo.processInfo.arguments)) {
        self.syncsSettings = syncsSettings
        super.init()
    }

    /// Folder names of recordings being written right now; never sent or deleted.
    private let active = Mutex<Set<String>>([])
    /// The phone's latest acknowledged holdings per recording (watch side), kept across
    /// launches so a resend skips what already arrived.
    private let phoneHolds = Mutex<[String: PhoneHolds]>(RecordingTransfer.loadPhoneHolds())
    private static let phoneHoldsKey = "transferPhoneHolds"
    /// How each recording's outstanding transfers have moved, kept across launches (watch
    /// side).
    private let progress = Mutex<[String: ProgressTracker]>(RecordingTransfer.loadProgress())
    private static let progressDefaultsKey = "transferProgress"
    /// Parts each recording handed to the phone whose acknowledgment is not in yet, and when
    /// (watch side). Not sent again for `handoverGrace`: queuing a just-delivered part again
    /// would cycle the window through the same parts while the acknowledgments lag.
    private let handedOver = Mutex<[String: [UnitKey: Date]]>([:])
    /// How long a delivered part waits for the phone's acknowledgment before it may go again.
    static let handoverGrace: TimeInterval = 10 * 60
    /// Failed rounds in a row per recording, and when the pending retry is due (watch side).
    private let retries = Mutex<[String: Retry]>(RecordingTransfer.loadRetries())
    private static let retriesDefaultsKey = "transferRetries"
    /// Whether this launch has armed the retries kept from an earlier one.
    private let retriesResumed = Mutex(false)
    /// When the background app refresh asked for last is due (watch side).
    private let scheduledRefresh = Mutex<Date?>(nil)
    /// Delivered content and sends still being handled; a background task waits for 0.
    private let busy = Mutex(0)
    /// Per recording, transfers queued whose callback is not handled yet (`Submitted`).
    private let submitted = Mutex<[String: Submitted]>([:])
    /// When the activation under way started; nil once it completed, either way.
    private let activationStartedAt = Mutex<Date?>(nil)
    /// Runs sends one at a time (watch side), and every step of the fast path, so choosing
    /// what goes by message and what goes as a file never races.
    private let sendQueue = DispatchQueue(label: "RecordingTransfer.send", qos: .utility)
    /// The fast path's state (watch side).
    private let fastPath = Mutex(FastPath())

    /// The fast path's state (watch side): whether the app is on screen, the chunk size that
    /// works, a pause after a failure, and the unit being sent by message, if any.
    struct FastPath: Sendable {
        var foreground = false
        var chunkSize = MessageTransfer.largestChunk
        /// Why the fast path is off for the rest of the process (messages too large even at
        /// the smallest chunk).
        var disabled: String?
        var failures = 0
        var pausedUntil: Date?
        var run: FastRun?
        var generation = 0
        /// Whether the last thing logged was that sending goes by message.
        var inUse = false
    }

    /// One unit on its way by message (watch side). It holds the unit's bytes (at most a
    /// part) and the next offset to send; a reply or error of an older run is ignored.
    struct FastRun: Sendable {
        var generation: Int
        var sessionId: String
        var unit: Unit
        var data: Data
        var crc: UInt32
        var offset: Int64 = 0
        var stalls = 0
        var messages = 0
        var startedAt: Date
        var lastActivity: Date

        /// Whether it still counts as in flight: a reply or error came, or a message went,
        /// within `MessageTransfer.claimGrace`.
        func isLive(now: Date) -> Bool {
            abs(now.timeIntervalSince(lastActivity)) < MessageTransfer.claimGrace
        }
    }

    /// What the watch's diagnostics show of the fast path.
    struct FastPathStatus: Equatable, Sendable {
        var byMessage: Bool
        var detail: String
        var chunkSize: Int
    }

    /// A recording's failed rounds in a row and its pending retry (watch side). The retry's
    /// time gates every send of the recording: until it is due, nothing of the recording is
    /// queued (other transfers in flight carry on), so the backoff holds however often
    /// finished parts, acknowledgments and refreshes ask to send.
    struct Retry: Codable, Equatable, Sendable {
        var failures = 0
        var at: Date?

        /// Whether a retry is pending at `now`.
        func isPending(now: Date) -> Bool {
            at.map { $0 > now } ?? false
        }

        /// A transfer failed. Starts a retry after `TransferPolicy.retryDelay` and returns
        /// its time, or nil if one is already pending (parts failing together, or a part
        /// queued before the failure failing during the backoff, count once).
        mutating func failed(now: Date) -> Date? {
            guard !isPending(now: now) else { return nil }
            failures += 1
            let due = now.addingTimeInterval(TransferPolicy.retryDelay(afterFailures: failures))
            at = due
            return due
        }

        /// A transfer finished or the phone acknowledged one. Clears the failures only once
        /// no retry is pending: a transfer queued before the failure that lands during the
        /// backoff says nothing about whether the link works again.
        mutating func succeeded(now: Date) {
            if !isPending(now: now) { failures = 0 }
        }

        /// Whether a send may queue the recording's transfers now: no retry is pending, or the
        /// user asked ("Send again").
        func allowsSend(now: Date, userAsked: Bool) -> Bool {
            userAsked || !isPending(now: now)
        }

        /// The retry due at `due` ran (its timer fired). A later retry, started after it was
        /// due, stays.
        mutating func fired(_ due: Date) {
            if at == due { at = nil }
        }
    }

    /// Transfers of one recording this process queued whose `didFinish` it has not handled
    /// yet (watch side). WatchConnectivity drops a finished transfer from
    /// `outstandingFileTransfers` before the callback runs, so in that gap a part is neither
    /// outstanding nor handed over nor failed; counting it in flight until its callback is
    /// handled keeps a send from queuing it again before its failure sets the retry.
    struct Submitted: Sendable {
        /// How long a transfer may be missing from `outstandingFileTransfers` without a
        /// callback before it is no longer counted (it was lost, for instance).
        static let callbackGrace: TimeInterval = 60

        private struct Entry: Sendable {
            var key: UnitKey
            var missingSince: Date?
        }
        private var entries: [String: Entry] = [:]

        var isEmpty: Bool { entries.isEmpty }

        /// Recorded before the transfer is handed to WatchConnectivity, so its callback can
        /// never come first.
        mutating func add(id: String, key: UnitKey) {
            entries[id] = Entry(key: key)
        }

        /// Its callback was handled (after the retry or the handover it records), or it was
        /// canceled.
        mutating func finished(id: String) {
            entries[id] = nil
        }

        /// The units to count in flight, given the transfers WatchConnectivity still lists:
        /// all submitted ones but those missing for `callbackGrace`, which are dropped.
        mutating func inFlight(outstanding: Set<String>, now: Date) -> Set<UnitKey> {
            for (id, entry) in entries where !outstanding.contains(id) {
                let since = entry.missingSince ?? now
                if abs(now.timeIntervalSince(since)) >= Self.callbackGrace {
                    entries[id] = nil
                } else {
                    entries[id]?.missingSince = since
                }
            }
            for id in outstanding where entries[id] != nil { entries[id]?.missingSince = nil }
            return Set(entries.values.map(\.key))
        }
    }

    /// Names one transfer (its file, part and layout, and when it was queued), from its
    /// metadata.
    static func transferID(metadata: [String: Any]?) -> String? {
        guard let metadata, let file = metadata[Key.file] as? String else { return nil }
        let part = try? TransferParts.part(file: file, metadata: metadata)
        let layout = part.map(TransferParts.layoutKey) ?? "whole"
        return "\(file)#\(part?.index ?? -1)#\(layout)#\(metadata[Key.queuedAt] as? Double ?? 0)"
    }

    /// Runs `work`, counted as busy for a background task waiting on it.
    private func whileBusy<T>(_ work: () throws -> T) rethrows -> T {
        busy.withLock { $0 += 1 }
        defer { busy.withLock { $0 -= 1 } }
        return try work()
    }

    private static func loadPhoneHolds() -> [String: PhoneHolds] {
        UserDefaults.standard.data(forKey: phoneHoldsKey)
            .flatMap { try? JSONDecoder().decode([String: PhoneHolds].self, from: $0) } ?? [:]
    }

    private static func loadProgress() -> [String: ProgressTracker] {
        UserDefaults.standard.data(forKey: progressDefaultsKey)
            .flatMap { try? JSONDecoder().decode([String: ProgressTracker].self, from: $0) } ?? [:]
    }

    /// Retries kept across launches, so a relaunch during a backoff neither sends at once
    /// nor starts the count over.
    private static func loadRetries() -> [String: Retry] {
        UserDefaults.standard.data(forKey: retriesDefaultsKey)
            .flatMap { try? JSONDecoder().decode([String: Retry].self, from: $0) } ?? [:]
    }

    /// Changes the retries of recordings, saving them when they changed.
    @discardableResult
    private func updateRetries<T>(_ body: (inout [String: Retry]) -> T) -> T {
        retries.withLock { all in
            let before = all
            let result = body(&all)
            if all != before, let data = try? JSONEncoder().encode(all) {
                UserDefaults.standard.set(data, forKey: Self.retriesDefaultsKey)
            }
            return result
        }
    }

    /// Changes the progress kept of recordings, saving it when it changed.
    @discardableResult
    private func updateProgress<T>(_ body: (inout [String: ProgressTracker]) -> T) -> T {
        progress.withLock { all in
            let before = all
            let result = body(&all)
            if all != before, let data = try? JSONEncoder().encode(all) {
                UserDefaults.standard.set(data, forKey: Self.progressDefaultsKey)
            }
            return result
        }
    }

    private func setPhoneHolds(_ holds: PhoneHolds?, sessionId: String) {
        phoneHolds.withLock { all in
            all[sessionId] = holds
            if let data = try? JSONEncoder().encode(all) {
                UserDefaults.standard.set(data, forKey: Self.phoneHoldsKey)
            }
        }
    }

    private var log: TransferLog { .shared }

    func activate() {
        guard WCSession.isSupported() else { return }
        activationStartedAt.withLock { $0 = Date() }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    /// Activates the session if it is not activated and no activation is under way
    /// (`TransferPolicy.shouldActivate`), for instance after an activation failed.
    func ensureActivated() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        let delegateInstalled = session.delegate === self
        guard
            TransferPolicy.shouldActivate(
                delegateInstalled: delegateInstalled, notActivated: session.activationState == .notActivated,
                activationStartedAt: activationStartedAt.withLock { $0 }, now: Date())
        else { return }
        if delegateInstalled { log.add("Connecting to the other device again") }
        activate()
    }

    /// Marks a recording as in progress (or not). Called by SessionRecorder on both devices.
    func markActive(_ folder: URL, _ isActive: Bool) {
        active.withLock { set in
            if isActive { set.insert(folder.lastPathComponent) } else { set.remove(folder.lastPathComponent) }
        }
    }

    private func isActive(_ name: String) -> Bool {
        active.withLock { $0.contains(name) }
    }

    /// Whether a recording folder is still being written on this device.
    func isRecording(_ folder: URL) -> Bool {
        isActive(folder.lastPathComponent)
    }

    // MARK: Watch: sending

    #if os(watchOS)
        /// Queues what the phone still lacks of `folder` and is not in flight, after canceling
        /// the recording's outstanding transfers if `requeue` and `shouldRequeue` say so. Runs
        /// on the send queue after any send asked for earlier, so two callers (the UI, an
        /// acknowledgment, a finished part, a retry, a background wake) never queue the same
        /// part twice.
        func send(folder: URL, requeue: Requeue = .none) {
            busy.withLock { $0 += 1 }
            sendQueue.async {
                defer { self.busy.withLock { $0 -= 1 } }
                self.sendNow(folder: folder, requeue: requeue)
            }
        }

        private func sendNow(folder: URL, requeue: Requeue) {
            let session = WCSession.default
            let sessionId = folder.lastPathComponent
            guard !isActive(sessionId) else { return }
            guard FileManager.default.fileExists(atPath: folder.path) else { return }
            // Nothing of a recording goes before its retry is due (`Retry`), unless the user
            // asked; then the backoff ends here.
            let mayGo = updateRetries { all in
                guard all[sessionId]?.allowsSend(now: Date(), userAsked: requeue == .all) ?? true else { return false }
                if requeue == .all { all[sessionId]?.at = nil }
                return true
            }
            guard mayGo else { return }
            guard session.activationState == .activated else {
                log.add("Not sent: the connection to iPhone is not active yet", sessionId: sessionId)
                ensureActivated()
                scheduleRefresh(hasPending: true)
                return
            }
            guard let local = Self.recordingFiles(in: folder), !local.isEmpty else {
                log.add("Not sent: no readable recording files in the folder", sessionId: sessionId)
                return
            }
            guard phoneReads(folder: folder) else {
                let phone = Self.phoneRawVersions(fromContext: session.receivedApplicationContext)
                let data = try? Data(contentsOf: folder.appendingPathComponent(RawFormat.metaFileName))
                if let version = data.flatMap(Self.metaVersion) {
                    log.add(
                        "Not sent: the iPhone app reads raw versions \(phone.sorted()), not \(version)",
                        sessionId: sessionId)
                } else {
                    log.add("Not sent: meta.json is missing or unreadable", sessionId: sessionId)
                }
                return
            }

            let now = Date()
            var outstanding = session.outstandingFileTransfers
                .filter { $0.file.metadata?[Key.sessionId] as? String == sessionId }
            let moved = observe(sessionId: sessionId, transfers: outstanding, now: now)
            if !outstanding.isEmpty {
                // A transfer without a time (an earlier build's) makes the oldest unknown.
                let times = outstanding.map { Self.queuedAt(metadata: $0.file.metadata) }
                let oldest = times.contains { $0 == nil } ? nil : times.compactMap { $0 }.min()
                if Self.shouldRequeue(
                    oldestQueuedAt: oldest, anyProgress: moved.anyProgress, progressSince: moved.since, now: now,
                    requeue: requeue)
                {
                    for transfer in outstanding { transfer.cancel() }
                    // Canceled: not waited for.
                    let ids = outstanding.compactMap { Self.transferID(metadata: $0.file.metadata) }
                    submitted.withLock { all in for id in ids { all[sessionId]?.finished(id: id) } }
                    let age = oldest.map { "\(Int(now.timeIntervalSince($0) / 60)) min" } ?? "since an earlier build"
                    log.add(
                        "Canceled \(outstanding.count) transfers that had not moved (queued \(age)) to send again",
                        sessionId: sessionId)
                    outstanding = []
                    updateProgress { $0[sessionId] = nil }
                } else if requeue != .none {
                    let lead = outstanding.max { $0.progress.fractionCompleted < $1.progress.fractionCompleted }
                    log.add(
                        "Still sending \(outstanding.count) transfers"
                            + (lead.map { " (\(Self.describe($0)) at \(Int($0.progress.fractionCompleted * 100))%)" }
                                ?? ""),
                        sessionId: sessionId)
                }
            }

            // Slices no transfer uses (lost when the watch restarted, or canceled above).
            let inUse = Set(outstanding.map { $0.file.fileURL.lastPathComponent })
            for stale in TransferParts.staleSlices(in: folder, inUse: inUse) {
                try? FileManager.default.removeItem(at: stale)
            }

            let outstandingIDs = Set(outstanding.compactMap { Self.transferID(metadata: $0.file.metadata) })
            let awaitingCallback = submitted.withLock {
                $0[sessionId, default: Submitted()].inFlight(outstanding: outstandingIDs, now: now)
            }
            // Again, after the snapshots: a failure handled since the first check set its retry
            // before leaving `submitted`, so either its part is counted in flight above or the
            // retry is seen here.
            let stillMayGo = retries.withLock {
                $0[sessionId]?.allowsSend(now: Date(), userAsked: requeue == .all) ?? true
            }
            guard stillMayGo else { return }
            // While the fast path sends, it chooses what goes; transfers already queued carry on.
            if fastPathOwnsSending(now: now) {
                scheduleRefresh(hasPending: true)
                fastPathNext()
                return
            }
            let inFlight = Set(outstanding.compactMap(Self.unitKey)).union(awaitingCallback)
                .union(fastPathClaim(sessionId: sessionId, now: now))
            let holds = phoneHolds.withLock { $0[sessionId] }
            let recent = handedOver.withLock { all -> Set<UnitKey> in
                let kept = (all[sessionId] ?? [:]).filter { abs(now.timeIntervalSince($0.value)) < Self.handoverGrace }
                all[sessionId] = kept.isEmpty ? nil : kept
                return Set(kept.keys)
            }
            let window = TransferPolicy.window(freeSpace: Self.freeSpace(at: folder))
            let units = Self.units(
                local: local, holds: holds, inFlight: inFlight, handedOver: recent, window: window)
            defer { scheduleRefresh(hasPending: true) }
            var queued: [String] = []
            for unit in units {
                let url: URL
                var metadata: [String: Any] = [
                    Key.sessionId: sessionId, Key.file: unit.file, Key.queuedAt: now.timeIntervalSince1970,
                ]
                if unit.file == RawFormat.metaFileName { metadata[Key.expectedFiles] = local }
                if let part = unit.part {
                    do {
                        url = try TransferParts.slice(part, in: folder)
                    } catch {
                        log.add("Could not prepare \(unit.file) part \(part.index + 1): \(error)", sessionId: sessionId)
                        continue
                    }
                    metadata.merge(TransferParts.metadata(for: part)) { $1 }
                } else {
                    url = folder.appendingPathComponent(unit.file)
                }
                if let id = Self.transferID(metadata: metadata) {
                    submitted.withLock { $0[sessionId, default: Submitted()].add(id: id, key: unit.key) }
                }
                session.transferFile(url, metadata: metadata)
                queued.append(unit.part.map { "\(unit.file) part \($0.index + 1)/\($0.count)" } ?? unit.file)
            }
            if !queued.isEmpty {
                let summary =
                    queued.count > 8
                    ? "\(queued.prefix(8).joined(separator: ", ")) and \(queued.count - 8) more"
                    : queued.joined(separator: ", ")
                log.add("Queued \(summary)", sessionId: sessionId)
            }
        }

        /// The free space on the volume holding `url`, for the window of parts.
        private static func freeSpace(at url: URL) -> Int64? {
            ((try? FileManager.default.attributesOfFileSystem(forPath: url.path))?[.systemFreeSize] as? NSNumber)?
                .int64Value
        }

        /// Notes how a recording's outstanding transfers have moved (`ProgressTracker`).
        private func observe(
            sessionId: String, transfers: [WCSessionFileTransfer], now: Date
        ) -> (anyProgress: Bool, since: Date?) {
            let samples = transfers.map { (key: Self.progressKey($0), fraction: $0.progress.fractionCompleted) }
            return updateProgress { $0[sessionId, default: ProgressTracker()].observe(samples, now: now) }
        }

        private static func progressKey(_ transfer: WCSessionFileTransfer) -> String {
            let metadata = transfer.file.metadata
            let file = metadata?[Key.file] as? String ?? transfer.file.fileURL.lastPathComponent
            let part = (try? TransferParts.part(file: file, metadata: metadata))?.index ?? -1
            return "\(file)#\(part)#\(metadata?[Key.queuedAt] as? Double ?? 0)"
        }

        private static func unitKey(_ transfer: WCSessionFileTransfer) -> UnitKey? {
            guard let file = transfer.file.metadata?[Key.file] as? String else { return nil }
            return (try? TransferParts.part(file: file, metadata: transfer.file.metadata)).map(UnitKey.init)
                ?? .whole(file)
        }

        private static func describe(_ transfer: WCSessionFileTransfer) -> String {
            let metadata = transfer.file.metadata
            let file = metadata?[Key.file] as? String ?? transfer.file.fileURL.lastPathComponent
            guard let part = try? TransferParts.part(file: file, metadata: metadata) else { return file }
            return "\(file) part \(part.index + 1)/\(part.count)"
        }

        /// The transfers of one recording still queued or in progress.
        func outstanding(sessionId: String) -> [Outstanding] {
            let transfers = WCSession.default.outstandingFileTransfers
                .filter { $0.file.metadata?[Key.sessionId] as? String == sessionId }
            _ = observe(sessionId: sessionId, transfers: transfers, now: Date())
            return transfers.map { transfer in
                let file = transfer.file.metadata?[Key.file] as? String ?? transfer.file.fileURL.lastPathComponent
                let part = try? TransferParts.part(file: file, metadata: transfer.file.metadata)
                return Outstanding(
                    file: file, part: part?.index, parts: part?.count,
                    queuedAt: Self.queuedAt(metadata: transfer.file.metadata),
                    fractionCompleted: transfer.progress.fractionCompleted,
                    isTransferring: transfer.isTransferring)
            }
            .sorted { ($0.file, $0.part ?? -1) < ($1.file, $1.part ?? -1) }
        }

        /// What the phone last said it holds of a recording.
        func phoneFiles(sessionId: String) -> PhoneHolds? {
            phoneHolds.withLock { $0[sessionId] }
        }

        /// The background refresh asked for this launch, if still to come, for the diagnostics.
        func nextBackgroundWake() -> Date? {
            scheduledRefresh.withLock { $0 }.flatMap { $0 > Date() ? $0 : nil }
        }

        /// A recording's failed rounds in a row and pending retry, for the diagnostics.
        func retry(sessionId: String) -> Retry? {
            retries.withLock { $0[sessionId] }
        }

        /// Whether the paired phone's app reads this recording's raw format version. If not
        /// (or the version cannot be read), the recording stays on the watch, which asks for
        /// the phone app to be updated.
        func phoneReads(folder: URL) -> Bool {
            let phone = Self.phoneRawVersions(fromContext: WCSession.default.receivedApplicationContext)
            return Self.mayDeliver(folder: folder, toPhoneReading: phone)
        }

        /// Sends every finished recording still on the watch, including ones interrupted
        /// in an earlier launch (they have no `endedAt`, which readers handle).
        func sendAllPending(requeue: Requeue = .none) {
            // What the phone held of recordings no longer on the watch.
            let gone = phoneHolds.withLock { Array($0.keys) }.filter {
                !FileManager.default.fileExists(atPath: RecordingStore.root.appendingPathComponent($0).path)
            }
            for sessionId in gone { setPhoneHolds(nil, sessionId: sessionId) }
            updateProgress { all in
                all = all.filter {
                    FileManager.default.fileExists(atPath: RecordingStore.root.appendingPathComponent($0.key).path)
                }
            }
            for entry in RecordingStore.list() {
                send(folder: entry.folder, requeue: requeue)
            }
        }

        // MARK: Watch: the fast path

        /// Whether the fast path chooses what is sent now (`MessageTransfer.mayUse`): then a
        /// send queues no new file transfers.
        private func fastPathOwnsSending(now: Date) -> Bool {
            let session = WCSession.default
            let state = fastPath.withLock { $0 }
            return MessageTransfer.mayUse(
                foreground: state.foreground, activated: session.activationState == .activated,
                reachable: session.isReachable,
                phoneTakesMessages: Self.phoneTakesMessages(fromContext: session.receivedApplicationContext),
                disabled: state.disabled != nil, pausedUntil: state.pausedUntil, now: now)
        }

        /// The unit of `sessionId` on its way by message, while it counts as in flight, so a
        /// send after the fast path stopped does not queue it as a file too.
        private func fastPathClaim(sessionId: String, now: Date) -> Set<UnitKey> {
            fastPath.withLock { state in
                guard let run = state.run, run.sessionId == sessionId, run.isLive(now: now) else { return [] }
                return [run.unit.key]
            }
        }

        /// The app came on screen (or the wrist was lowered: still the frontmost app) or left
        /// it. Off screen, sending goes back to files.
        func setForeground(_ foreground: Bool) {
            let changed = fastPath.withLock { state -> Bool in
                defer { state.foreground = foreground }
                return state.foreground != foreground
            }
            guard changed else { return }
            sendQueue.async {
                if foreground {
                    self.fastPathNext()
                } else {
                    self.fastPathYield("the watch app is in the background")
                }
            }
        }

        /// Called by WatchConnectivity when the phone becomes reachable or stops being so.
        nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
            let reachable = session.isReachable
            #if MADEGOOD_VOYAGES
                // The route the iPhone follows (#381) and the voyage it records (#126) may have
                // changed or ended out of reach.
                if reachable { Self.requestGlances() }
            #endif
            sendQueue.async {
                if reachable {
                    self.fastPathNext()
                } else {
                    self.fastPathYield("the iPhone is not reachable")
                }
            }
        }

        /// The fast path cannot run now: files take over (a unit on its way stops at its next
        /// reply). On the send queue.
        private func fastPathYield(_ reason: String) {
            let wasInUse = fastPath.withLock { state -> Bool in
                defer { state.inUse = false }
                return state.inUse
            }
            if wasInUse { log.add("Sending as files: \(reason)") }
            sendAllPending()
        }

        /// Starts sending the next unit by message if the fast path may run and nothing is
        /// on its way already: the oldest waiting recording first, its units in
        /// `MessageTransfer.order`. On the send queue.
        private func fastPathNext() {
            let now = Date()
            guard fastPathOwnsSending(now: now) else { return }
            if let run = fastPath.withLock({ $0.run }), run.isLive(now: now) { return }
            for entry in RecordingStore.list().reversed() {
                let folder = entry.folder
                let sessionId = folder.lastPathComponent
                guard !isActive(sessionId), phoneReads(folder: folder),
                    let local = Self.recordingFiles(in: folder), !local.isEmpty
                else { continue }
                for unit in fastPathCandidates(sessionId: sessionId, local: local, now: now) {
                    let data: Data
                    do {
                        data = try MessageTransfer.read(unit, in: folder)
                    } catch {
                        log.add(
                            "Could not read \(Self.describe(unit)) to send by message: \(error)", sessionId: sessionId)
                        continue
                    }
                    let (generation, announce) = fastPath.withLock { state -> (Int, Bool) in
                        state.generation += 1
                        state.run = FastRun(
                            generation: state.generation, sessionId: sessionId, unit: unit, data: data,
                            crc: MessageTransfer.crc32(data), startedAt: now, lastActivity: now)
                        defer { state.inUse = true }
                        return (state.generation, !state.inUse)
                    }
                    if announce { log.add("Sending by message while the iPhone is reachable", sessionId: sessionId) }
                    fastPathSendChunk(generation: generation)
                    return
                }
            }
            fastPath.withLock { $0.run = nil }
        }

        /// What of a recording may go by message now: what `units` plans with nothing left
        /// out by the window, leaving out file transfers that are moving (or whose callback
        /// is not handled yet), in `MessageTransfer.order`.
        private func fastPathCandidates(sessionId: String, local: [String: Int64], now: Date) -> [Unit] {
            let outstanding = WCSession.default.outstandingFileTransfers
                .filter { $0.file.metadata?[Key.sessionId] as? String == sessionId }
            let moving = outstanding.filter { $0.isTransferring || $0.progress.fractionCompleted > 0 }
            let notStarted = outstanding.filter { !$0.isTransferring && $0.progress.fractionCompleted == 0 }
            let queued = Set(notStarted.compactMap(Self.unitKey))
            let outstandingIDs = Set(outstanding.compactMap { Self.transferID(metadata: $0.file.metadata) })
            // Every transfer this process queued whose callback is not handled: those still
            // queued are offered (the last queued first), the rest count in flight.
            let awaiting = submitted.withLock {
                $0[sessionId, default: Submitted()].inFlight(outstanding: outstandingIDs, now: now)
            }
            let inFlight = Set(moving.compactMap(Self.unitKey)).union(awaiting.subtracting(queued))
            let holds = phoneHolds.withLock { $0[sessionId] }
            let recent = handedOver.withLock { all in
                Set((all[sessionId] ?? [:]).filter { abs(now.timeIntervalSince($0.value)) < Self.handoverGrace }.keys)
            }
            let units = Self.units(
                local: local, holds: holds, inFlight: inFlight, handedOver: recent, window: Int.max / 2)
            return MessageTransfer.order(units, queuedAsFiles: queued)
        }

        /// Sends the run's next chunk. On the send queue.
        private func fastPathSendChunk(generation: Int) {
            let now = Date()
            guard let run = fastPath.withLock({ $0.run }), run.generation == generation else { return }
            let folder = RecordingStore.root.appendingPathComponent(run.sessionId, isDirectory: true)
            guard FileManager.default.fileExists(atPath: folder.path), !isActive(run.sessionId) else {
                // Delivered (and removed) meanwhile.
                fastPath.withLock { if $0.run?.generation == generation { $0.run = nil } }
                fastPathNext()
                return
            }
            guard fastPathOwnsSending(now: now) else {
                fastPathStop(generation: generation, reason: fastPathStatus().detail, failed: false)
                return
            }
            let size = fastPath.withLock { $0.chunkSize }
            let end = min(run.offset + Int64(size), run.unit.length)
            let chunk = MessageTransfer.Chunk(
                sessionId: run.sessionId, file: run.unit.file, part: run.unit.part, length: run.unit.length,
                crc: run.crc, offset: run.offset, data: run.data.subdata(in: Int(run.offset)..<Int(end)),
                expectedFiles: run.unit.file == RawFormat.metaFileName ? Self.recordingFiles(in: folder) : nil)
            fastPath.withLock { state in
                state.run?.lastActivity = now
                state.run?.messages += 1
            }
            WCSession.default.sendMessageData(
                MessageTransfer.encode(chunk),
                replyHandler: { reply in
                    self.sendQueue.async { self.fastPathReplied(generation: generation, reply: reply) }
                },
                errorHandler: { error in
                    self.sendQueue.async { self.fastPathFailed(generation: generation, error: error, chunkSize: size) }
                })
            // WatchConnectivity answers every message with a reply or an error; should neither
            // come, files take over once the claim has lapsed.
            sendQueue.asyncAfter(deadline: .now() + MessageTransfer.claimGrace) {
                guard let run = self.fastPath.withLock({ $0.run }), run.generation == generation,
                    !run.isLive(now: Date())
                else { return }
                self.fastPathStop(
                    generation: generation,
                    reason: "no answer from the iPhone in \(Self.describe(MessageTransfer.claimGrace))", failed: true)
            }
        }

        private func fastPathReplied(generation: Int, reply data: Data) {
            guard var run = fastPath.withLock({ $0.run }), run.generation == generation else { return }
            guard let reply = MessageTransfer.decodeReply(data) else {
                fastPathStop(generation: generation, reason: "the iPhone's reply was unreadable", failed: true)
                return
            }
            let step = MessageTransfer.step(
                after: reply, sentFrom: run.offset, length: run.unit.length, stalls: &run.stalls)
            switch step {
            case .send(let from):
                let stalls = run.stalls
                fastPath.withLock { state in
                    state.run?.offset = from
                    state.run?.stalls = stalls
                    state.run?.lastActivity = Date()
                }
                fastPathSendChunk(generation: generation)
            case .delivered:
                fastPathDelivered(run)
            case .failed(let why):
                fastPathStop(generation: generation, reason: why, failed: true)
            }
        }

        private func fastPathFailed(generation: Int, error: any Error, chunkSize: Int) {
            guard let run = fastPath.withLock({ $0.run }), run.generation == generation else { return }
            let nsError = error as NSError
            switch MessageTransfer.classify(nsError) {
            case .tooLarge:
                if let smaller = MessageTransfer.smallerChunk(after: chunkSize) {
                    let size = fastPath.withLock { state in
                        state.chunkSize = min(state.chunkSize, smaller)
                        state.run?.lastActivity = Date()
                        return state.chunkSize
                    }
                    log.add(
                        "A message of \(chunkSize >> 10) KB was too large; trying \(size >> 10) KB",
                        sessionId: run.sessionId)
                    fastPathSendChunk(generation: generation)
                } else {
                    let reason = "messages are too large even at \(chunkSize >> 10) KB"
                    fastPath.withLock { $0.disabled = reason }
                    fastPathStop(generation: generation, reason: reason, failed: false)
                }
            case .unreachable:
                fastPathStop(generation: generation, reason: "the iPhone is not reachable", failed: false)
            case .other:
                fastPathStop(
                    generation: generation,
                    reason: "\(error.localizedDescription) (\(nsError.domain) \(nsError.code))", failed: true)
            }
        }

        /// The phone stored the unit: it counts as handed over, like a file transfer that
        /// finished, until the phone's acknowledgment says what it holds. A file transfer of
        /// the same unit that has not started has nothing left to do and is canceled; one
        /// that has started is left alone.
        private func fastPathDelivered(_ run: FastRun) {
            let now = Date()
            let sessionId = run.sessionId
            let key = run.unit.key
            handedOver.withLock { $0[sessionId, default: [:]][key] = now }
            updateRetries { $0[sessionId]?.succeeded(now: now) }
            for transfer in WCSession.default.outstandingFileTransfers
            where transfer.file.metadata?[Key.sessionId] as? String == sessionId && Self.unitKey(transfer) == key
                && !transfer.isTransferring && transfer.progress.fractionCompleted == 0
            {
                transfer.cancel()
                if let id = Self.transferID(metadata: transfer.file.metadata) {
                    submitted.withLock { $0[sessionId]?.finished(id: id) }
                }
            }
            let seconds = max(0, now.timeIntervalSince(run.startedAt))
            log.add(
                "Sent \(Self.describe(run.unit)) by message: \(run.unit.length) B in \(run.messages) "
                    + "message\(run.messages == 1 ? "" : "s"), \(String(format: "%.1f", seconds)) s",
                sessionId: sessionId)
            fastPath.withLock { state in
                if state.run?.generation == run.generation { state.run = nil }
                state.failures = 0
            }
            fastPathNext()
        }

        /// Ends the run: the unit, and what else waits, go as files unless the fast path can
        /// run again. A failure pauses the fast path (`TransferPolicy.retryDelay`), so a
        /// phone that keeps failing does not keep the watch busy while the app is open.
        private func fastPathStop(generation: Int, reason: String, failed: Bool) {
            let now = Date()
            let stopped = fastPath.withLock { state -> (run: FastRun, pause: TimeInterval?)? in
                guard let run = state.run, run.generation == generation else { return nil }
                state.run = nil
                state.inUse = false
                guard failed else { return (run, nil) }
                state.failures += 1
                let pause = TransferPolicy.retryDelay(afterFailures: state.failures)
                state.pausedUntil = now.addingTimeInterval(pause)
                return (run, pause)
            }
            guard let stopped else { return }
            let pause = stopped.pause.map { "; trying messages again in \(Self.describe($0))" } ?? ""
            log.add(
                "Stopped sending \(Self.describe(stopped.run.unit)) by message at \(stopped.run.offset) of "
                    + "\(stopped.run.unit.length) B: \(reason); sending as files\(pause)",
                sessionId: stopped.run.sessionId)
            if let wait = stopped.pause {
                sendQueue.asyncAfter(deadline: .now() + wait) { self.fastPathNext() }
            }
            sendAllPending()
        }

        /// What the diagnostics show: whether sending goes by message, and why not.
        func fastPathStatus() -> FastPathStatus {
            let now = Date()
            let session = WCSession.default
            let state = fastPath.withLock { $0 }
            let owns = fastPathOwnsSending(now: now)
            let detail: String
            if let disabled = state.disabled {
                detail = "Off: \(disabled)"
            } else if !state.foreground {
                detail = "The watch app is in the background"
            } else if session.activationState != .activated {
                detail = "Not connected"
            } else if !session.isReachable {
                detail = "The iPhone is not reachable"
            } else if !Self.phoneTakesMessages(fromContext: session.receivedApplicationContext) {
                detail = "The iPhone app does not take recordings by message; update it"
            } else if let until = state.pausedUntil, until > now {
                detail = "Paused after a failure until \(until.formatted(date: .omitted, time: .standard))"
            } else if let run = state.run, run.isLive(now: now) {
                let percent = run.unit.length > 0 ? Int(run.offset * 100 / run.unit.length) : 0
                detail = "Sending \(Self.describe(run.unit)) (\(percent)%)"
            } else {
                detail = "Nothing waiting to go by message"
            }
            return FastPathStatus(byMessage: owns, detail: detail, chunkSize: state.chunkSize)
        }

        private static func describe(_ unit: Unit) -> String {
            unit.part.map { "\(unit.file) part \($0.index + 1)/\($0.count)" } ?? unit.file
        }

        // MARK: Watch: retries and background

        /// After a failed transfer, sends the recording again once `TransferPolicy.retryDelay`
        /// has passed. One retry is pending per recording, so parts failing together count
        /// as one failure. Returns the wait, or nil if a retry was already pending.
        private func scheduleRetry(sessionId: String, folder: URL) -> TimeInterval? {
            let now = Date()
            let due = updateRetries { $0[sessionId, default: Retry()].failed(now: now) }
            guard let due else { return nil }
            armRetry(sessionId: sessionId, due: due)
            scheduleRefresh(hasPending: true)
            return due.timeIntervalSince(now)
        }

        /// Sends the recording again when its retry is due. On the wall clock, so time asleep
        /// counts. Fires late if the app is suspended; the background refresh asked for wakes
        /// it, and its send (allowed once the retry is due) covers it.
        private func armRetry(sessionId: String, due: Date) {
            let folder = RecordingStore.root.appendingPathComponent(sessionId, isDirectory: true)
            DispatchQueue.global(qos: .utility).asyncAfter(wallDeadline: .now() + max(0, due.timeIntervalSinceNow)) {
                self.updateRetries { $0[sessionId]?.fired(due) }
                guard FileManager.default.fileExists(atPath: folder.path) else { return }
                self.log.add("Sending again after the failure", sessionId: sessionId)
                self.send(folder: folder)
            }
        }

        /// After a relaunch: arms the retries still to come (kept from the earlier launch) and
        /// drops those of recordings no longer on the watch.
        private func resumeRetries() {
            let first = retriesResumed.withLock { resumed in
                defer { resumed = true }
                return !resumed
            }
            guard first else { return }
            let now = Date()
            let pending = updateRetries { all -> [(String, Date)] in
                all = all.filter {
                    FileManager.default.fileExists(atPath: RecordingStore.root.appendingPathComponent($0.key).path)
                }
                return all.compactMap { id, retry in retry.at.flatMap { $0 > now ? (id, $0) : nil } }
            }
            for (sessionId, due) in pending { armRetry(sessionId: sessionId, due: due) }
        }

        /// Keeps a background app refresh asked for while recordings wait
        /// (`TransferPolicy.nextRefresh`), so a suspended app wakes to send even when no
        /// acknowledgment wakes it.
        private func scheduleRefresh(hasPending: Bool) {
            let now = Date()
            let retryAt = retries.withLock { $0.values.compactMap(\.at).filter { $0 > now }.min() }
            guard let wanted = TransferPolicy.nextRefresh(now: now, hasPending: hasPending, retryAt: retryAt) else {
                return
            }
            let asks = scheduledRefresh.withLock { scheduled in
                guard TransferPolicy.shouldSchedule(wanted: wanted, scheduled: scheduled, now: now) else {
                    return false
                }
                scheduled = wanted
                return true
            }
            guard asks else { return }
            requestRefresh(at: wanted, attempt: 1)
            log.add("Asked to wake in the background in \(Self.describe(wanted.timeIntervalSince(now)))")
        }

        /// Asks watchOS for the refresh at `wanted`. A failed request is made again right away,
        /// up to `TransferPolicy.refreshRequestAttempts` times, while the process still runs;
        /// after that, the next send, WatchConnectivity wake, or the app moving to the
        /// background or foreground asks again (and a timer, if the process keeps running).
        private func requestRefresh(at wanted: Date, attempt: Int) {
            busy.withLock { $0 += 1 }
            DispatchQueue.main.async {
                defer { self.busy.withLock { $0 -= 1 } }
                MainActor.assumeIsolated {
                    WKApplication.shared().scheduleBackgroundRefresh(
                        withPreferredDate: wanted, userInfo: TransferPolicy.refreshIdentifier as NSString
                    ) { error in
                        guard let error else { return }
                        let again = self.scheduledRefresh.withLock { current -> Bool in
                            let again = TransferPolicy.retriesRefreshRequest(
                                afterAttempt: attempt, failed: wanted, current: current)
                            if !again {
                                current = TransferPolicy.scheduledAfterFailure(current: current, failed: wanted)
                            }
                            return again
                        }
                        self.log.add(
                            "Could not ask to wake in the background (attempt \(attempt)): "
                                + "\(error.localizedDescription)" + (again ? "; asking again" : ""))
                        if again {
                            self.requestRefresh(at: wanted, attempt: attempt + 1)
                        } else {
                            DispatchQueue.global(qos: .utility).asyncAfter(
                                wallDeadline: .now() + TransferPolicy.refreshRequestRetry
                            ) { self.scheduleRefreshIfPending() }
                        }
                    }
                }
            }
        }

        /// Asks for a background refresh if a finished recording waits that can go (one the
        /// phone cannot read asks for none). Also called when the app moves to the background.
        func scheduleRefreshIfPending() {
            let pending = RecordingStore.list().contains {
                !isActive($0.folder.lastPathComponent) && phoneReads(folder: $0.folder)
            }
            scheduleRefresh(hasPending: pending)
        }

        /// A WatchConnectivity background task: the phone's acknowledgments woke the app.
        /// Returns once the session is active, has delivered everything, and what it delivered
        /// has been handled, including the sends that topped up the window
        /// (`TransferPolicy.backgroundWorkDone`), or when the task's time runs out.
        func finishBackgroundDelivery() async {
            ensureActivated()
            // Each wake makes sure a refresh is asked for (one that failed, or was lost).
            scheduleRefreshIfPending()
            let done = await waitUntil(limit: TransferPolicy.backgroundTaskLimit) { [self] in
                let session = WCSession.default
                return TransferPolicy.backgroundWorkDone(
                    activated: session.activationState == .activated, hasContentPending: session.hasContentPending,
                    busy: busy.withLock { $0 })
            }
            if !done { log.add("A background wake ended before everything it delivered was handled") }
        }

        /// A background app refresh: sends what waits (restarting transfers stuck for
        /// `stuckAfter`). Each send asks for the next refresh while its recording can still go,
        /// so a recording the phone cannot read does not keep waking the app.
        func resumeFromRefresh() async {
            scheduledRefresh.withLock { $0 = nil }
            ensureActivated()
            _ = await waitUntil(limit: 10) { WCSession.default.activationState == .activated }
            let waiting = RecordingStore.list().filter { !isActive($0.folder.lastPathComponent) }.count
            if waiting > 0 {
                log.add("Woke in the background with \(waiting) recording\(waiting == 1 ? "" : "s") to send")
            }
            sendAllPending(requeue: .stuck)
            await finishBackgroundDelivery()
        }

        /// Waits until `condition` holds, up to `limit` or the task's cancellation; returns
        /// whether it held.
        private func waitUntil(limit: TimeInterval, _ condition: () -> Bool) async -> Bool {
            let deadline = Date().addingTimeInterval(limit)
            while !condition() {
                guard !Task.isCancelled, Date() < deadline else { return false }
                try? await Task.sleep(for: .milliseconds(100))
            }
            return true
        }

        nonisolated func session(
            _ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: (any Error)?
        ) {
            whileBusy { finished(fileTransfer, error: error) }
        }

        private func finished(_ fileTransfer: WCSessionFileTransfer, error: (any Error)?) {
            // Delivery is not storage: only the phone's acknowledgment allows deleting.
            let sessionId = fileTransfer.file.metadata?[Key.sessionId] as? String
            // Last, once the retry or handover below is recorded (`Submitted`).
            defer {
                if let sessionId, let id = Self.transferID(metadata: fileTransfer.file.metadata) {
                    submitted.withLock { $0[sessionId]?.finished(id: id) }
                }
            }
            let name = Self.describe(fileTransfer)
            let file = fileTransfer.file.metadata?[Key.file] as? String ?? fileTransfer.file.fileURL.lastPathComponent
            let part = try? TransferParts.part(file: file, metadata: fileTransfer.file.metadata)
            let isPart = part != nil
            // Done either way: a part's slice is written again if it has to go again.
            if isPart { TransferParts.removeSlice(at: fileTransfer.file.fileURL) }
            let folder = sessionId.map { RecordingStore.root.appendingPathComponent($0, isDirectory: true) }
            let exists = folder.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
            if let error {
                let nsError = error as NSError
                var line = "Sending \(name) failed: \(error.localizedDescription) (\(nsError.domain) \(nsError.code))"
                // Not at once: it could fail again at once. Canceled ones were sent again.
                if !Self.isCancellation(nsError), let sessionId, let folder, exists,
                    let delay = scheduleRetry(sessionId: sessionId, folder: folder)
                {
                    line += "; sending again in \(Self.describe(delay))"
                }
                log.add(line, sessionId: sessionId)
                return
            }
            guard let sessionId else { return }
            let now = Date()
            updateProgress { $0[sessionId, default: ProgressTracker()].finished(at: now) }
            updateRetries { $0[sessionId]?.succeeded(now: now) }
            // Not sent again while its acknowledgment is on the way (`handoverGrace`).
            if let part { handedOver.withLock { $0[sessionId, default: [:]][UnitKey(part)] = now } }
            // Keeps the window of parts full (`TransferPolicy.window`).
            if isPart, exists, let folder { send(folder: folder) }
            if !isPart {
                // Not for every part: the phone's acknowledgments show those.
                log.add("Handed \(name) to iPhone; waiting for it to confirm", sessionId: sessionId)
            }
        }

        nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any]) {
            whileBusy { receivedAcknowledgement(userInfo) }
        }

        private func receivedAcknowledgement(_ userInfo: [String: Any]) {
            guard userInfo[Key.stored] as? Bool == true,
                let sessionId = userInfo[Key.sessionId] as? String,
                UUID(uuidString: sessionId) != nil
            else { return }
            guard let phone = Self.phoneFiles(fromAcknowledgement: userInfo) else {
                log.add(
                    "iPhone confirmed a file without listing its files (older iPhone build); ignored",
                    sessionId: sessionId)
                return
            }
            let parts = Self.phoneParts(fromAcknowledgement: userInfo)
            setPhoneHolds(PhoneHolds(files: phone, parts: parts), sessionId: sessionId)
            log.add(
                "iPhone holds \(TransferLog.describe(phone))\(TransferLog.describe(parts: parts))", sessionId: sessionId
            )
            // The link works (unless a retry is pending: this may be for a part queued before
            // the failure); a retry after this starts from the shortest wait.
            updateRetries { $0[sessionId]?.succeeded(now: Date()) }
            let isMeta = userInfo[Key.file] as? String == RawFormat.metaFileName
            // Why the watch keeps it, only once meta.json (sent last) is in, not for every part.
            let delivered = deleteIfDelivered(
                sessionId: sessionId, phone: phone, phoneReads: Self.phoneRawVersions(fromAcknowledgement: userInfo),
                logsWhyKept: isMeta)
            // Sends what the phone lacks and is not in flight: the next parts of the window
            // (this is what keeps a suspended watch app sending, since acknowledgments wake
            // it and finished transfers do not), or, once meta.json is in, what the phone lost
            // or never got.
            if !delivered {
                let folder = RecordingStore.root.appendingPathComponent(sessionId, isDirectory: true)
                if FileManager.default.fileExists(atPath: folder.path) { send(folder: folder) }
            }
        }

        /// Deletes the recording if `phone`, the phone's latest list for it, holds all of it
        /// and the phone build that sent that list (`phoneReads`) reads its version. The build
        /// is the one that confirmed, not the cached application context: a phone rolled back
        /// to an older build can finish joining a newer recording and list it whole.
        /// Returns whether it is gone.
        @discardableResult
        private func deleteIfDelivered(
            sessionId: String, phone: [String: Int64], phoneReads: Set<Int>, logsWhyKept: Bool = true
        ) -> Bool {
            guard !isActive(sessionId) else { return false }
            let folder = RecordingStore.root.appendingPathComponent(sessionId, isDirectory: true)
            guard FileManager.default.fileExists(atPath: folder.path) else { return true }
            guard let local = Self.recordingFiles(in: folder) else {
                log.add("Kept on watch: could not list its files", sessionId: sessionId)
                return false
            }
            let gaps = Self.deliveryGaps(local: local, phone: phone)
            guard gaps.isEmpty else {
                if logsWhyKept { log.add("Kept on watch: \(gaps.joined(separator: "; "))", sessionId: sessionId) }
                return false
            }
            guard Self.mayDeliver(folder: folder, toPhoneReading: phoneReads) else {
                log.add(
                    "Kept on watch: the iPhone build that confirmed it reads raw \(phoneReads.sorted()) only",
                    sessionId: sessionId)
                return false
            }
            do {
                try FileManager.default.removeItem(at: folder)
            } catch {
                log.add("Could not remove the delivered recording: \(error.localizedDescription)", sessionId: sessionId)
                return false
            }
            log.add("Removed from watch: iPhone holds all \(local.count) files", sessionId: sessionId)
            setPhoneHolds(nil, sessionId: sessionId)
            updateProgress { $0[sessionId] = nil }
            handedOver.withLock { $0[sessionId] = nil }
            updateRetries { $0[sessionId] = nil }
            submitted.withLock { $0[sessionId] = nil }
            // Copies re-queued after a stall have nothing left to send.
            for transfer in WCSession.default.outstandingFileTransfers
            where transfer.file.metadata?[Key.sessionId] as? String == sessionId {
                transfer.cancel()
            }
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: Self.didDeliverRecording, object: nil)
            }
            return true
        }
    #endif

    // MARK: Phone: receiving

    #if os(iOS)
        /// Stores the file before returning (WatchConnectivity deletes it afterwards), then
        /// acknowledges it. Nothing is acknowledged unless it is safely on disk. Runs with
        /// background time (`BackgroundTime`): the phone may have been launched in the
        /// background to receive it. Storing the file is a move and always happens; joining a
        /// large file starts only while the time is held and stops if it runs out
        /// (`joinCompleteFiles`).
        nonisolated func session(_ session: WCSession, didReceive file: WCSessionFile) {
            BackgroundTime.run("Storing a recording from Apple Watch") { time in
                receive(file, session: session, time: time)
            }
        }

        private func receive(_ file: WCSessionFile, session: WCSession, time: BackgroundTime) {
            guard let sessionId = (file.metadata?[Key.sessionId] as? String)?.lowercased(),
                let name = file.metadata?[Key.file] as? String,
                UUID(uuidString: sessionId) != nil,
                RecordingStore.isRecordingFileName(name)
            else {
                log.add(
                    "Ignored a file without valid metadata (\(file.fileURL.lastPathComponent))",
                    sessionId: file.metadata?[Key.sessionId] as? String)
                return
            }
            let part: TransferParts.Part?
            do {
                part = try TransferParts.part(file: name, metadata: file.metadata)
            } catch {
                log.add("Ignored a part of \(name): \(error)", sessionId: sessionId)
                return
            }
            if name == RawFormat.metaFileName {
                // meta.json always comes whole: it decides whether the recording is readable.
                guard part == nil else {
                    log.add("Ignored meta.json sent in parts", sessionId: sessionId)
                    return
                }
                let data = (try? Data(contentsOf: file.fileURL)) ?? Data()
                if !Self.acknowledgesMeta(data) {
                    // A version this build cannot read: not stored, not acknowledged, so the
                    // watch keeps the recording until this app is updated.
                    let version = Self.metaVersion(data).map(String.init) ?? "unreadable"
                    log.add(
                        "Rejected meta.json (\(data.count) bytes): raw version \(version); this build reads "
                            + "\(RawFormat.readableVersions.sorted())",
                        sessionId: sessionId)
                    return
                }
            }
            let folder = RecordingStore.recordingsRoot.appendingPathComponent(sessionId, isDirectory: true)
            Self.storageLock.lock()
            defer { Self.storageLock.unlock() }
            store(
                file.fileURL, name: name, part: part, folder: folder, sessionId: sessionId, session: session,
                time: time, expectedFiles: file.metadata?[Key.expectedFiles] as? [String: Int64])
        }

        /// Stores a received file or part (`incoming`, which it moves away), then joins what is
        /// complete and acknowledges. Files and units assembled from messages both come here,
        /// so a unit is acknowledged only once it is stored like any received file.
        /// `afterStoring` runs once it is stored, before joining. Returns whether it was
        /// stored. The caller holds `storageLock`.
        @discardableResult
        private func store(
            _ incoming: URL, name: String, part: TransferParts.Part?, folder: URL, sessionId: String,
            session: WCSession, time: BackgroundTime, via: String? = nil, expectedFiles: [String: Int64]? = nil,
            afterStoring: () -> Void = {}
        ) -> Bool {
            let fm = FileManager.default
            let destination = folder.appendingPathComponent(name)
            let repeatedLegacyMeta = name == RawFormat.metaFileName && expectedFiles == nil
                && RecordingStore.transferManifest(in: folder)?.isEmpty == true
            // Stage next to the destination (same volume) so replacing is atomic and an old
            // copy survives if anything fails.
            var staged: URL?
            do {
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                if name == RawFormat.metaFileName {
                    try RecordingStore.saveTransferManifest(expectedFiles, metaSize: Self.storedSize(at: incoming), in: folder)
                }
                if let part {
                    let label = "\(name) part \(part.index + 1)/\(part.count)"
                    // Stored parts show in the confirmation below; only the unusual is logged.
                    switch try TransferParts.store(incoming, as: part, in: folder) {
                    case .stored: break
                    case .alreadyHad: log.add("Already had \(label); kept it", sessionId: sessionId)
                    case .replaced: log.add("Replaced \(label)", sessionId: sessionId)
                    }
                    // Any copy of it arriving by message (or this one, if already held) is not
                    // needed.
                    MessageTransfer.removeStaging(of: part, in: folder)
                } else {
                    let whole = folder.appendingPathComponent(
                        "\(RecordingStore.stagingPrefix)\(UUID().uuidString)-\(name)")
                    staged = whole
                    try fm.moveItem(at: incoming, to: whole)
                    try place(whole, at: destination, name: name, sessionId: sessionId)
                    TransferParts.removeParts(file: name, in: folder)
                    MessageTransfer.removeStaging(file: name, in: folder)
                }
            } catch {
                if let staged { try? fm.removeItem(at: staged) }
                let nsError = error as NSError
                log.add(
                    "Could not store \(name)\(via.map { " (\($0))" } ?? ""): \(error) (\(nsError.domain) \(nsError.code))",
                    sessionId: sessionId)
                return false
            }
            afterStoring()
            // Joins every file whose parts are all here: the one just completed, or one whose
            // join was cut short (the app stopped) and that no further part would trigger.
            let joined = joinCompleteFiles(in: folder, sessionId: sessionId) { time.hasTime }
            // A legacy sender retries when it receives an acknowledgment without meta.
            // A duplicate that changes nothing needs no wake-up.
            if !repeatedLegacyMeta || !joined.isEmpty {
                acknowledge(folder: folder, sessionId: sessionId, file: name, session: session, via: via)
            }
            return true
        }

        /// A chunk of a unit sent by message (`MessageTransfer`). It is written to the unit's
        /// staging file, and the reply says how much of the unit the phone holds. Once the unit
        /// is complete and its checksum matches, it is checked like a received file
        /// (`meta.json`'s version) and stored through `store`; the reply says `done` only
        /// after that, and the acknowledgment follows as for a file. Every path replies once.
        nonisolated func session(
            _ session: WCSession, didReceiveMessageData messageData: Data, replyHandler: @escaping (Data) -> Void
        ) {
            var replied = false
            receiveChunk(messageData, session: session) { reply in
                guard !replied else { return }
                replied = true
                replyHandler(MessageTransfer.encode(reply))
            }
            if !replied { replyHandler(MessageTransfer.encode(.init(have: 0, error: "not handled"))) }
        }

        private func receiveChunk(
            _ data: Data, session: WCSession, reply: (MessageTransfer.Reply) -> Void
        ) {
            let chunk: MessageTransfer.Chunk
            do {
                chunk = try MessageTransfer.decode(data)
            } catch {
                log.add("Ignored a message: \(error)")
                reply(.init(have: 0, error: "\(error)"))
                return
            }
            let sessionId = chunk.sessionId.lowercased()
            guard UUID(uuidString: sessionId) != nil, RecordingStore.isRecordingFileName(chunk.file) else {
                log.add("Ignored a message without valid metadata (\(chunk.file))", sessionId: chunk.sessionId)
                reply(.init(have: 0, error: "invalid metadata"))
                return
            }
            if chunk.file == RawFormat.metaFileName, chunk.part != nil {
                log.add("Ignored meta.json sent in parts", sessionId: sessionId)
                reply(.init(have: 0, error: "meta.json in parts"))
                return
            }
            let folder = RecordingStore.recordingsRoot.appendingPathComponent(sessionId, isDirectory: true)
            let label = chunk.part.map { "\(chunk.file) part \($0.index + 1)/\($0.count)" } ?? chunk.file
            Self.storageLock.lock()
            defer { Self.storageLock.unlock() }
            // Stored already (by a file, or a reply that was lost): nothing more to take. The
            // acknowledgment goes again: the watch asks again when the earlier one was lost
            // (the app quit before sending it), and only an acknowledgment lets it finish.
            if Self.holds(chunk, in: folder),
                chunk.file != RawFormat.metaFileName || RecordingStore.hasTransferManifest(chunk.expectedFiles, in: folder)
            {
                MessageTransfer.removeStaging(of: chunk, in: folder)
                if chunk.file != RawFormat.metaFileName || RecordingStore.transferManifest(in: folder)?.isEmpty != true {
                    acknowledge(folder: folder, sessionId: sessionId, file: chunk.file, session: session, via: "again")
                }
                reply(.init(have: chunk.length, done: true))
                return
            }
            let assembled: MessageTransfer.Assembled
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                assembled = try MessageTransfer.write(chunk, in: folder)
            } catch {
                log.add("Could not keep a message of \(label): \(error)", sessionId: sessionId)
                reply(.init(have: 0, error: "\(error)"))
                return
            }
            guard case .complete(let unit) = assembled else {
                if case .partial(let have) = assembled { reply(.init(have: have)) }
                return
            }
            if chunk.file == RawFormat.metaFileName {
                let data = (try? Data(contentsOf: unit)) ?? Data()
                guard Self.acknowledgesMeta(data) else {
                    try? FileManager.default.removeItem(at: unit)
                    let version = Self.metaVersion(data).map(String.init) ?? "unreadable"
                    log.add(
                        "Rejected meta.json (\(data.count) bytes) by message: raw version \(version); this build "
                            + "reads \(RawFormat.readableVersions.sorted())",
                        sessionId: sessionId)
                    reply(.init(have: 0, error: "raw version \(version) is not read by this build"))
                    return
                }
            }
            BackgroundTime.run("Storing a recording from Apple Watch") { time in
                let stored = store(
                    unit, name: chunk.file, part: chunk.part, folder: folder, sessionId: sessionId, session: session,
                    time: time, via: "by message", expectedFiles: chunk.expectedFiles
                ) { reply(.init(have: chunk.length, done: true)) }
                if !stored {
                    let have = TransferParts.size(of: unit) ?? 0
                    reply(.init(have: have, error: "could not store \(label)"))
                }
            }
        }

        /// Whether the phone already holds the unit a chunk belongs to: the part among the
        /// parts received, or the whole file in place at the right size.
        static func holds(_ chunk: MessageTransfer.Chunk, in folder: URL) -> Bool {
            let placed = TransferParts.size(of: folder.appendingPathComponent(chunk.file))
            guard let part = chunk.part else { return placed == chunk.length }
            if placed == part.total { return true }
            let received = TransferParts.receivedFolder(part, in: folder).appendingPathComponent(String(part.index))
            return TransferParts.size(of: received) == part.length
        }

        /// Joins every file of the recording in `folder` whose parts are all held, and puts it
        /// in place. Returns the files joined. The caller holds `storageLock`.
        ///
        /// A join starts only while `hasTime` (background time is held) and stops between
        /// parts when it no longer is: its staged copy is removed and its parts stay, to be
        /// joined at the next file, the next activation, or when the app comes to the
        /// foreground (`finishInterruptedJoins`). Placing a joined file is one rename, and
        /// the acknowledgment lists only what is in place, so running out of time never
        /// leaves a half-placed file or acknowledges one.
        @discardableResult
        func joinCompleteFiles(in folder: URL, sessionId: String, hasTime: () -> Bool) -> [String] {
            var done: [String] = []
            for ready in TransferParts.complete(in: folder) {
                guard hasTime() else {
                    log.add("Left \(ready.file) to join later: no background time", sessionId: sessionId)
                    continue
                }
                var joined: URL?
                do {
                    joined = try TransferParts.join(
                        ready, in: folder, stagingPrefix: RecordingStore.stagingPrefix, shouldContinue: hasTime)
                    if let joined {
                        try place(joined, at: folder.appendingPathComponent(ready.file), name: ready.file, sessionId: sessionId)
                        log.add("Joined \(ready.file) from \(ready.count) parts", sessionId: sessionId)
                        done.append(ready.file)
                    }
                } catch TransferParts.PartError.interrupted {
                    // The parts are fine; joined again later.
                    log.add("Stopped joining \(ready.file): background time ran out", sessionId: sessionId)
                    continue
                } catch {
                    if let joined { try? FileManager.default.removeItem(at: joined) }
                    log.add("Could not join \(ready.file); its parts go again: \(error)", sessionId: sessionId)
                }
                // Joined, or unusable: the parts go. Kept, they would tell the watch not to
                // send them. So does anything of the file still arriving by message.
                TransferParts.removeParts(file: ready.file, in: folder)
                MessageTransfer.removeStaging(file: ready.file, in: folder)
            }
            return done
        }

        /// Tells the watch what the phone holds of the recording in `folder` now (after
        /// storing `file`): every recording file with its size, so a file it lost since an
        /// earlier acknowledgment keeps the watch's copy, and the parts of files still
        /// arriving. The caller holds `storageLock`, so the list is what is stored.
        private func acknowledge(
            folder: URL, sessionId: String, file: String, session: WCSession, via: String? = nil
        ) {
            guard var stored = Self.recordingFiles(in: folder) else {
                log.add("Could not list the recording after storing \(file); not confirmed", sessionId: sessionId)
                return
            }
            let parts = TransferParts.held(in: folder)
            if let manifest = RecordingStore.transferManifest(in: folder),
                !Self.isDelivered(local: manifest, phone: stored)
            {
                // The watch may delete only after all the files in its manifest are on disk.
                stored.removeValue(forKey: RawFormat.metaFileName)
            }
            session.transferUserInfo([
                Key.stored: true, Key.sessionId: sessionId, Key.file: file, Key.files: stored, Key.parts: parts,
                // The watch deletes a recording only if this build reads its version.
                Key.rawVersions: Self.readableRawVersions,
            ])
            log.add(
                "Confirmed to watch\(via.map { " (\($0))" } ?? ""): \(TransferLog.describe(stored))\(TransferLog.describe(parts: parts))",
                sessionId: sessionId)
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: Self.didReceiveFile, object: nil)
            }
        }

        /// Finishes joins cut short (the app stopped, or its background time ran out) and tells
        /// the watch, which otherwise waits for its next send. Runs at activation, before
        /// WatchConnectivity delivers anything new, and when the app comes to the foreground.
        func finishInterruptedJoins() {
            let session = WCSession.default
            guard WCSession.isSupported(), session.activationState == .activated else { return }
            let fm = FileManager.default
            let root = RecordingStore.recordingsRoot
            let folders = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
            for folder in folders {
                let parts = folder.appendingPathComponent(TransferParts.folderName)
                guard fm.fileExists(atPath: parts.path), !TransferParts.complete(in: folder).isEmpty else { continue }
                let sessionId = folder.lastPathComponent
                guard UUID(uuidString: sessionId) != nil, !isActive(sessionId) else { continue }
                BackgroundTime.run("Joining a recording from Apple Watch") { time in
                    Self.storageLock.withLock {
                        let joined = joinCompleteFiles(in: folder, sessionId: sessionId) { time.hasTime }
                        if let last = joined.last {
                            acknowledge(folder: folder, sessionId: sessionId, file: last, session: session)
                        }
                    }
                }
            }
        }

        /// Puts a staged file at `destination`. A file already there at the same size stays
        /// (a finished recording's files never change, so replacing would only risk it), and
        /// the staged copy is removed; a different size is replaced.
        private func place(_ staged: URL, at destination: URL, name: String, sessionId: String) throws {
            let fm = FileManager.default
            let incoming = Self.storedSize(at: staged)
            if let existing = Self.storedSize(at: destination) {
                if existing == incoming {
                    try? fm.removeItem(at: staged)
                    log.add("Already had \(name) (\(existing) bytes); kept it", sessionId: sessionId)
                } else {
                    try Self.replace(destination, with: staged)
                    log.add(
                        "Replaced \(name): \(existing) bytes with \(incoming.map(String.init) ?? "?") bytes",
                        sessionId: sessionId)
                }
            } else {
                try fm.moveItem(at: staged, to: destination)
                log.add("Stored \(name) (\(incoming.map(String.init) ?? "?") bytes)", sessionId: sessionId)
            }
        }

        private static func storedSize(at url: URL) -> Int64? {
            ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value
        }

        /// Replaces `destination` with `staged`. If the replace fails after moving the stored
        /// copy aside, it is moved back, so a file the phone acknowledged stays in place
        /// (`NSFileManager.h` names the key only as a string).
        static func replace(_ destination: URL, with staged: URL) throws {
            let fm = FileManager.default
            do {
                _ = try fm.replaceItemAt(destination, withItemAt: staged)
            } catch {
                if !fm.fileExists(atPath: destination.path),
                    let original = (error as NSError).userInfo["NSFileOriginalItemLocationKey"] as? URL
                {
                    try? fm.moveItem(at: original, to: destination)
                }
                throw error
            }
        }

        nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

        nonisolated func sessionDidDeactivate(_ session: WCSession) {
            // The user switched watches; activate for the new one.
            session.activate()
        }
    #endif

    // MARK: Route glance (#381) and voyage glance (#126)

    #if MADEGOOD_VOYAGES
        #if os(iOS)
            /// The watch asks for the route the phone is following, or the voyage it records
            /// (its app became active), or sends a one-tap log entry or its man-overboard
            /// marks (#126).
            nonisolated func session(
                _ session: WCSession, didReceiveMessage message: [String: Any],
                replyHandler: @escaping ([String: Any]) -> Void
            ) {
                let reply = SendableReply(send: replyHandler)
                if let marks = WatchManOverboardMarks.read(message) {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            WatchManOverboardReceiver.receive(marks)
                            reply.send([WatchManOverboardMarks.appliedKey: true])
                        }
                    }
                    return
                }
                if let entry = VoyageQuickEntry.read(message) {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            reply.send(VoyageQuickEntry.reply(error: VoyageRecorder.shared.addEntry(fromWatch: entry)))
                        }
                    }
                    return
                }
                let route = message[RouteGlance.requestKey] != nil
                guard route || message[VoyageGlance.requestKey] != nil else {
                    replyHandler([:])
                    return
                }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        reply.send(route ? WatchRouteLink.shared.reply() : WatchVoyageLink.shared.reply())
                    }
                }
            }

            /// A one-tap log entry, or man-overboard marks, the watch queued while the iPhone
            /// was out of reach, or whose message failed (#126). Taken once, whichever way it
            /// came first.
            nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any]) {
                if let marks = WatchManOverboardMarks.read(userInfo) {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { WatchManOverboardReceiver.receive(marks) }
                    }
                    return
                }
                guard let entry = VoyageQuickEntry.read(userInfo) else { return }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { VoyageRecorder.shared.addEntry(fromWatch: entry, queued: true) }
                }
            }

            private struct SendableReply: @unchecked Sendable {
                let send: ([String: Any]) -> Void
            }
        #else
            /// The route the phone is following (`WatchRouteLink`) or the voyage it records
            /// (`WatchVoyageLink`), or that it stopped.
            nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
                if let (received, order) = RouteGlance.readOrdered(message) {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { RouteGlanceModel.shared.receive(received, order: order) }
                    }
                } else if let (received, order) = VoyageGlance.readOrdered(message) {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { VoyageGlanceModel.shared.receive(received, order: order) }
                    }
                }
            }

            /// Asks the phone for its route and voyage glances, if the watch app is active.
            nonisolated static func requestGlances() {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        RouteGlanceModel.shared.request()
                        VoyageGlanceModel.shared.request()
                    }
                }
            }
        #endif
    #endif

    // MARK: Settings (both ways)

    // Each device sends its whole settings snapshot as its application context (only the
    // latest is delivered). Every setting carries its own stamp; the receiver takes each
    // setting whose stamp is newer (`SettingsSync`) and answers with its own snapshot when
    // it holds something newer, so both converge. Settings the sender does not send are
    // left alone, so the two apps can run different builds without losing each other's
    // newer settings.
    // Applying runs on the main actor, like local edits, so the two never interleave.

    #if os(iOS)
        /// Resends settings when the watch app is installed (or the pairing changes): an
        /// earlier push returns early while the app is missing.
        nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
            pushSettingsOnMain()
        }
    #else
        /// Resends settings once the iPhone app is installed.
        nonisolated func sessionCompanionAppInstalledDidChange(_ session: WCSession) {
            pushSettingsOnMain()
        }
    #endif

    /// Sends this device's settings to the other one. If the session cannot send yet,
    /// activation (and the install callbacks above) send them later; the snapshot is read
    /// at that point, so nothing is lost. Main actor only, like every settings write, so a
    /// snapshot's values and revision always come from one consistent state.
    @MainActor
    func pushSettings() {
        let session = WCSession.default
        guard WCSession.isSupported(), session.activationState == .activated else { return }
        #if os(iOS)
            guard session.isPaired, session.isWatchAppInstalled else { return }
        #else
            guard session.isCompanionAppInstalled else { return }
        #endif
        var context: [String: Any] = [:]
        if syncsSettings { context[Key.settings] = UserSettings.snapshot() }
        #if os(iOS)
            // Tells the watch which recordings this build can receive.
            context[Key.rawVersions] = Self.readableRawVersions
            // And that it takes them by message too.
            context[Key.messageTransfer] = MessageTransfer.version
            // The records the watch's live sessions compare with.
            if syncsSettings, let records = PersonalRecordsStore.shared.snapshotForWatch {
                context[Key.personalRecords] = records.propertyList
            }
        #endif
        guard !context.isEmpty else { return }
        do {
            try session.updateApplicationContext(context)
        } catch {
            print("RecordingTransfer: settings update failed: \(error)")
        }
    }

    /// For WatchConnectivity callbacks, which arrive off the main actor.
    nonisolated private func pushSettingsOnMain() {
        DispatchQueue.main.async {
            MainActor.assumeIsolated { self.pushSettings() }
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext context: [String: Any]) {
        receiveSettings(context)
        #if os(watchOS)
            // The phone may now read recordings it could not before.
            sendAllPending()
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: Self.didDeliverRecording, object: nil)
            }
        #endif
    }

    /// Hops to the main actor (in arrival order) to apply a snapshot from the other device,
    /// then pushes this device's settings if the other side is behind, or if `alwaysPush`.
    nonisolated private func receiveSettings(_ context: [String: Any], alwaysPush: Bool = false) {
        let snapshot = SendableSnapshot(value: context[Key.settings] as? [String: Any])
        #if os(watchOS)
            let records = SendableSnapshot(value: context[Key.personalRecords] as? [String: Any])
        #endif
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                #if os(watchOS)
                    if self.syncsSettings { PersonalRecordsStore.shared.receive(records.value) }
                #endif
                if self.applyReceivedSettings(snapshot.value, alwaysPush: alwaysPush) { self.pushSettings() }
            }
        }
    }

    /// Applies a settings snapshot from the other device (unless this launch keeps its
    /// settings to itself, `syncsSettings`) and returns whether to push this device's context.
    /// An isolated launch still honors `alwaysPush`: its push carries no settings, but the
    /// phone's still tells the watch which recording formats it can receive.
    @MainActor
    func applyReceivedSettings(_ snapshot: [String: Any]?, alwaysPush: Bool = false) -> Bool {
        guard syncsSettings else { return alwaysPush }
        var push = alwaysPush
        if let outcome = snapshot.map({ UserSettings.apply($0) }) {
            if outcome.changed {
                NotificationCenter.default.post(name: UserSettings.didChangeRemotely, object: nil)
                #if os(iOS)
                    // Keep the phone's outgoing context current, for a watch app
                    // reinstalled later.
                    push = true
                #endif
            }
            if outcome.replyNeeded { push = true }
        }
        return push
    }

    /// Property-list values from WatchConnectivity, handed to the main queue unchanged.
    private struct SendableSnapshot: @unchecked Sendable {
        let value: [String: Any]?
    }

    // MARK: Both

    nonisolated func session(
        _ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState,
        error: (any Error)?
    ) {
        activationStartedAt.withLock { $0 = nil }
        if let error {
            log.add("Connection to the other device failed: \(error.localizedDescription)")
        }
        guard activationState == .activated else { return }
        log.add("Connected to the other device")
        // Both sides send their settings on activation: an edit made before activation
        // (whose push returned early) goes out now, and the receiver keeps the newer.
        receiveSettings(session.receivedApplicationContext, alwaysPush: true)
        #if os(watchOS)
            resumeRetries()
            // Transfers left stuck since an earlier launch go again.
            sendAllPending(requeue: .stuck)
            #if MADEGOOD_VOYAGES
                // A launch that became active before the session did asked too early (#381).
                Self.requestGlances()
                // Marks changed before the session was active go out now (#126).
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { WatchManOverboardLink.shared.start() }
                }
            #endif
        #else
            finishInterruptedJoins()
        #endif
    }
}
