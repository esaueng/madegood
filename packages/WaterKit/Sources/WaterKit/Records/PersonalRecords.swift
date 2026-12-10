import Foundation

// Personal records (docs/metrics.md "Personal records"): each sport's best values over the
// sessions in History, from the same analysis session detail shows. They are personal
// bests, not certified records. The iPhone computes them from its library and sends their
// values to the watch; during a session both devices compare the live running bests with
// them (`PersonalRecordWatch`).

/// What a record measures. Raw values are a contract with the watch (the records snapshot
/// in the application context); never change an existing one.
public enum PersonalRecordKind: String, Sendable, Hashable, CaseIterable, Codable {
    /// Moving time, s. Every sport.
    case longestTime = "movingTime"
    /// Distance, m. Every sport.
    case longestDistance = "distance"
    /// Paddling: the fastest 500 m, 1 km and 5 km, s (lower is better).
    case paddle500m
    case paddle1km
    case paddle5km
    /// Windsurfing: the speed categories, m/s (docs/metrics.md "Windsurf speed categories").
    case speed2s
    case speed10s
    case speed5x10s
    case speed100m
    case speed500m
    case speedNauticalMile
    case speed1h
    case alpha500
    /// Sailing: mean upwind VMG over a session, m/s. Only sessions whose wind side is known
    /// from a direction the user entered have one.
    case upwindVMG

    /// The kinds a sport keeps, in the order the records page and a cue list them.
    public static func kinds(for sport: Sport) -> [Self] {
        let shared: [Self] = [.longestTime, .longestDistance]
        switch sport {
        case .kayak, .canoe, .sup: return [.paddle500m, .paddle1km, .paddle5km] + shared
        case .windsurfing:
            return [
                .speed2s, .speed10s, .speed5x10s, .speed100m, .speed500m, .speedNauticalMile, .speed1h, .alpha500,
            ] + shared
        case .sailing: return [.upwindVMG] + shared
        case .motorboating: return shared
        }
    }

    /// Times: the lowest is the best. Everything else: the highest.
    public var lowerIsBetter: Bool {
        switch self {
        case .paddle500m, .paddle1km, .paddle5km: true
        default: false
        }
    }

    /// The distance a paddling time is over, m.
    public var paddlingDistance: Double? {
        switch self {
        case .paddle500m: 500
        case .paddle1km: 1000
        case .paddle5km: 5000
        default: nil
        }
    }

    /// Whether the value is a speed, m/s.
    public var isSpeed: Bool {
        switch self {
        case .speed2s, .speed10s, .speed5x10s, .speed100m, .speed500m, .speedNauticalMile, .speed1h, .alpha500,
            .upwindVMG:
            true
        case .longestTime, .longestDistance, .paddle500m, .paddle1km, .paddle5km: false
        }
    }

    /// Relative margin within which two values are the same (one span summed twice): a
    /// record is only beaten by more than this.
    static let rounding = 1e-9

    /// Whether `value` is a better record than `other`.
    public func isBetter(_ value: Double, than other: Double) -> Bool {
        guard value.isFinite, other.isFinite else { return false }
        let margin = Self.rounding * max(1, abs(other))
        return lowerIsBetter ? value < other - margin : value > other + margin
    }

    /// Whether `value` is strictly better than `other`, with no tolerance: what the live
    /// history counts as an improvement, so that every value `isBetter` than a record is in it.
    func improves(_ value: Double, on other: Double) -> Bool {
        lowerIsBetter ? value < other : value > other
    }

    /// Whether `value` can be a record: finite and positive.
    func isValid(_ value: Double) -> Bool { value.isFinite && value > 0 }
}

/// One session's record values, SI. Only valid values of the session's sport's kinds are kept.
public struct PersonalRecordSession: Sendable, Hashable {
    public var sessionId: UUID
    public var sport: Sport
    /// When the recording started, unix time, s.
    public var startedAt: Double
    public var values: [PersonalRecordKind: Double]

