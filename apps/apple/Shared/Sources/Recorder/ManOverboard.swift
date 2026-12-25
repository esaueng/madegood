import CoreLocation
import Foundation
import Observation
import WaterKit

/// The man-overboard marks and the way back (docs/PLAN.md §5). They live outside any
/// session: marks are saved until the user clears them, so they survive ending the session
/// and relaunching the app, and this object keeps its own location updates when no
/// session is feeding it positions.
///
/// There can be more than one mark (a press on this device and one from the watch, or a
/// second person overboard). The guidance target is the mark added last; the others stay
/// listed until cleared.
@MainActor
@Observable
final class ManOverboard {
    static let shared = ManOverboard(defaults: .standard)

    /// A position is current for this long, s. Older ones are shown as stale. A fix
    /// measured this close to a press (either side) marks the moment of the press.
    nonisolated static let freshFor: TimeInterval = 10
    /// A pin from a fix less accurate than this, m, is shown as approximate (the limit
    /// this object's own updates accept).
    nonisolated static let maxPinAccuracy: Double = 25
    /// Course is used for the arrow only at or above this speed, m/s, and only when its
    /// reported accuracy is this good or better, degrees.
    nonisolated static let minSpeedForCourse = 0.5
    nonisolated static let maxCourseAccuracy = 30.0
    /// How many cleared mark records the phone remembers, and how many adopted ones of
    /// marks it no longer holds.
    nonisolated static let memoryLimit = 50
    /// The most marks kept at once. A mark beyond it is refused, never evicting another.
    nonisolated static let markLimit = 50
    /// A press still waiting for a fix after this long marks the last known position, s.
    nonisolated static let fallbackAfter: TimeInterval = 15
    /// The last known position is used for that only when this recent, s, and this
    /// accurate, m. A press marks at once only from a position this recent and accurate.
    nonisolated static let fallbackMaxAge: TimeInterval = 120
    nonisolated static let fallbackMaxAccuracy: Double = 50
    /// How long after a press an approximate pin keeps listening for a fix measured
    /// nearer the press (one delivered late), s. Only fixes measured no later than
    /// `freshFor` after the press can move it: never to where the boat went afterwards.
    nonisolated static let refineWindow: TimeInterval = 30
    /// Marks pressed this close together count as simultaneous when choosing the target;
    /// this device's own mark wins then, s.
    nonisolated static let targetTieWindow: TimeInterval = 5

    enum Origin: String, Codable, Sendable {
        /// Taken from the watch's mirrored session.
        case watch
    }

    struct Mark: Codable, Equatable, Sendable {
        /// Identifies the mark across devices and relaunches. Nil only in marks saved or
        /// sent by builds before IDs; `identity` stands in for it then.
        var id: UUID?
        var latitude: Double
        var longitude: Double
        /// When MOB was pressed.
        var markedAt: Date
        /// When the marked position was measured: earlier than `markedAt` if GPS was
        /// stale, later if there was no position yet and MOB waited for the first one.
        var positionAt: Date
        /// How old the position was when it was marked, s, from the fix's own timestamp.
        var positionAge: TimeInterval
        /// Where the mark came from; nil when it was marked on this device.
        var origin: Origin?
        /// The watch recording an adopted mark came from.
        var recordingID: UUID?
        /// Marked from a cached last known position after no fix arrived: shown as
        /// approximate, and never the target over a mark from a real fix.
        var isApproximate: Bool?
        /// The marked fix's horizontal accuracy, m, when known. Nil in marks from builds
        /// before it was kept.
        var positionAccuracy: Double?

        init(
            id: UUID? = UUID(), latitude: Double, longitude: Double, markedAt: Date, positionAt: Date,
            positionAge: TimeInterval, origin: Origin? = nil, recordingID: UUID? = nil, isApproximate: Bool? = nil,
            positionAccuracy: Double? = nil
        ) {
            self.id = id
            self.latitude = latitude
            self.longitude = longitude
            self.markedAt = markedAt
            self.positionAt = positionAt
            self.positionAge = positionAge
            self.origin = origin
            self.recordingID = recordingID
            self.isApproximate = isApproximate
            self.positionAccuracy = positionAccuracy
        }

        /// `id`, or for a mark without one, an ID derived from its exact stored values
        /// (position, press time, fix time and age), so the same decoded mark always has
        /// the same identity. Never compared by time.
        var identity: UUID {
            if let id { return id }
            var bytes = [UInt8](repeating: 0, count: 16)
            let parts = [
                latitude.bitPattern, longitude.bitPattern, markedAt.timeIntervalSinceReferenceDate.bitPattern,
                positionAt.timeIntervalSinceReferenceDate.bitPattern, positionAge.bitPattern,
            ]
            for (index, part) in parts.enumerated() {
                // Rotate each part so equal fields in different places do not cancel out.
                let rotated = part << UInt64(index * 13 % 64) | part >> UInt64((64 - index * 13 % 64) % 64)
                for byte in 0..<8 {
                    bytes[(index * 8 + byte) % 16] ^= UInt8(truncatingIfNeeded: rotated >> (byte * 8))
                }
            }
            return UUID(
                uuid: (
                    bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                    bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
                ))
        }

        /// Whether the marked position was older than a fresh one when MOB was pressed.
        var isFromStalePosition: Bool { positionAge > ManOverboard.freshFor }

        /// How far from the press the marked fix was measured, s: negative before it.
        var positionOffset: TimeInterval { positionAt.timeIntervalSince(markedAt) }

        /// The pin is not a good fix from the moment of the press: from a cached position,
        /// measured more than `freshFor` before or after the press, or too inaccurate.
        /// The screens say so.
        var isApproximatePin: Bool {
            isApproximate == true || isFromStalePosition || positionOffset > ManOverboard.freshFor
                || (positionAccuracy.map { $0 > ManOverboard.maxPinAccuracy } ?? false)
        }
    }

