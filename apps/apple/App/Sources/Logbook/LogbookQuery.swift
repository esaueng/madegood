import Foundation
import WaterKit

/// A question about the logbook as a structured query (docs/on-device-ai.md). The on-device
/// model only fills in a `LogbookQueryDraft`; `LogbookQuery(draft:)` checks it, and
/// `LogbookExecutor` answers it from History in app code. Values are SI (m, s) throughout.
struct LogbookQuery: Hashable, Sendable {
    var sport: LogbookSport
    var metric: LogbookMetric
    var aggregation: LogbookAggregation
    var period: LogbookPeriod
    var filters = LogbookFilters()

    init(
        sport: LogbookSport = .all, metric: LogbookMetric, aggregation: LogbookAggregation,
        period: LogbookPeriod = .allTime, filters: LogbookFilters = LogbookFilters()
    ) {
        self.sport = sport
        self.metric = metric
        self.aggregation = aggregation
        self.period = period
        self.filters = filters
    }

    /// Whether `aggregation` means something for `metric`: a count needs no metric, and only
    /// amounts that add up (distance, time, maneuvers) have a total.
    static func supports(_ aggregation: LogbookAggregation, of metric: LogbookMetric) -> Bool {
        switch aggregation {
        case .count: metric == .sessions
        case .total: metric.isAdditive
        case .best: metric != .sessions
        case .list: true
        }
    }

    /// The query after the user picks another aggregation on its chip: a count drops the
    /// metric, and anything else needs one, so the closest that fits takes its place.
    func with(aggregation: LogbookAggregation) -> LogbookQuery {
        var query = self
        query.aggregation = aggregation
        if !Self.supports(aggregation, of: metric) {
            query.metric = aggregation == .count ? .sessions : .distance
        }
        return query
    }

    /// The query after the user picks another metric: the aggregation stays when it fits.
    func with(metric: LogbookMetric) -> LogbookQuery {
        var query = self
        query.metric = metric
        if !Self.supports(aggregation, of: metric) {
            query.aggregation = metric == .sessions ? .count : .best
        }
        return query
    }
}

/// Which sessions: one sport, the three paddling sports together, or all.
enum LogbookSport: Hashable, Sendable {
    case all
    case paddling
    case sport(Sport)

    func includes(_ sport: Sport) -> Bool {
        switch self {
        case .all: true
        case .paddling: sport.isPaddling
        case .sport(let only): sport == only
        }
    }

    /// The single sport whose units answers use, if there is one.
    var single: Sport? {
        if case .sport(let sport) = self { return sport }
        return nil
    }

    static var choices: [LogbookSport] { [.all, .paddling] + Sport.allCases.map(LogbookSport.sport) }

    /// The draft's spelling: "any", "paddling" or a sport's raw value.
    var draftValue: String {
        switch self {
        case .all: "any"
        case .paddling: "paddling"
        case .sport(let sport): sport.rawValue
        }
    }

    init?(draftValue: String) {
        switch draftValue {
        case "any": self = .all
        case "paddling": self = .paddling
        default:
            guard let sport = Sport(rawValue: draftValue) else { return nil }
            self = .sport(sport)
        }
    }
}

/// What is measured. Summary metrics come from History's stored summaries; record metrics
/// come from the personal records store (#249) through `LogbookRecordValues`, and until it
/// provides them a question about one is answered with "I can't answer that yet".
enum LogbookMetric: String, CaseIterable, Hashable, Sendable {
    /// The session itself: for counts and lists.
    case sessions
    case distance
    case movingTime
    case elapsed
    case averageSpeed
    case maxSpeed2s
    case maxSpeed10s
    case heartRateAverage
    case heartRateMax
    case tacks
    case gybes
    // Windsurfing speed categories, in the stored summaries.
    case best100m
    case best500m
    case nauticalMile
    case bestHour
    case alpha500
    case best5x10s
    // Personal records (#249): not in the stored summaries.
    case best1km
    case best5km
    case bestUpwindVMG

    enum Kind { case count, distance, duration, speed, heartRate, maneuvers }