    public init(sessionId: UUID, sport: Sport, startedAt: Double, values: [PersonalRecordKind: Double]) {
        self.sessionId = sessionId
        self.sport = sport
        self.startedAt = startedAt
        let kinds = Set(PersonalRecordKind.kinds(for: sport))
        self.values = values.filter { kinds.contains($0.key) && $0.key.isValid($0.value) }
    }

    /// The values a session's analysis holds: what session detail shows for it.
    /// `upwindVMG` is the session's sailing analysis with the user's wind direction (nil
    /// without one: the side is unknown).
    public init(sessionId: UUID, sport: Sport, startedAt: Double, metrics: LiveMetrics, upwindVMG: Double? = nil) {
        self.init(
            sessionId: sessionId, sport: sport, startedAt: startedAt,
            values: Self.values(sport: sport, metrics: metrics, upwindVMG: upwindVMG))
    }

    /// Every record value in `metrics` for `sport`, before validation.
    public static func values(sport: Sport, metrics: LiveMetrics, upwindVMG: Double? = nil)
        -> [PersonalRecordKind: Double]
    {
        var values: [PersonalRecordKind: Double] = [
            .longestTime: metrics.movingTime, .longestDistance: metrics.distance,
        ]
        switch sport {
        case .kayak, .canoe, .sup:
            values[.paddle500m] = metrics.paddlingBests?.best500m?.time
            values[.paddle1km] = metrics.paddlingBests?.best1km?.time
            values[.paddle5km] = metrics.paddlingBests?.best5km?.time
        case .windsurfing:
            // The 2 s and 10 s categories are the session's max speeds.
            values[.speed2s] = metrics.maxSpeed2s
            values[.speed10s] = metrics.maxSpeed10s
            let categories = metrics.speedCategories
            values[.speed5x10s] = categories?.best5x10s
            values[.speed100m] = categories?.best100m?.speed
            values[.speed500m] = categories?.best500m?.speed
            values[.speedNauticalMile] = categories?.nauticalMile?.speed
            values[.speed1h] = categories?.hour?.speed
            values[.alpha500] = categories?.alpha500?.speed
        case .sailing:
            values[.upwindVMG] = upwindVMG
        case .motorboating:
            break
        }
        return values
    }
}

/// A record: the best value of one kind and the session that set it.
public struct PersonalRecord: Sendable, Hashable {
    public var kind: PersonalRecordKind
    public var value: Double
    public var sessionId: UUID
    /// The session's start, unix time, s.
    public var startedAt: Double

    public init(kind: PersonalRecordKind, value: Double, sessionId: UUID, startedAt: Double) {
        self.kind = kind
        self.value = value
        self.sessionId = sessionId
        self.startedAt = startedAt
    }
}

/// Every sport's records over a set of sessions.
public struct PersonalRecords: Sendable, Hashable {
    public private(set) var records: [Sport: [PersonalRecordKind: PersonalRecord]] = [:]

    public init() {}

    /// The records over `sessions`: for each sport and kind, the best value. A tie keeps the
    /// session that set it first (the earlier start; at the same start, the lower ID), so a
    /// record moves only when it is beaten. Recomputing after a session is deleted or
    /// restored therefore gives the next best, or the record back.
    public init(_ sessions: [PersonalRecordSession]) {
        let ordered = sessions.sorted {
            $0.startedAt != $1.startedAt ? $0.startedAt < $1.startedAt : $0.sessionId.uuidString < $1.sessionId.uuidString
        }
        for session in ordered where session.startedAt.isFinite {
            for kind in PersonalRecordKind.kinds(for: session.sport) {
                guard let value = session.values[kind] else { continue }
                if let current = records[session.sport]?[kind], !kind.isBetter(value, than: current.value) { continue }
                records[session.sport, default: [:]][kind] = PersonalRecord(
                    kind: kind, value: value, sessionId: session.sessionId, startedAt: session.startedAt)
            }
        }
    }

    public func record(_ kind: PersonalRecordKind, sport: Sport) -> PersonalRecord? {
        records[sport]?[kind]
    }