    struct Position: Equatable, Sendable {
        var latitude: Double
        var longitude: Double
        /// When the fix was measured (`CLLocation.timestamp`).
        var at: Date
        /// Doppler speed, m/s, and course over ground, degrees true, when known.
        var speed: Double?
        var course: Double?
        /// The course's reported accuracy, degrees, when known.
        var courseAccuracy: Double?
        /// `ProcessInfo.systemUptime` when the position arrived.
        var receivedUptime: TimeInterval
        /// How old the fix already was when it arrived, s: the wall clock at arrival minus
        /// the fix's timestamp. A fix delivered late counts as old from the start.
        var ageAtReceipt: TimeInterval
        /// Horizontal accuracy, m, when known.
        var accuracy: Double?

        init(
            latitude: Double, longitude: Double, at: Date, speed: Double? = nil, course: Double? = nil,
            courseAccuracy: Double? = nil, accuracy: Double? = nil, receivedAt: Date = Date(),
            receivedUptime: TimeInterval = ProcessInfo.processInfo.systemUptime
        ) {
            self.latitude = latitude
            self.longitude = longitude
            self.at = at
            self.speed = speed
            self.course = course
            self.courseAccuracy = courseAccuracy
            self.accuracy = accuracy
            self.receivedUptime = receivedUptime
            ageAtReceipt = max(0, receivedAt.timeIntervalSince(at))
        }

        /// The fix's age now, s: its age on arrival plus the monotonic time since, so a
        /// later change to the device clock cannot make it look fresh.
        func age(atUptime uptime: TimeInterval) -> TimeInterval {
            ageAtReceipt + max(0, uptime - receivedUptime)
        }

        /// When the fix was measured, on the monotonic clock.
        var measuredUptime: TimeInterval { receivedUptime - ageAtReceipt }
    }

    struct Guidance: Equatable, Sendable {
        var distance: Double
        /// True bearing to the mark, degrees.
        var bearing: Double
        /// Arrow rotation: relative to course while moving, else from true north.
        var arrow: Double
        var isCourseRelative: Bool
    }

    /// Why this device cannot get the positions it needs.
    enum LocationIssue: String, Equatable, Sendable {
        case denied
        case restricted
        /// Approximate location only: too coarse to mark or steer back.
        case reducedAccuracy
        case unavailable
    }

    /// A watch mark the phone took: from which recording, and the snapshot sequence that
    /// delivered it. Only a later snapshot of that recording may clear it.
    struct Adopted: Codable, Equatable, Sendable {
        var markID: UUID
        var sessionID: UUID
        var sequence: UInt64
    }

    /// A mark cleared on this device. Legacy IDs (derived from a mark's values) are
    /// scoped to the watch recording they came from; real IDs are global.
    struct Cleared: Codable, Equatable, Hashable, Sendable {
        var markID: UUID
        var recordingID: UUID?

        func matches(_ mark: Mark, recording: UUID?) -> Bool {
            guard markID == mark.identity else { return false }
            return mark.id != nil || recordingID == recording
        }
    }

    /// What the phone does with the watch's marks in one mirrored snapshot.
    struct MirrorUpdate: Equatable {
        var adopt: [Mark] = []
        /// Adopted watch marks whose pin the watch has since moved (an approximate pin
        /// refined toward the press), from a later snapshot of the same recording.
        var refresh: [Mark] = []
        /// IDs of adopted watch marks the watch has explicitly cleared.
        var clear: [UUID] = []
        var isEmpty: Bool { adopt.isEmpty && refresh.isEmpty && clear.isEmpty }
    }

    /// The outcome of a MOB press.
    enum MarkResult: Equatable {
        case marked(Mark)
        /// No position yet: the press is kept and marks the first fix to arrive, or a
        /// recent, accurate last known position after `fallbackAfter`.
        case awaitingFix
        /// `markLimit` marks are already set: nothing was marked (`notice` says so).
        case full
    }

    private enum Key {
        static let legacyMark = "manOverboard.mark"
        static let marks = "manOverboard.marks"
        static let cleared = "manOverboard.cleared"
        static let adopted = "manOverboard.adopted"
        static let watchCleared = "manOverboard.watchCleared"
        static let refused = "manOverboard.refusedWatchMarks"
        static let awaitingSince = "manOverboard.awaitingFixSince"
        static let all = [
            legacyMark, marks, cleared, adopted, watchCleared, refused, awaitingSince, unfinishedWatchSnapshotKey,
        ]
    }

    /// The watch's snapshot the iPhone is applying (`WatchManOverboardReceiver`), which
    /// completes it at the next launch if the app stops (#402). Here so that
    /// `-resetManOverboard` forgets it with the marks. The links' sequences stay, so a
    /// snapshot still queued from before a reset is refused.
    nonisolated static let unfinishedWatchSnapshotKey = "manOverboard.unfinishedWatchSnapshot"

    private let defaults: UserDefaults
    /// Every mark, in the order added; the last is the guidance target.
    private(set) var marks: [Mark]
    /// When MOB was pressed on this device with no position to mark, until a fix arrives.
    private(set) var awaitingFixSince: Date?
    /// The latest accepted position from a session or this object's own updates.
    private(set) var position: Position?
    /// Location denied, restricted, approximate or unavailable, from this object's own
    /// updates or from a recording's (`setRecorderLocationIssue`).
    var locationIssue: LocationIssue? { ownLocationIssue ?? recorderLocationIssue }
    private var ownLocationIssue: LocationIssue?
    private var recorderLocationIssue: LocationIssue?
    /// A short message for the MOB screens: another mark arrived without becoming the
    /// target, or a mark was refused at `markLimit`. Cleared with `dismissNotice`.
    private(set) var notice: String?
    /// A manual "Steer to this" choice; otherwise the target is chosen by press time.
    private var pinnedTargetID: UUID?
    private var updates: Task<Void, Never>?
    private var fallback: Task<Void, Never>?
    #if os(iOS)
        /// Keeps own updates coming while the phone is locked.
        private var backgroundSession: CLBackgroundActivitySession?
    #endif
    private var serviceSession: CLServiceSession?
    /// Screens that need this object's own location updates (see `setOwnUpdates`).
    private var ownUpdateOwners: Set<String> = []
    private var cleared: [Cleared]
    private var adopted: [Adopted]
    /// IDs the watch said it cleared, in any snapshot, most recent last: a mark with one of
    /// them as its real ID is never taken, whichever way it comes later (#126).
    private var watchCleared: [UUID]
    /// New watch marks refused at `markLimit` that `retryRefused` offers again, oldest
    /// first (#126). A watch clear of one removes it as it arrives, from either path.
    private var refused: [Refused]