    var kind: Kind {
        switch self {
        case .sessions: .count
        case .distance: .distance
        case .movingTime, .elapsed: .duration
        case .heartRateAverage, .heartRateMax: .heartRate
        case .tacks, .gybes: .maneuvers
        case .averageSpeed, .maxSpeed2s, .maxSpeed10s, .best100m, .best500m, .nauticalMile, .bestHour, .alpha500,
            .best5x10s, .best1km, .best5km, .bestUpwindVMG:
            .speed
        }
    }

    var isAdditive: Bool {
        switch kind {
        case .distance, .duration, .maneuvers: true
        case .count, .speed, .heartRate: false
        }
    }

    /// Only in the personal records store (#249), not the stored summaries.
    var isRecord: Bool {
        switch self {
        case .best1km, .best5km, .bestUpwindVMG: true
        default: false
        }
    }

    /// The metric's name in a chip and an answer, lower case: "fastest 10 s".
    var title: String {
        switch self {
        case .sessions: "sessions"
        case .distance: "distance"
        case .movingTime: "moving time"
        case .elapsed: "session time"
        case .averageSpeed: "average speed"
        case .maxSpeed2s: "fastest 2 s"
        case .maxSpeed10s: "fastest 10 s"
        case .heartRateAverage: "average heart rate"
        case .heartRateMax: "maximum heart rate"
        case .tacks: "tacks"
        case .gybes: "gybes"
        case .best100m: "fastest 100 m"
        case .best500m: "fastest 500 m"
        case .nauticalMile: "fastest nautical mile"
        case .bestHour: "fastest hour"
        case .alpha500: "alpha 500"
        case .best5x10s: "5 × 10 s"
        case .best1km: "fastest 1 km"
        case .best5km: "fastest 5 km"
        case .bestUpwindVMG: "best upwind VMG"
        }
    }

    /// The best of it, as a chip reads: "longest distance", "fastest 10 s", "most tacks".
    var bestTitle: String {
        switch self {
        case .distance: "longest distance"
        case .movingTime: "longest moving time"
        case .elapsed: "longest session"
        case .averageSpeed: "best average speed"
        case .heartRateAverage: "highest average heart rate"
        case .heartRateMax: "highest heart rate"
        case .tacks: "most tacks"
        case .gybes: "most gybes"
        default: title
        }
    }
}

enum LogbookAggregation: String, CaseIterable, Hashable, Sendable {
    /// The highest value and the session (or sessions, on a tie) it came from.
    case best
    /// The sum over the sessions.
    case total
    /// How many sessions.
    case count
    /// The sessions, each with its value.
    case list

    var title: String {
        switch self {
        case .best: "Best"
        case .total: "Total"
        case .count: "Count"
        case .list: "List"
        }
    }
}

/// A span of dates, resolved against the local calendar and the current date in app code, so
/// the model never needs today's date. Every bound is the start of its own local day (through
/// `startOfDay` or `dateInterval(of:for:)` on the date it bounds), as History's are: where a
/// daylight-saving change skips midnight, that day starts at 01:00 and the others at 00:00.
enum LogbookPeriod: Hashable, Sendable {
    case allTime
    /// The last `n` days including today, as History's "Last 7 Days" and "Last 30 Days".
    case lastDays(Int)
    case thisWeek
    case thisMonth
    case thisYear
    case lastMonth
    case lastYear
    /// Gregorian months, as the model names them: from the start of month `from` through the
    /// end of month `through` (1...12; `through` before `from` crosses New Year). Without a
    /// year, the latest such span that has begun.
    case months(from: Int, through: Int, year: Int?)
    /// Whole local days from `start`'s through `end`'s, as History's custom dates. Set by the
    /// user, never by the model.
    case dates(start: Date, end: Date)

    static let presets: [LogbookPeriod] = [
        .allTime, .thisWeek, .lastDays(7), .lastDays(30), .thisMonth, .lastMonth, .thisYear, .lastYear,
    ]