    /// The record values of one sport, for `PersonalRecordWatch`.
    public func values(for sport: Sport) -> [PersonalRecordKind: Double] {
        (records[sport] ?? [:]).mapValues(\.value)
    }
}

// MARK: - The watch's copy

/// The record values one device sends the other (the iPhone to the watch, in its
/// application context), as a property list. Only what a live alert needs: each sport's
/// record values, and which recent sessions they include, so a session recorded on the
/// device that has not reached the iPhone yet still counts there (`effective`).
///
/// Readers ignore sports and kinds they do not know, and a newer `version` as a whole, so
/// an older watch never misreads a newer iPhone's records: it just has none to beat.
public struct PersonalRecordsSnapshot: Sendable, Hashable {
    public static let currentVersion = 1
    /// Recent sessions are those that started within this long before `computedAt`, s.
    public static let recentWindow: Double = 30 * 86_400
    /// At most this many recent session IDs are sent (the newest).
    public static let maxRecentSessions = 300

    public var values: [Sport: [PersonalRecordKind: Double]]
    /// Sessions included in `values` that started within `recentWindow` of `computedAt`.
    public var recentSessions: Set<UUID>
    /// When the iPhone computed them, unix time, s.
    public var computedAt: Double

    public init(values: [Sport: [PersonalRecordKind: Double]], recentSessions: Set<UUID>, computedAt: Double) {
        self.values = values
        self.recentSessions = recentSessions
        self.computedAt = computedAt
    }

    /// The snapshot of `records` over `sessions`, computed at `now`.
    public init(records: PersonalRecords, sessions: [PersonalRecordSession], now: Double) {
        values = records.records.mapValues { $0.mapValues(\.value) }
        let recent = sessions.filter { now - $0.startedAt <= Self.recentWindow }
            .sorted { $0.startedAt > $1.startedAt }
            .prefix(Self.maxRecentSessions)
        recentSessions = Set(recent.map(\.sessionId))
        computedAt = now
    }

    private enum Key {
        static let version = "version"
        static let values = "records"
        static let recent = "recent"
        static let computedAt = "computedAt"
    }

    /// Property-list form, for an application context or UserDefaults.
    public var propertyList: [String: Any] {
        var records: [String: [String: Double]] = [:]
        for (sport, kinds) in values {
            records[sport.rawValue] = Dictionary(uniqueKeysWithValues: kinds.map { ($0.key.rawValue, $0.value) })
        }
        return [
            Key.version: Self.currentVersion, Key.values: records,
            Key.recent: recentSessions.map { $0.uuidString.lowercased() }.sorted(), Key.computedAt: computedAt,
        ]
    }

    /// Reads a property list from `propertyList`; nil when it is missing, malformed or from a
    /// newer version. Unknown sports and kinds, and invalid values, are left out.
    public init?(propertyList: Any?) {
        guard let plist = propertyList as? [String: Any],
            let version = SportSettings.number(plist[Key.version]), version == Double(Self.currentVersion),
            let records = plist[Key.values] as? [String: Any],
            let computedAt = SportSettings.number(plist[Key.computedAt]), computedAt.isFinite
        else { return nil }
        var values: [Sport: [PersonalRecordKind: Double]] = [:]
        for (sportName, kinds) in records {
            guard let sport = Sport(rawValue: sportName), let kinds = kinds as? [String: Any] else { continue }
            let known = Set(PersonalRecordKind.kinds(for: sport))
            for (kindName, raw) in kinds {
                guard let kind = PersonalRecordKind(rawValue: kindName), known.contains(kind),
                    let value = SportSettings.number(raw), kind.isValid(value)
                else { continue }
                values[sport, default: [:]][kind] = value
            }
        }
        let recent = (plist[Key.recent] as? [Any] ?? []).compactMap { ($0 as? String).flatMap(UUID.init) }
        self.init(values: values, recentSessions: Set(recent), computedAt: computedAt)
    }

