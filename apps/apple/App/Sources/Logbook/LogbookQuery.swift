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
/// the model never needs today's date.
enum LogbookPeriod: Hashable, Sendable {
    case allTime
    /// The last `n` days including today, as History's rolling presets.
    case lastDays(Int)
    case thisWeek
    case thisMonth
    case thisYear
    case lastMonth
    case lastYear
    /// From the start of month `from` through the end of month `through` (1...12; `through`
    /// before `from` crosses New Year). Without a year, the latest such span that has begun.
    case months(from: Int, through: Int, year: Int?)

    static let presets: [LogbookPeriod] = [.allTime, .lastDays(30), .thisMonth, .thisYear, .lastYear]

    func range(now: Date, calendar: Calendar) -> Range<Date>? {
        func interval(_ component: Calendar.Component, offset: Int = 0) -> Range<Date>? {
            guard let date = calendar.date(byAdding: component, value: offset, to: now),
                let interval = calendar.dateInterval(of: component, for: date)
            else { return nil }
            return interval.start..<interval.end
        }
        switch self {
        case .allTime:
            return nil
        case .lastDays(let days):
            let today = calendar.startOfDay(for: now)
            guard let start = calendar.date(byAdding: .day, value: -(max(days, 1) - 1), to: today),
                let end = calendar.dateInterval(of: .day, for: now)?.end
            else { return nil }
            return start..<end
        case .thisWeek: return interval(.weekOfYear)
        case .thisMonth: return interval(.month)
        case .thisYear: return interval(.year)
        case .lastMonth: return interval(.month, offset: -1)
        case .lastYear: return interval(.year, offset: -1)
        case .months(let from, let through, let year):
            let span = (through - from + 12) % 12 + 1
            func range(startingIn startYear: Int) -> Range<Date>? {
                guard let start = calendar.date(from: DateComponents(year: startYear, month: from, day: 1)),
                    let end = calendar.date(byAdding: .month, value: span, to: start)
                else { return nil }
                return start..<end
            }
            if let year { return range(startingIn: year) }
            // The latest span that has begun: this year's, or last year's if it is still ahead.
            let thisYear = calendar.component(.year, from: now)
            if let current = range(startingIn: thisYear), current.lowerBound <= now { return current }
            return range(startingIn: thisYear - 1)
        }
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

    /// Checks the model's draft field by field. Anything unknown, out of range or not
    /// meaningful together throws, and the app says it can't answer rather than guess.
    init(draft: LogbookQueryDraft) throws(LogbookQueryError) {
        guard draft.answerable else { throw .notAnswerable }
        guard let sport = LogbookSport(draftValue: draft.sport) else { throw .malformed("sport") }
        guard let metric = LogbookMetric(rawValue: draft.metric) else { throw .malformed("metric") }
        guard let aggregation = LogbookAggregation(rawValue: draft.aggregation) else {
            throw .malformed("aggregation")
        }
        guard let kind = LogbookQueryDraft.PeriodKind(rawValue: draft.period) else { throw .malformed("period") }
        let period: LogbookPeriod
        switch kind {
        case .all: period = .allTime
        case .lastDays:
            guard (1...Self.maximumDays).contains(draft.days) else { throw .malformed("days") }
            period = .lastDays(draft.days)
        case .thisWeek: period = .thisWeek
        case .thisMonth: period = .thisMonth
        case .thisYear: period = .thisYear
        case .lastMonth: period = .lastMonth
        case .lastYear: period = .lastYear
        case .months:
            guard (1...12).contains(draft.fromMonth), (1...12).contains(draft.throughMonth) else {
                throw .malformed("months")
            }
            guard draft.year == 0 || (2000...2200).contains(draft.year) else { throw .malformed("year") }
            period = .months(
                from: draft.fromMonth, through: draft.throughMonth, year: draft.year == 0 ? nil : draft.year)
        }
        var filters = LogbookFilters()
        guard draft.minimumDistance.isFinite, draft.minimumDistance >= 0 else { throw .malformed("minimumDistance") }
        if draft.minimumDistance > 0 {
            guard let metres = LogbookQueryDraft.distanceUnits[draft.distanceUnit] else {
                throw .malformed("distanceUnit")
            }
            filters.minimumDistance = draft.minimumDistance * metres
        }
        guard draft.minimumMinutes.isFinite, draft.minimumMinutes >= 0 else { throw .malformed("minimumMinutes") }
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