    func range(now: Date, calendar: Calendar) -> Range<Date>? {
        /// The calendar period containing the date `offset` periods from now.
        func interval(_ component: Calendar.Component, offset: Int = 0) -> Range<Date>? {
            guard let date = calendar.date(byAdding: component, value: offset, to: now),
                let interval = calendar.dateInterval(of: component, for: date)
            else { return nil }
            return interval.start..<interval.end
        }
        switch self {
        case .allTime: return nil
        case .lastDays(let days): return HistoryDates.lastDays(days, on: now, calendar: calendar)
        // The periods Siri and Shortcuts also ask about, resolved by the same code.
        case .thisWeek: return SessionPeriod.thisWeek.range(on: now, calendar: calendar)
        case .thisMonth: return SessionPeriod.thisMonth.range(on: now, calendar: calendar)
        case .thisYear: return SessionPeriod.thisYear.range(on: now, calendar: calendar)
        case .lastMonth: return SessionPeriod.lastMonth.range(on: now, calendar: calendar)
        case .lastYear: return interval(.year, offset: -1)
        case .dates(let start, let end): return HistoryDates.days(from: start, through: end, calendar: calendar)
        case .months(let from, let through, let year):
            let gregorian = Self.gregorian(matching: calendar)
            func range(startingIn startYear: Int) -> Range<Date>? {
                guard let first = Self.month(from, of: startYear, in: gregorian),
                    let last = Self.month(through, of: through < from ? startYear + 1 : startYear, in: gregorian)
                else { return nil }
                return first.start..<last.end
            }
            if let year { return range(startingIn: year) }
            // The latest span that has begun: this year's, or last year's if it is still ahead.
            let thisYear = gregorian.component(.year, from: now)
            if let current = range(startingIn: thisYear), current.lowerBound <= now { return current }
            return range(startingIn: thisYear - 1)
        }
    }

    /// The Gregorian calendar in `calendar`'s time zone and locale: model-given months and years
    /// are Gregorian whatever calendar the iPhone uses (in the Buddhist calendar, year 2025 is
    /// 1482 CE).
    static func gregorian(matching calendar: Calendar) -> Calendar {
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        gregorian.locale = calendar.locale
        return gregorian
    }

    /// A Gregorian month, from the start of its first day to the start of the next month's.
    static func month(_ month: Int, of year: Int, in gregorian: Calendar) -> DateInterval? {
        // Mid-month, so the month found never depends on where its first day starts.
        guard let middle = gregorian.date(from: DateComponents(year: year, month: month, day: 15, hour: 12)) else {
            return nil
        }
        return gregorian.dateInterval(of: .month, for: middle)
    }
}

/// Sessions must reach these to count; nil leaves a filter off.
struct LogbookFilters: Hashable, Sendable {
    /// m.
    var minimumDistance: Double?
    /// s.
    var minimumMovingTime: Double?

    var isEmpty: Bool { minimumDistance == nil && minimumMovingTime == nil }
}

/// What the model fills in for a question: plain strings and numbers, so this type and its
/// check need no FoundationModels and can be tested with any values, including malformed
/// ones. The on-device model's `@Generable` type mirrors it.
struct LogbookQueryDraft: Hashable, Sendable {
    /// False when the question is not about the logbook's sessions or asks for something the
    /// query can't express.
    var answerable: Bool
    /// "any", "paddling", or a `Sport` raw value.
    var sport: String
    /// A `LogbookMetric` raw value.
    var metric: String
    /// A `LogbookAggregation` raw value.
    var aggregation: String
    /// One of `PeriodKind`'s raw values.
    var period: String
    /// For "lastDays".
    var days: Int = 0
    /// For "months": 1...12, and the year or 0 for the latest.
    var fromMonth: Int = 0
    var throughMonth: Int = 0
    var year: Int = 0
    /// 0 for none; in `distanceUnit`.
    var minimumDistance: Double = 0
    /// "km", "m", "mi" or "nm".
    var distanceUnit: String = "km"
    /// 0 for none.
    var minimumMinutes: Double = 0

    enum PeriodKind: String, CaseIterable {
        case all, lastDays, thisWeek, thisMonth, thisYear, lastMonth, lastYear, months
    }

    /// The ranges guided generation allows each number, and the check enforces them again, so a
    /// draft from anywhere can't carry a value the app would overflow on.
    enum Limits {
        static let days = 0...LogbookQuery.maximumDays
        static let month = 0...12
        static let year = 0...2200
        /// In `distanceUnit`.
        static let minimumDistance = 0.0...100_000.0
        static let minimumMinutes = 0.0...10_000.0
    }