    /// The records a live session on this device compares with: these values, made better by
    /// the device's own recent sessions the iPhone had not included when it computed them
    /// (one just recorded on the watch, not yet transferred). A session can only raise a
    /// record here, never lower one, so a stale copy can miss a record but never announce a
    /// false one. Without a snapshot there are no records, and nothing is announced.
    public static func effective(
        _ snapshot: PersonalRecordsSnapshot?, local: [PersonalRecordSession], sport: Sport
    ) -> [PersonalRecordKind: Double] {
        guard let snapshot else { return [:] }
        var values = snapshot.values[sport] ?? [:]
        for session in local where session.sport == sport && !snapshot.recentSessions.contains(session.sessionId) {
            for (kind, value) in session.values {
                if let current = values[kind], !kind.isBetter(value, than: current) { continue }
                values[kind] = value
            }
        }
        return values
    }

    /// `local` without the sessions this snapshot includes, nor those older than
    /// `recentWindow` at `now`: what a device still needs to keep.
    public static func pruned(
        _ local: [PersonalRecordSession], snapshot: PersonalRecordsSnapshot?, now: Double
    ) -> [PersonalRecordSession] {
        local.filter { session in
            now - session.startedAt <= recentWindow && !(snapshot?.recentSessions.contains(session.sessionId) ?? false)
        }
    }
}

extension PersonalRecordSession {
    private enum Key {
        static let id = "id"
        static let sport = "sport"
        static let startedAt = "startedAt"
        static let values = "values"
    }

    /// Property-list form, for the device's own recent sessions in UserDefaults.
    public var propertyList: [String: Any] {
        [
            Key.id: sessionId.uuidString.lowercased(), Key.sport: sport.rawValue, Key.startedAt: startedAt,
            Key.values: Dictionary(uniqueKeysWithValues: values.map { ($0.key.rawValue, $0.value) }),
        ]
    }

    public init?(propertyList: Any?) {
        guard let plist = propertyList as? [String: Any],
            let id = (plist[Key.id] as? String).flatMap(UUID.init),
            let sport = (plist[Key.sport] as? String).flatMap(Sport.init),
            let startedAt = SportSettings.number(plist[Key.startedAt]), startedAt.isFinite,
            let raw = plist[Key.values] as? [String: Any]
        else { return nil }
        var values: [PersonalRecordKind: Double] = [:]
        for (name, value) in raw {
            if let kind = PersonalRecordKind(rawValue: name), let number = SportSettings.number(value) {
                values[kind] = number
            }
        }
        self.init(sessionId: id, sport: sport, startedAt: startedAt, values: values)
    }
}

// MARK: - Live alert

/// Records beaten during a session, announced together.
public struct PersonalRecordAlert: Sendable, Hashable {
    /// In `PersonalRecordKind.kinds(for:)` order.
    public var kinds: [PersonalRecordKind]
    /// The live values that beat them, SI.
    public var values: [PersonalRecordKind: Double]

    public init(kinds: [PersonalRecordKind], values: [PersonalRecordKind: Double]) {
        self.kinds = kinds
        self.values = values
    }
}