    struct Refused: Codable, Equatable, Sendable {
        var mark: Mark
        var sessionID: UUID
        var sequence: UInt64
    }
    /// Approximate pins on this device that a fix measured nearer the press may still
    /// replace, by mark ID: the press on the monotonic clock, and how far from it the
    /// pinned fix was, s (signed). In memory only; a relaunch keeps the pin as it is.
    private var refining: [UUID: Refinement] = [:]
    private var refinementEnd: Task<Void, Never>?
    /// The waiting press on the monotonic clock (`awaitingFixSince` after a relaunch).
    private var awaitingUptime: TimeInterval?
    /// The last known position when a waiting press times out; CoreLocation's cached fix
    /// by default. Tests replace it.
    var lastKnownPosition: @MainActor () -> Position? = { ManOverboard.cachedSystemPosition() }

    private struct Refinement {
        var pressUptime: TimeInterval
        var pinOffset: TimeInterval
    }

    /// The guidance target: a mark picked with "Steer to this", else the newest by press
    /// time (`targetIndex`), so a delayed older mark never takes over on arrival.
    var mark: Mark? { Self.targetIndex(in: marks, pinned: pinnedTargetID).map { marks[$0] } }
    /// The marks other than the target, newest press first.
    var otherMarks: [Mark] {
        guard let target = mark else { return [] }
        return marks.filter { $0.identity != target.identity }.sorted { $0.markedAt > $1.markedAt }
    }
    /// IDs of the marks cleared on this device, most recent last (sent to the phone).
    var clearedMarkIDs: [UUID] { cleared.map(\.markID) }
    /// A mark is set, or a press is waiting for its first position.
    var isActive: Bool { !marks.isEmpty || awaitingFixSince != nil }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        #if DEBUG
            // UI tests start without a mark left by an earlier test.
            if ProcessInfo.processInfo.arguments.contains("-resetManOverboard") {
                for key in Key.all { defaults.removeObject(forKey: key) }
            }
        #endif
        let decoder = JSONDecoder()
        if let saved = defaults.data(forKey: Key.marks).flatMap({ try? decoder.decode([Mark].self, from: $0) }) {
            marks = saved
        } else {
            // A single mark saved before marks were a list.
            marks =
                defaults.data(forKey: Key.legacyMark).flatMap { try? decoder.decode(Mark.self, from: $0) }
                .map { [$0] } ?? []
        }
        cleared = defaults.data(forKey: Key.cleared).flatMap { try? decoder.decode([Cleared].self, from: $0) } ?? []
        adopted = defaults.data(forKey: Key.adopted).flatMap { try? decoder.decode([Adopted].self, from: $0) } ?? []
        watchCleared =
            defaults.data(forKey: Key.watchCleared).flatMap { try? decoder.decode([UUID].self, from: $0) } ?? []
        refused = defaults.data(forKey: Key.refused).flatMap { try? decoder.decode([Refused].self, from: $0) } ?? []
        // Stored as a Date, not seconds since 1970, so it reads back exactly.
        awaitingFixSince = defaults.object(forKey: Key.awaitingSince) as? Date
    }

    /// Fed by the recorder with every accepted fix, and by this object's own updates. A
    /// press waiting for a position marks the first one, as its own mark; a fix measured
    /// nearer a press than an approximate pin replaces it (`refine`).
    func update(_ position: Position) {
        self.position = position
        refine(with: position)
        if let pressedAt = awaitingFixSince { resolveAwaiting(pressedAt: pressedAt, with: position) }
    }

    private func resolveAwaiting(pressedAt: Date, with position: Position, cached: Bool = false) {
        let pressUptime = awaitingUptime ?? Self.uptime(of: pressedAt)
        let mark = Self.makeMark(from: position, markedAt: pressedAt, uptime: pressUptime, cached: cached)
        guard add(mark) else { return }
        setAwaiting(nil)
        fallback?.cancel()
        fallback = nil
        Haptics.play(.manOverboard)
        startRefining(mark, pressUptime: pressUptime)
        stopOwnUpdatesIfIdle()
    }

    /// Lets a fix measured nearer the press replace an approximate pin, for
    /// `refineWindow` after the press.
    private func startRefining(_ mark: Mark, pressUptime: TimeInterval) {
        guard mark.isApproximatePin, let id = mark.id else { return }
        refining[id] = Refinement(pressUptime: pressUptime, pinOffset: mark.positionOffset)
        startOwnUpdates()
        refinementEnd?.cancel()
        refinementEnd = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.refineWindow))
            guard !Task.isCancelled else { return }
            self?.endRefinement()
        }
    }

    private func endRefinement(atUptime now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        refining = refining.filter { now - $0.value.pressUptime < Self.refineWindow }
        stopOwnUpdatesIfIdle()
    }

    /// Moves an approximate pin to a fix measured nearer the press, and no later than
    /// `freshFor` after it: toward the moment of the press, never to where the boat is
    /// later. Accuracy never outweighs time: at 10 m/s, a 5 m fix from 8 s after the
    /// press is ~80 m from where the person went in, farther than a 30 m fix from 1 s
    /// before it.
    private func refine(with position: Position) {
        let now = ProcessInfo.processInfo.systemUptime
        refining = refining.filter { now - $0.value.pressUptime < Self.refineWindow }
        guard !refining.isEmpty, Self.isUsableForPin(position) else { return }
        var updated = marks
        for (id, refinement) in refining {
            guard let index = updated.firstIndex(where: { $0.id == id }) else {
                refining[id] = nil
                continue
            }
            let offset = position.measuredUptime - refinement.pressUptime
            guard Self.isRefinement(offset: offset, of: refinement.pinOffset) else { continue }
            var refined = Self.makeMark(
                from: position, markedAt: updated[index].markedAt, uptime: refinement.pressUptime)
            refined.id = id
            updated[index] = refined
            refining[id] =
                refined.isApproximatePin ? Refinement(pressUptime: refinement.pressUptime, pinOffset: offset) : nil
        }
        if updated != marks { setMarks(updated) }
        stopOwnUpdatesIfIdle()
    }

    /// Marks the position nearest the press in time, from the latest known position and
    /// CoreLocation's cached fix, if one is recent and accurate enough
    /// (`isUsableAtPress`). Returns nil to wait for a fix instead.
    func markNow(at now: Date = Date()) -> Mark? {
        let pressUptime = Self.uptime(of: now)
        let candidates: [(position: Position, cached: Bool)] =
            [position.map { ($0, false) }, lastKnownPosition().map { ($0, true) }]
            .compactMap { $0 }
            .filter { Self.isUsableAtPress($0.position, pressUptime: pressUptime) }
        // Nearest the press; a tie keeps this device's own fix over the cached one.
        guard
            let best = candidates.min(by: {
                abs($0.position.measuredUptime - pressUptime) < abs($1.position.measuredUptime - pressUptime)
            })
        else { return nil }
        let mark = Self.makeMark(from: best.position, markedAt: now, uptime: pressUptime, cached: best.cached)
        guard add(mark) else { return nil }
        startRefining(mark, pressUptime: pressUptime)
        return mark
    }

    /// A MOB press: marks the position nearest the press (an approximate pin, shown as
    /// such, when that is not a good fix from the moment of the press), or with none
    /// recent enough, waits for the first fix (from a session or this object's own
    /// location updates) and marks that, falling back to the last known position after
    /// `fallbackAfter`.
    func press(at now: Date = Date()) -> MarkResult {
        refreshLocationIssue()
        guard marks.count < Self.markLimit else {
            refuseFull()
            return .full
        }
        // A new press on this device is the target, even over a "Steer to this" choice.
        pinnedTargetID = nil
        if let mark = markNow(at: now) { return .marked(mark) }
        setAwaiting(now)
        awaitingUptime = Self.uptime(of: now)
        startOwnUpdates()
        scheduleFallback()
        return .awaitingFix
    }

    /// Marks a waiting press at the last known position, as an approximate mark with its
    /// age, if one is recent and accurate enough (`isUsableFallback`). Returns whether it
    /// marked; otherwise the press keeps waiting.
    @discardableResult
    func resolveAwaitingWithLastKnown() -> Bool {
        let uptime = ProcessInfo.processInfo.systemUptime
        guard let pressedAt = awaitingFixSince,
            let last = [position.map { ($0, false) }, lastKnownPosition().map { ($0, true) }]
                .compactMap({ $0 })
                .filter({ Self.isUsableFallback($0.0, atUptime: uptime) })
                .min(by: { $0.0.age(atUptime: uptime) < $1.0.age(atUptime: uptime) })
        else { return false }
        resolveAwaiting(pressedAt: pressedAt, with: last.0, cached: last.1)
        return true
    }

    nonisolated static func isUsableFallback(_ position: Position, atUptime uptime: TimeInterval) -> Bool {
        guard let accuracy = position.accuracy, accuracy >= 0, accuracy <= fallbackMaxAccuracy else { return false }
        return position.age(atUptime: uptime) <= fallbackMaxAge
    }

    /// A position a press marks at once: no older than `fallbackMaxAge` at the press, and
    /// no less accurate than `fallbackMaxAccuracy` when its accuracy is known.
    nonisolated static func isUsableAtPress(_ position: Position, pressUptime: TimeInterval) -> Bool {
        isUsableForPin(position) && pressUptime - position.measuredUptime <= fallbackMaxAge
    }

    nonisolated static func isUsableForPin(_ position: Position) -> Bool {
        position.accuracy.map { $0 >= 0 && $0 <= fallbackMaxAccuracy } ?? true
    }

    /// A fix measured within `freshFor` of the press and at least `maxPinAccuracy` accurate
    /// (or of unknown accuracy, as a recording's filtered fixes may be).
    nonisolated static func isExactPin(_ position: Position, offset: TimeInterval) -> Bool {
        abs(offset) <= freshFor && (position.accuracy.map { $0 >= 0 && $0 <= maxPinAccuracy } ?? true)
    }

    /// A press time on the monotonic clock: now, less how long ago it was by the wall
    /// clock (a press restored after a relaunch).
    private static func uptime(of date: Date) -> TimeInterval {
        ProcessInfo.processInfo.systemUptime - max(0, Date().timeIntervalSince(date))
    }

    private func scheduleFallback() {
        fallback?.cancel()
        fallback = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.fallbackAfter))
            guard !Task.isCancelled else { return }
            self?.resolveAwaitingWithLastKnown()
        }
    }

    /// The mark for a press at `markedAt` (`uptime` on the monotonic clock) from a fix.
    /// The fix's time is kept as its offset from the press on the monotonic clock, so a
    /// change to the wall clock cannot move it to the other side of the press. A cached
    /// fix is approximate unless it would be an exact pin anyway (fresh and accurate).
    nonisolated static func makeMark(
        from position: Position, markedAt: Date, uptime: TimeInterval, cached: Bool = false
    ) -> Mark {
        let offset = position.measuredUptime - uptime
        let approximate = cached && !(position.accuracy != nil && isExactPin(position, offset: offset))
        return Mark(
            latitude: position.latitude, longitude: position.longitude, markedAt: markedAt,
            positionAt: markedAt.addingTimeInterval(offset), positionAge: max(0, -offset),
            isApproximate: approximate ? true : nil, positionAccuracy: position.accuracy)
    }

    /// Clears the guidance target, or with no mark, cancels a waiting press. The next
    /// newest mark becomes the target.
    func clear() {
        clear(confirmed: clearTarget)
    }

    /// What Clear would remove now: the guidance target, or with no mark, the waiting press.
    enum ClearTarget: Equatable, Sendable {
        case mark(UUID)
        /// A press waiting for a fix, by its press time (a later press replaces it).
        case waitingPress(Date)
    }

    var clearTarget: ClearTarget? {
        if let mark { return .mark(mark.identity) }
        return awaitingFixSince.map(ClearTarget.waitingPress)
    }

    /// Clears what the user confirmed clearing (`clearTarget` when they asked), not
    /// whatever Clear would remove by the time they confirm: a press while the
    /// confirmation is open, marked or still waiting for a fix, must survive it. A waiting
    /// press that has since become a mark is kept too.
    func clear(confirmed target: ClearTarget?) {
        switch target {
        case .mark(let markID):
            guard marks.contains(where: { $0.identity == markID }) else { return }
            remove(markID)
        case .waitingPress(let pressedAt):
            guard mark == nil, awaitingFixSince == pressedAt else { return }
            setAwaiting(nil)
            fallback?.cancel()
            fallback = nil
        case nil:
            return
        }
        if !isActive {
            stopOwnUpdates()
            ownUpdateOwners.removeAll()
        } else {
            stopOwnUpdatesIfIdle()
        }
    }

    /// Makes another mark the guidance target ("Steer to this").
    func target(_ markID: UUID) {
        guard marks.contains(where: { $0.identity == markID }) else { return }
        pinnedTargetID = markID
    }

    func dismissNotice() { notice = nil }

    /// The target's index: the pinned mark if present; otherwise marks from a real fix
    /// before approximate ones, then the newest press. Presses within `targetTieWindow`
    /// count as simultaneous and this device's own mark wins; a full tie keeps the
    /// earlier-added mark, so the choice is stable.
    nonisolated static func targetIndex(in marks: [Mark], pinned: UUID?) -> Int? {
        if let pinned, let index = marks.firstIndex(where: { $0.identity == pinned }) { return index }
        func beats(_ a: Mark, _ b: Mark) -> Bool {
            let aReal = a.isApproximate != true
            let bReal = b.isApproximate != true
            if aReal != bReal { return aReal }
            let gap = a.markedAt.timeIntervalSince(b.markedAt)
            if abs(gap) <= targetTieWindow {
                let aLocal = a.origin == nil
                let bLocal = b.origin == nil
                if aLocal != bLocal { return aLocal }
                if gap == 0 { return false }
            }
            return gap > 0
        }
        var best: Int?
        for index in marks.indices where best.map({ beats(marks[index], marks[$0]) }) ?? true {
            best = index
        }
        return best
    }

    private func remove(_ markID: UUID) {
        guard let mark = marks.first(where: { $0.identity == markID }) else { return }
        remember(Cleared(markID: markID, recordingID: mark.id == nil ? mark.recordingID : nil))
        if pinnedTargetID == markID { pinnedTargetID = nil }
        refining[markID] = nil
        setMarks(marks.filter { $0.identity != markID })
    }

    /// Adds a mark, or refuses it at `markLimit`. Never evicts another mark.
    @discardableResult
    private func add(_ mark: Mark) -> Bool {
        if let index = marks.firstIndex(where: { $0.identity == mark.identity }) {
            var updated = marks
            updated[index] = mark
            setMarks(updated)
            return true
        }
        guard marks.count < Self.markLimit else {
            refuseFull()
            return false
        }
        setMarks(marks + [mark])
        return true
    }

    private func refuseFull() {
        notice = "\(Self.markLimit) marks are set. Clear one to add another."
        Haptics.play(.manOverboardRefused)
        SafetyEvents.fire()
    }

    func isFresh() -> Bool {
        guard let position else { return false }
        return Self.isFresh(position, atUptime: ProcessInfo.processInfo.systemUptime)
    }

    nonisolated static func isFresh(_ position: Position, atUptime uptime: TimeInterval) -> Bool {
        position.age(atUptime: uptime) <= freshFor
    }

    /// The current position's age, s, or nil with none.
    func positionAge() -> TimeInterval? {
        position?.age(atUptime: ProcessInfo.processInfo.systemUptime)
    }

    /// Distance and arrow to the target mark from a current position; nil when there is
    /// no mark or the position is stale, so the screen never shows guidance from an old fix.
    func guidance() -> Guidance? {
        guard let mark else { return nil }
        return guidance(to: mark)
    }

    func guidance(to mark: Mark) -> Guidance? {
        guard let position, isFresh() else { return nil }
        return Self.guidance(from: position, to: mark)
    }

    /// Distance, bearing and arrow from a position to the mark, whatever the position's age.
    /// The arrow follows the course only while moving with a course reported accurate to
    /// `maxCourseAccuracy`; otherwise it points from true north.
    nonisolated static func guidance(from position: Position, to mark: Mark) -> Guidance {
        let distance = Geo.distance(
            lat1: position.latitude, lon1: position.longitude, lat2: mark.latitude, lon2: mark.longitude)
        let bearing = Geo.bearing(
            lat1: position.latitude, lon1: position.longitude, lat2: mark.latitude, lon2: mark.longitude)
        if let course = position.course, let speed = position.speed, speed >= minSpeedForCourse,
            let courseAccuracy = position.courseAccuracy, courseAccuracy >= 0, courseAccuracy <= maxCourseAccuracy
        {
            return Guidance(distance: distance, bearing: bearing, arrow: bearing - course, isCourseRelative: true)
        }
        return Guidance(distance: distance, bearing: bearing, arrow: bearing, isCourseRelative: false)
    }

    // MARK: Following the watch

    /// Applies the marks from an accepted mirrored watch snapshot (`mirrorUpdate`).
    /// Returns whether it adopted a new mark. A waiting press on this device is never
    /// touched: it still becomes its own mark at its first fix.
    ///
    /// Applying the same snapshot again changes nothing, also after the app stopped partway
    /// through (#402): a mark is saved before the record that it was taken, so the second
    /// time takes only what the first didn't save, and adds a record that is missing.
    @discardableResult
    func applyMirrored(
        _ incoming: [Mark]?, clearedByWatch: [UUID]? = nil, sessionID: UUID, sequence: UInt64
    ) -> Bool {
        applyMirroredMarks(incoming, clearedByWatch: clearedByWatch, sessionID: sessionID, sequence: sequence).adopted
    }

    /// `applyMirrored`, also returning the new marks refused at `markLimit`. With
    /// `keepRefused` (the watch's own link, which sends again only on a change, #126),
    /// they are kept for `retryRefused`.
    @discardableResult
    func applyMirroredMarks(
        _ incoming: [Mark]?, clearedByWatch: [UUID]? = nil, sessionID: UUID, sequence: UInt64,
        keepRefused: Bool = false
    ) -> (adopted: Bool, refused: [Mark]) {
        rememberWatchCleared(clearedByWatch ?? [])
        // The app may have stopped after a mark was saved and before the record that it was
        // taken (#402). Without the record, a later clear on the watch isn't followed.
        for mark in incoming ?? [] where mark.id != nil && !adopted.contains(where: { $0.markID == mark.identity }) {
            guard let held = marks.first(where: { $0.identity == mark.identity }), held.origin == .watch,
                held.recordingID == sessionID
            else { continue }
            rememberAdopted(Adopted(markID: mark.identity, sessionID: sessionID, sequence: sequence))
        }
        let update = Self.mirrorUpdate(
            incoming: incoming, clearedByWatch: clearedByWatch, sessionID: sessionID, sequence: sequence,
            held: marks, adopted: adopted, cleared: cleared, watchCleared: Set(watchCleared))
        guard !update.isEmpty else { return (false, []) }
        defer {
            if keepRefused { keep(update.adopt, sessionID: sessionID, sequence: sequence) }
        }
        for id in update.clear { remove(id) }
        for mark in update.refresh {
            guard let index = marks.firstIndex(where: { $0.identity == mark.identity }) else { continue }
            var refreshed = mark
            refreshed.origin = .watch
            refreshed.recordingID = sessionID
            var updated = marks
            updated[index] = refreshed
            setMarks(updated)
            rememberAdopted(Adopted(markID: mark.identity, sessionID: sessionID, sequence: sequence))
        }
        var adoptedAny = false
        var refused: [Mark] = []
        for mark in update.adopt {
            var taken = mark
            taken.origin = .watch
            taken.recordingID = sessionID
            guard refused.isEmpty, add(taken) else {
                refused.append(mark)
                continue
            }
            adoptedAny = true
            rememberAdopted(Adopted(markID: mark.identity, sessionID: sessionID, sequence: sequence))
            if mark.identity != self.mark?.identity {
                // An older press arriving late does not take over the arrow.
                notice = "Another mark arrived from Apple Watch."
            }
        }
        if !isActive { stopOwnUpdates() }
        return (adoptedAny, refused)
    }

    /// How the phone follows the watch's marks, by mark ID only, never by timestamp.
    /// A watch mark is adopted unless the phone cleared it, holds it, or already took it
    /// once. An adopted mark is cleared only when the watch says it cleared it
    /// (`clearedByWatch`), in a later snapshot than the one that delivered it (`follows`);
    /// a mark merely missing from a snapshot is never cleared. So a cached older snapshot,
    /// an older watch app (no fields) or a watch at its mark limit cannot clear a mark.
    nonisolated static func mirrorUpdate(
        incoming: [Mark]?, clearedByWatch: [UUID]? = nil, sessionID: UUID, sequence: UInt64, held: [Mark],
        adopted: [Adopted], cleared: [Cleared], watchCleared: Set<UUID> = []
    ) -> MirrorUpdate {
        var update = MirrorUpdate()
        let heldIDs = Set(held.map(\.identity))
        let clearedIDs = Set(clearedByWatch ?? [])
        let realIDs = Set(held.filter { $0.id != nil }.map(\.identity))
        for record in adopted
        where clearedIDs.contains(record.markID) && heldIDs.contains(record.markID)
            && Self.follows(record, sessionID: sessionID, sequence: sequence, realID: realIDs.contains(record.markID))
        {
            update.clear.append(record.markID)
        }
        guard let incoming else { return update }
        for mark in incoming {
            let id = mark.identity
            // A legacy ID (derived from values) only counts within its own recording.
            let takenBefore = adopted.contains { $0.markID == id && (mark.id != nil || $0.sessionID == sessionID) }
            // A held mark adopted from this recording follows a later snapshot that moved
            // its pin, if the move is a refinement by this app's rule (an older watch app
            // moved pins to later fixes). Only marks with a real ID: a legacy ID changes
            // with the position.
            if mark.id != nil, clearedIDs.contains(id) == false,
                let record = adopted.first(where: { $0.markID == id && $0.sessionID == sessionID }),
                sequence > record.sequence,
                let current = held.first(where: { $0.identity == id }), current.origin == .watch,
                !Self.samePin(current, mark)
            {
                if mark.markedAt == current.markedAt,
                    Self.isRefinement(offset: mark.positionOffset, of: current.positionOffset)
                {
                    update.refresh.append(mark)
                }
                continue
            }
            if heldIDs.contains(id) || takenBefore { continue }
            if cleared.contains(where: { $0.matches(mark, recording: sessionID) }) { continue }
            if clearedIDs.contains(id) { continue }
            // Cleared on the watch, as an earlier snapshot of any session said.
            if mark.id != nil, watchCleared.contains(id) { continue }
            update.adopt.append(mark)
        }
        return update
    }

    /// Whether a snapshot (`sessionID`, `sequence`) may clear a watch mark taken as
    /// `record` says: a later one of the same recording or link; or, for a mark with a
    /// real ID, one from another (#126: a mark taken from a mirrored session that the watch
    /// clears after the session ended, so only its own link says so). A real ID names one
    /// press on the watch, which never holds the phone's marks and never brings back one
    /// it cleared: its clear holds whichever way it comes.
    nonisolated static func follows(_ record: Adopted, sessionID: UUID, sequence: UInt64, realID: Bool) -> Bool {
        record.sessionID == sessionID ? sequence > record.sequence : realID
    }

    /// Whether a fix measured `offset` from the press may replace a pin measured
    /// `pinOffset` from it: no later than `freshFor` after the press, and nearer it in
    /// time. Toward the moment of the press, never to where the boat went later.
    nonisolated static func isRefinement(offset: TimeInterval, of pinOffset: TimeInterval) -> Bool {
        offset <= freshFor && abs(offset) < abs(pinOffset)
    }

    /// Whether two copies of a mark pin the same fix (origin and recording aside).
    nonisolated static func samePin(_ a: Mark, _ b: Mark) -> Bool {
        a.latitude == b.latitude && a.longitude == b.longitude && a.positionAt == b.positionAt
            && a.positionAge == b.positionAge && a.isApproximate == b.isApproximate
            && a.positionAccuracy == b.positionAccuracy
    }

    // MARK: Own location updates

    /// Own location updates while at least one owner (a screen showing guidance with no
    /// session feeding positions) wants them, so one screen disappearing after another
    /// appears does not stop them.
    func setOwnUpdates(_ wanted: Bool, owner: String) {
        if wanted { ownUpdateOwners.insert(owner) } else { ownUpdateOwners.remove(owner) }
        if ownUpdateOwners.isEmpty && awaitingFixSince == nil && refining.isEmpty {
            stopOwnUpdates()
        } else {
            startOwnUpdates()
        }
    }

    /// Stops own updates once nothing needs them: no screen asked, no press is waiting
    /// and no approximate pin can still be refined.
    private func stopOwnUpdatesIfIdle() {
        if ownUpdateOwners.isEmpty && awaitingFixSince == nil && refining.isEmpty { stopOwnUpdates() }
    }

    /// Location updates for guidance, or for a press waiting for a position, when no
    /// session is running. They keep coming while the phone is locked (a background
    /// activity session). Demo builds for UI tests (`DemoFeed`) use no real location:
    /// they get a still boat at the demo origin instead, or none with `-demoLocationIssue`.
    func startOwnUpdates() {
        guard isActive, updates == nil else { return }
        refreshLocationIssue()
        if DemoFeed.isEnabled {
            guard Self.demoLocationIssue == nil else { return }
            updates = Task { [weak self] in
                while !Task.isCancelled {
                    self?.update(Position(latitude: DemoFeed.origin.lat, longitude: DemoFeed.origin.lon, at: Date()))
                    try? await Task.sleep(for: .seconds(1))
                }
            }
            return
        }
        serviceSession = CLServiceSession(authorization: .whenInUse)
        #if os(iOS)
            backgroundSession = CLBackgroundActivitySession()
        #endif
        updates = Task { [weak self] in
            do {
                for try await update in CLLocationUpdate.liveUpdates(.otherNavigation) {
                    if Task.isCancelled { break }
                    self?.setLocationIssue(Self.issue(from: update))
                    guard let location = update.location, location.horizontalAccuracy >= 0,
                        location.horizontalAccuracy <= 25
                    else { continue }
                    self?.update(
                        Position(
                            latitude: location.coordinate.latitude, longitude: location.coordinate.longitude,
                            at: location.timestamp, speed: location.speed >= 0 ? location.speed : nil,
                            course: location.course >= 0 ? location.course : nil,
                            courseAccuracy: location.courseAccuracy >= 0 ? location.courseAccuracy : nil,
                            accuracy: location.horizontalAccuracy))
                }
            } catch {
                self?.setLocationIssue(.unavailable)
            }
        }
    }

    func stopOwnUpdates() {
        updates?.cancel()
        updates = nil
        serviceSession?.invalidate()
        serviceSession = nil
        #if os(iOS)
            backgroundSession?.invalidate()
            backgroundSession = nil
        #endif
    }

    private func setLocationIssue(_ issue: LocationIssue?) {
        if ownLocationIssue != issue { ownLocationIssue = issue }
    }

    /// A recording's location diagnostics (`LocationSource`), so the MOB surfaces say why
    /// fixes stopped during a session too. Nil when fine or when the recording ends.
    func setRecorderLocationIssue(_ issue: LocationIssue?) {
        if recorderLocationIssue != issue { recorderLocationIssue = issue }
    }

    /// Reads the authorization now, so a denial shows at once rather than after the
    /// first (never-arriving) update.
    private func refreshLocationIssue() {
        if DemoFeed.isEnabled {
            setLocationIssue(Self.demoLocationIssue)
            return
        }
        let manager = CLLocationManager()
        setLocationIssue(Self.issue(status: manager.authorizationStatus, accuracy: manager.accuracyAuthorization))
    }

    nonisolated static func issue(
        status: CLAuthorizationStatus, accuracy: CLAccuracyAuthorization
    ) -> LocationIssue? {
        switch status {
        case .denied: return .denied
        case .restricted: return .restricted
        case .authorizedAlways, .authorizedWhenInUse: return accuracy == .reducedAccuracy ? .reducedAccuracy : nil
        case .notDetermined: return nil
        @unknown default: return nil
        }
    }

    nonisolated static func issue(from update: CLLocationUpdate) -> LocationIssue? {
        if update.authorizationDenied || update.authorizationDeniedGlobally { return .denied }
        if update.authorizationRestricted { return .restricted }
        if update.accuracyLimited { return .reducedAccuracy }
        if update.locationUnavailable { return .unavailable }
        return nil
    }

    /// `-demoLocationIssue <denied|restricted|reducedAccuracy|unavailable>` in a Debug demo
    /// build: own updates behave as if location had that problem.
    nonisolated static var demoLocationIssue: LocationIssue? {
        #if DEBUG
            let arguments = ProcessInfo.processInfo.arguments
            guard let index = arguments.firstIndex(of: "-demoLocationIssue"), index + 1 < arguments.count else {
                return nil
            }
            return LocationIssue(rawValue: arguments[index + 1])
        #else
            return nil
        #endif
    }

    /// CoreLocation's last cached fix, if any (none in demo builds).
    static func cachedSystemPosition() -> Position? {
        guard !DemoFeed.isEnabled, let location = CLLocationManager().location, location.horizontalAccuracy >= 0
        else { return nil }
        return Position(
            latitude: location.coordinate.latitude, longitude: location.coordinate.longitude, at: location.timestamp,
            accuracy: location.horizontalAccuracy)
    }

    // MARK: Storage

    private func setMarks(_ marks: [Mark]) {
        self.marks = marks
        // The mark from the earlier format goes only once the list that replaces it is
        // saved, and before an empty list goes: the app stopping between the two writes
        // neither loses it nor brings it back (#402).
        if marks.isEmpty {
            defaults.removeObject(forKey: Key.legacyMark)
            defaults.removeObject(forKey: Key.marks)
        } else if let data = try? JSONEncoder().encode(marks) {
            defaults.set(data, forKey: Key.marks)
            defaults.removeObject(forKey: Key.legacyMark)
        }
        #if MADEGOOD_VOYAGES
            marksDidChange?()
        #endif
    }

    #if MADEGOOD_VOYAGES
        /// Called after the marks or the cleared ones change, on the main actor (#126): the
        /// watch sends them to the iPhone (`WatchManOverboardLink`), and the iPhone logs them
        /// in the voyage it records (`VoyageRecorder`). One owner per app.
        @ObservationIgnored var marksDidChange: (@MainActor () -> Void)?
    #endif

    private func setAwaiting(_ date: Date?) {
        awaitingFixSince = date
        if date == nil { awaitingUptime = nil }
        if let date {
            defaults.set(date, forKey: Key.awaitingSince)
        } else {
            defaults.removeObject(forKey: Key.awaitingSince)
        }
    }

    private func remember(_ record: Cleared) {
        cleared = Array((cleared.filter { $0 != record } + [record]).suffix(Self.memoryLimit))
        if let data = try? JSONEncoder().encode(cleared) { defaults.set(data, forKey: Key.cleared) }
        #if MADEGOOD_VOYAGES
            marksDidChange?()
        #endif
    }

    private func rememberWatchCleared(_ ids: [UUID]) {
        let known = Set(watchCleared)
        let new = ids.filter { !known.contains($0) }
        if !new.isEmpty {
            // As many as one snapshot can carry (`WatchManOverboardMarks.read`).
            watchCleared = Array((watchCleared + new).suffix(4 * Self.memoryLimit))
            if let data = try? JSONEncoder().encode(watchCleared) { defaults.set(data, forKey: Key.watchCleared) }
        }
        // A refused mark the watch cleared is never offered again, however many clears follow.
        // Also for clears known before: the app may have stopped between the two writes (#402).
        let ids = Set(ids)
        setRefused(refused.filter { $0.mark.id == nil || !ids.contains($0.mark.identity) })
    }

    /// Keeps, of a snapshot's new marks (`candidates`), those still not held: refused at
    /// the limit. Only marks with a real ID.
    private func keep(_ candidates: [Mark], sessionID: UUID, sequence: UInt64) {
        let held = Set(marks.map(\.identity))
        let new = candidates.filter { $0.id != nil && !held.contains($0.identity) }
        let newIDs = Set(new.map(\.identity))
        let kept = refused.filter { !held.contains($0.mark.identity) && !newIDs.contains($0.mark.identity) }
        setRefused(kept + new.map { Refused(mark: $0, sessionID: sessionID, sequence: sequence) })
    }

    /// Offers again the watch marks refused at the limit (`applyMirroredMarks` with
    /// `keepRefused`), after a mark here was cleared. One the phone holds, took before or
    /// cleared, or the watch has cleared since, is not taken (`mirrorUpdate`). Returns
    /// whether it adopted a mark.
    ///
    /// The saved queue changes once, after the marks taken are saved, so the app stopping
    /// at any point loses none (#402). One then both held and queued goes at the next offer.
    @discardableResult
    func retryRefused() -> Bool {
        guard marks.count < Self.markLimit, !refused.isEmpty else { return false }
        var adoptedAny = false
        var kept: [Refused] = []
        for item in refused {
            let result = applyMirroredMarks([item.mark], sessionID: item.sessionID, sequence: item.sequence)
            adoptedAny = adoptedAny || result.adopted
            if !result.refused.isEmpty { kept.append(item) }
        }
        setRefused(kept)
        return adoptedAny
    }

    private func setRefused(_ items: [Refused]) {
        let items = Array(items.suffix(2 * Self.markLimit))
        guard items != refused else { return }
        refused = items
        if items.isEmpty {
            defaults.removeObject(forKey: Key.refused)
        } else if let data = try? JSONEncoder().encode(items) {
            defaults.set(data, forKey: Key.refused)
        }
    }

    /// Keeps the record of every held mark, as a clear on the watch is followed only with
    /// it, and the newest `memoryLimit` of the others: the watch may still send a mark
    /// cleared here so long ago that `cleared` no longer lists it.
    private func rememberAdopted(_ record: Adopted) {
        let held = Set(marks.map(\.identity))
        let records = adopted.filter { $0.markID != record.markID } + [record]
        let others = Set(records.map(\.markID).filter { !held.contains($0) }.suffix(Self.memoryLimit))
        adopted = records.filter { held.contains($0.markID) || others.contains($0.markID) }
        if let data = try? JSONEncoder().encode(adopted) { defaults.set(data, forKey: Key.adopted) }
    }
}