    static let distanceUnits: [String: Double] = ["km": 1000, "m": 1, "mi": 1609.344, "nm": 1852]
}

enum LogbookQueryError: Error, Equatable {
    /// The model said the question isn't one the logbook can answer.
    case notAnswerable
    /// A field the check doesn't accept: an unknown name or a number out of range.
    case malformed(String)
    /// Valid fields that don't make a question together, such as a total of speeds.
    case unsupportedCombination
}

extension LogbookQuery {
    /// Longest look-back for "the last n days", about ten years.
    static let maximumDays = 3660

    /// The latest Gregorian year a question can name: this one. A logbook has no sessions in a
    /// year still ahead, and the model never sees today's date to know which year that is.
    static func latestYear(now: Date, calendar: Calendar) -> Int {
        LogbookPeriod.gregorian(matching: calendar).component(.year, from: now)
    }

    /// Checks the model's draft field by field. Anything unknown, out of range or not
    /// meaningful together throws, and the app says it can't answer rather than guess. Years
    /// run from 2000 through `latestYear`, as the period editor offers them.
    init(draft: LogbookQueryDraft, latestYear: Int) throws(LogbookQueryError) {
        guard draft.answerable else { throw .notAnswerable }
        guard let sport = LogbookSport(draftValue: draft.sport) else { throw .malformed("sport") }
        guard let metric = LogbookMetric(rawValue: draft.metric) else { throw .malformed("metric") }
        guard let aggregation = LogbookAggregation(rawValue: draft.aggregation) else {
            throw .malformed("aggregation")
        }
        guard let kind = LogbookQueryDraft.PeriodKind(rawValue: draft.period) else { throw .malformed("period") }
        // Every number within its generation range, used or not, so nothing out of range is
        // ever carried along. `contains` is false for NaN and infinity.
        typealias Limits = LogbookQueryDraft.Limits
        guard Limits.days.contains(draft.days) else { throw .malformed("days") }
        guard Limits.month.contains(draft.fromMonth), Limits.month.contains(draft.throughMonth) else {
            throw .malformed("months")
        }
        guard Limits.year.contains(draft.year) else { throw .malformed("year") }
        guard Limits.minimumDistance.contains(draft.minimumDistance) else { throw .malformed("minimumDistance") }
        guard Limits.minimumMinutes.contains(draft.minimumMinutes) else { throw .malformed("minimumMinutes") }
        let period: LogbookPeriod
        switch kind {
        case .all: period = .allTime
        case .lastDays:
            guard draft.days >= 1 else { throw .malformed("days") }
            period = .lastDays(draft.days)
        case .thisWeek: period = .thisWeek
        case .thisMonth: period = .thisMonth
        case .thisYear: period = .thisYear
        case .lastMonth: period = .lastMonth
        case .lastYear: period = .lastYear
        case .months:
            guard draft.fromMonth >= 1, draft.throughMonth >= 1 else { throw .malformed("months") }
            // Compared bound by bound: a clock before 2000 must reject, never build an
            // inverted range.
            guard draft.year == 0 || (draft.year >= LogbookPeriodEditor.earliestYear && draft.year <= latestYear)
            else { throw .malformed("year") }
            period = .months(
                from: draft.fromMonth, through: draft.throughMonth, year: draft.year == 0 ? nil : draft.year)
        }
        var filters = LogbookFilters()
        if draft.minimumDistance > 0 {
            guard let meters = LogbookQueryDraft.distanceUnits[draft.distanceUnit] else {
                throw .malformed("distanceUnit")
            }
            filters.minimumDistance = draft.minimumDistance * meters
        }
        if draft.minimumMinutes > 0 { filters.minimumMovingTime = draft.minimumMinutes * 60 }
        // A count of something other than sessions ("how many tacks") is a total, if it adds up.
        var resolvedAggregation = aggregation
        if aggregation == .count, metric != .sessions {
            guard metric.kind == .maneuvers else { throw .unsupportedCombination }
            resolvedAggregation = .total
        }
        guard Self.supports(resolvedAggregation, of: metric) else { throw .unsupportedCombination }
        self.init(sport: sport, metric: metric, aggregation: resolvedAggregation, period: period, filters: filters)
    }
}