/// Watches one session's running bests against the stored records (docs/metrics.md
/// "Personal records", "New record alert"). Feed it every engine snapshot, from the start
/// of the session, whether or not there are records yet.
///
/// - Only a kind with a record can be beaten: with no records (none sent yet, or the
///   sport's first session) nothing is announced. `replaceRecords` takes newer ones
///   mid-session (the iPhone sent a record set since), so a stale one never counts.
/// - Each kind keeps where its value improved (any strict improvement) in **data time**,
///   never when the watch saw it, which a delayed fix or a resume dated back puts later. A
///   value is only ever known to have improved within an interval: within the step that
///   added the moving time or distance (`LiveMetrics.credited`, each step of a resume dated
///   back at its own), or, for a best, between the previous fix and the fix that revealed
///   it (its span or window can end anywhere in between, and the first span to beat a
///   record need not be the fastest). A value that improved while the live value was
///   missing, or that no step accounts for, improved at an unknown time.
/// - A rollback (a pause dated back, a vehicle leg, a portage) only lowers them: those
///   after the value it rolled back to are lowered to it, the first keeping an interval
///   that covers its whole step and the time rolled back to. A record's **crossing** is
///   the interval of the first of them that beats it (reaching back as far as any later
///   one does), so it is known for any record, including one that arrives or changes
///   mid-session; a rollback that still beats the record leaves it where it was, and one
///   that no longer does lets a later crossing count afresh.
/// - A kind is announced once its settled value beats the record (`LiveMetrics.settled`):
///   a rollback can no longer take it back, so an alert can come up to about a minute
///   after the crossing.
/// - **Safety first.** While something more important owns the user's attention
///   (`suppressed`), and for `minimumGap` after the first update at which it no longer does,
///   nothing is announced. A record whose crossing touches such a window anywhere, or whose
///   crossing cannot be placed, is dropped for good, not announced later; one crossed
///   wholly before the window began is announced after it. Dropping is always safe; a late
///   alert is not.
/// - Each kind is announced at most once a session.
/// - Alerts are at least `minimumGap` apart; kinds settled in between wait and are announced
///   together at the next one.
/// - Nothing is announced once the engine has finished.
public struct PersonalRecordWatch: Sendable {
    /// Seconds of session time between two alerts, and after a safety alert clears.
    public static let minimumGap = 30.0

    public let sport: Sport
    public private(set) var records: [PersonalRecordKind: Double]
    /// Kinds announced this session.
    public private(set) var announced: Set<PersonalRecordKind> = []
    /// Each kind's value where it improved, oldest first, each strictly better than the one
    /// before, as lowered by later rollbacks; their intervals start no later than any after.
    private var improvements: [PersonalRecordKind: [Improvement]] = [:]
    /// Kinds whose live value went missing after it was seen, without a rollback that took
    /// it back: what happened before it is seen again is unknown.
    private var unseen: Set<PersonalRecordKind> = []
    /// The record each kind was dropped against (settled past it, its crossing under a safety
    /// alert or unknown): never announced against it later.
    private var dropped: [PersonalRecordKind: Double] = [:]
    /// Spans of session time in which a crossing is dropped: from the first update at which
    /// something more important owned attention to `minimumGap` after the first at which it
    /// no longer did (nil while it still does).
    private var safety: [(start: Double, cleared: Double?)] = []
    private var lastAlertAt: Double?
    /// The latest fix seen at the last update: a best that improves now did so after it.
    private var lastFix: Double?

    /// A value and the data-time interval in which it was first reached (`from` to `t`);
    /// `known` is false when that is unknown.
    struct Improvement: Sendable, Equatable {
        var from: Double
        var t: Double
        var value: Double
        var known: Bool
    }

    public init(sport: Sport, records: [PersonalRecordKind: Double]) {
        self.sport = sport
        self.records = [:]
        replaceRecords(records)
    }

    /// Whether any record can be beaten.
    public var isEmpty: Bool { records.isEmpty }

    /// Takes the records as they are now (the iPhone may have sent newer ones). Their
    /// crossings come from the session's history, whenever they arrive.
    public mutating func replaceRecords(_ new: [PersonalRecordKind: Double]) {
        let kinds = Set(PersonalRecordKind.kinds(for: sport))
        records = new.filter { kinds.contains($0.key) && $0.key.isValid($0.value) }
    }

    /// The records `metrics` settled past that have not been announced, when an alert may
    /// play now. `suppressed` is asked at every update: whether something more important
    /// owns the user's attention now.
    public mutating func update(_ metrics: LiveMetrics, suppressed: () -> Bool = { false }) -> PersonalRecordAlert? {
        guard !metrics.isFinished, metrics.elapsed.isFinite else { return nil }
        let now = metrics.elapsed
        if suppressed() {
            if safety.last.map({ $0.cleared != nil }) ?? true { safety.append((now, nil)) }
        } else if let last = safety.last, last.cleared == nil {
            safety[safety.count - 1].cleared = now
        }
        note(metrics)
        guard !records.isEmpty else { return nil }
        let settled = Self.settledValues(sport: sport, metrics: metrics)
        var kinds: [PersonalRecordKind] = []
        var values: [PersonalRecordKind: Double] = [:]
        for kind in PersonalRecordKind.kinds(for: sport) where !announced.contains(kind) {
            guard let record = records[kind], dropped[kind] != record, let value = settled[kind], kind.isValid(value),
                kind.isBetter(value, than: record)
            else { continue }
            // Settled, so its crossing is final: one under a safety alert, or at a time the
            // history cannot tell, drops it for good.
            guard let crossing = crossing(of: kind, record: record), crossing.known,
                !isUnderSafety(crossing.from...crossing.t)
            else {
                dropped[kind] = record
                continue
            }
            kinds.append(kind)
            values[kind] = value
        }
        guard !kinds.isEmpty, !isQuiet(at: now) else { return nil }
        if let last = lastAlertAt, now - last < Self.minimumGap, now >= last { return nil }
        announced.formUnion(kinds)
        lastAlertAt = now
        return PersonalRecordAlert(kinds: kinds, values: values)
    }

    /// Adds what improved, where it did in data time; lowers what a rollback took back.
    ///
    /// The history is the running best of the corrected value timeline: every value where it
    /// was reached, lowered by each later rollback to the value it rolled back to. A rollback
    /// to `value` therefore lowers every later improvement to `value` and keeps the first of
    /// them only if it still improves on the one before: the crossing of any record `value`
    /// still beats stays where it was. An improvement is any strict one, with no tolerance,
    /// so the crossing of a record (`isBetter`) is where the first value that beat it was
    /// reached.
    private mutating func note(_ metrics: LiveMetrics) {
        let live = PersonalRecordSession.values(sport: sport, metrics: metrics)
        let rolledBack = metrics.rolledBackTo != nil
        // The live totals missing once seen, with no rollback: nothing live was seen, so
        // even a kind not seen yet (no 500 m yet) may have improved meanwhile.
        if !(live[.longestTime].map(PersonalRecordKind.longestTime.isValid) ?? false), !rolledBack,
            improvements[.longestTime] != nil
        {
            unseen.formUnion(PersonalRecordKind.kinds(for: sport))
        }
        // A best that improves now did so after the fix seen last time, or within a step
        // this sample credited (a resume dated back), and by the latest fix.
        let revealedBy = metrics.latestFixTime
        let since = min(lastFix ?? revealedBy ?? 0, metrics.credited.map(\.from).min() ?? .infinity)
        for kind in PersonalRecordKind.kinds(for: sport) {
            guard let value = live[kind], kind.isValid(value) else {
                // Not yet seen (no moving time or 500 m yet): its first value is placed as
                // any other. Taken back by a rollback (no 500 m since): the session as it
                // stands never had it. Otherwise it is missing: what happened meanwhile is
                // unknown.
                if improvements[kind] != nil {
                    if rolledBack { improvements[kind] = nil } else { unseen.insert(kind) }
                }
                continue
            }
            // Moved out and back so it is never copied: the totals improve at every fix.
            var list = improvements.removeValue(forKey: kind) ?? []
            var known = true
            if unseen.remove(kind) != nil {
                // Seen again after it went missing: a rollback meanwhile may have lowered any
                // of it by an unknown amount, and what improved meanwhile improved at an
                // unknown time. No crossing so far, nor the next, can be placed.
                for index in list.indices { list[index].known = false }
                known = false
            }
            let rollback = metrics.rolledBackTo
            switch kind {
            case .longestTime, .longestDistance:
                for step in metrics.credited {
                    let total = kind == .longestTime ? step.movingTime : step.distance
                    guard kind.isValid(total) else { continue }
                    if Self.observe(kind, total, from: step.from, to: step.t, known: known, rollback: rollback, in: &list) {
                        known = true
                    }
                }
                // Anything the steps do not account for has no data time.
                Self.observe(
                    kind, value, from: since, to: metrics.elapsed, known: false, rollback: rollback, in: &list)
            default:
                Self.observe(
                    kind, value, from: since, to: revealedBy ?? metrics.elapsed, known: known && revealedBy != nil,
                    rollback: rollback, in: &list)
            }
            improvements[kind] = list
        }
        if let revealedBy { lastFix = max(lastFix ?? revealedBy, revealedBy) }
    }

    /// Adds `value`, reached between data times `from` and `t`, if it improves on the
    /// history, or lowers the history to it if it is worse (a rollback to data time
    /// `rollback`). Returns whether it was an improvement.
    @discardableResult
    private static func observe(
        _ kind: PersonalRecordKind, _ value: Double, from: Double, to t: Double, known: Bool, rollback: Double?,
        in list: inout [Improvement]
    ) -> Bool {
        // The first improvement strictly better than `value`: the list is strictly ordered,
        // so a binary search.
        var low = 0
        var high = list.count
        while low < high {
            let middle = (low + high) / 2
            if kind.improves(list[middle].value, on: value) { high = middle } else { low = middle + 1 }
        }
        if low < list.count {
            // A rollback: lower the improvements it took back to `value`. The first one kept
            // was reached within its own step or at the time rolled back to, whichever
            // reaches wider.
            if low == 0 || kind.improves(value, on: list[low - 1].value) {
                list[low].value = value
                if let rollback {
                    list[low].from = min(list[low].from, rollback)
                    list[low].t = max(list[low].t, rollback)
                }
                list.removeSubrange((low + 1)...)
                reachBack(to: list[low].from, in: &list)
            } else {
                list.removeSubrange(low...)
            }
            return false
        }
        guard list.last.map({ kind.improves(value, on: $0.value) }) ?? true else { return false }
        let known = known && from.isFinite && t.isFinite
        list.append(Improvement(from: min(from, t), t: t, value: value, known: known))
        reachBack(to: min(from, t), in: &list)
        return true
    }

    /// A better value reached as early as `from`: a record the ones before it beat may have
    /// been beaten that early too, so their intervals start no later.
    private static func reachBack(to from: Double, in list: inout [Improvement]) {
        var index = list.count - 2
        while index >= 0, list[index].from > from {
            list[index].from = from
            index -= 1
        }
    }

    /// The first standing improvement of `kind` that beats `record`.
    func crossing(of kind: PersonalRecordKind, record: Double) -> Improvement? {
        guard let list = improvements[kind] else { return nil }
        var low = 0
        var high = list.count
        while low < high {
            let middle = (low + high) / 2
            if kind.isBetter(list[middle].value, than: record) { high = middle } else { low = middle + 1 }
        }
        return low < list.count ? list[low] : nil
    }

    /// Something more important owns attention, or cleared less than `minimumGap` ago.
    private func isQuiet(at time: Double) -> Bool {
        guard let last = safety.last else { return false }
        guard let cleared = last.cleared else { return true }
        return time < cleared + Self.minimumGap
    }

    /// Whether a crossing within data times `interval` may fall in a safety window.
    private func isUnderSafety(_ interval: ClosedRange<Double>) -> Bool {
        safety.contains { window in
            window.start <= interval.upperBound
                && interval.lowerBound < (window.cleared.map { $0 + Self.minimumGap } ?? .infinity)
        }
    }

    /// The record values of `metrics` that no rollback can take back: settled moving time and
    /// distance, the settled paddling bests, and speeds (no sport with speed records rolls
    /// its speeds back).
    static func settledValues(sport: Sport, metrics: LiveMetrics) -> [PersonalRecordKind: Double] {
        var values = PersonalRecordSession.values(sport: sport, metrics: metrics)
        guard let settled = metrics.settled else {
            return values.filter { $0.key.isSpeed }
        }
        values[.longestTime] = settled.movingTime
        values[.longestDistance] = settled.distance
        let bests = settled.paddlingBests
        for (kind, best) in [
            (PersonalRecordKind.paddle500m, bests?.best500m), (.paddle1km, bests?.best1km), (.paddle5km, bests?.best5km),
        ] {
            values[kind] = best?.time
        }
        return values
    }
}
