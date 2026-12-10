import Foundation
import WaterKit

/// One part of the interpreted query, shown as a chip the user can change, so a misread
/// question is visible: "SUP" · "fastest 1 km" · "Sep–Nov".
struct LogbookChip: Hashable, Sendable {
    enum Kind: String, Hashable, Sendable {
        case sport, measure, period, minimumDistance, minimumMovingTime
    }

    var kind: Kind
    var title: String
}

/// The words for queries and answers. Values arrive SI and are converted here, at display.
enum LogbookText {
    static func chips(for query: LogbookQuery, display: LiveDisplay, calendar: Calendar) -> [LogbookChip] {
        var chips = [
            LogbookChip(kind: .sport, title: sport(query.sport)),
            LogbookChip(kind: .measure, title: measure(query)),
            LogbookChip(kind: .period, title: period(query.period, calendar: calendar)),
        ]
        if let distance = query.filters.minimumDistance {
            chips.append(LogbookChip(kind: .minimumDistance, title: "at least \(display.distance(distance))"))
        }
        if let time = query.filters.minimumMovingTime {
            chips.append(LogbookChip(kind: .minimumMovingTime, title: "at least \(Formatting.duration(time)) moving"))
        }
        return chips
    }

    /// The chips on one line, as VoiceOver reads them: "SUP · fastest 1 km · Sep–Nov".
    static func summary(of query: LogbookQuery, display: LiveDisplay, calendar: Calendar) -> String {
        chips(for: query, display: display, calendar: calendar).map(\.title).joined(separator: " · ")
    }

    /// The units for an answer: the sport's, or for several sports those most of the matching
    /// sessions (after the period and filters) use, as History's totals do for its filters.
    static func display(
        for query: LogbookQuery, matching: [LogbookSession], display: (Sport) -> LiveDisplay
    ) -> LiveDisplay {
        if let sport = query.sport.single { return display(sport) }
        return HistoryView.sharedDisplay(sports: matching.map(\.sport), display: display)
    }

    static func sport(_ sport: LogbookSport) -> String {
        switch sport {
        case .all: "All sports"
        case .paddling: "Paddling"
        case .sport(let sport): sport.displayName
        }
    }

    /// The aggregation and metric together: "fastest 10 s", "total distance", "number of
    /// sessions", "sessions by distance".
    static func measure(_ query: LogbookQuery) -> String {
        switch query.aggregation {
        case .best: query.metric.bestTitle
        case .total: "total \(query.metric.title)"
        case .count: "number of sessions"
        case .list: query.metric == .sessions ? "list of sessions" : "sessions by \(query.metric.title)"
        }
    }

    static func period(_ period: LogbookPeriod, calendar: Calendar) -> String {
        switch period {
        case .allTime: return "All time"
        case .lastDays(let days): return days == 1 ? "Today" : "Last \(days) days"
        case .thisWeek: return "This week"
        case .thisMonth: return "This month"
        case .thisYear: return "This year"
        case .lastMonth: return "Last month"
        case .lastYear: return "Last year"
        case .months(let from, let through, let year):
            // Gregorian months, as the period is; each year as the iPhone's calendar numbers it.
            let gregorian = LogbookPeriod.gregorian(matching: calendar)
            func shown(_ gregorianYear: Int, month: Int) -> String {
                Self.year(gregorianYear, month: month, calendar: calendar)
            }
            if from == through {
                let name = gregorian.monthSymbols[from - 1]
                return year.map { "\(name) \(shown($0, month: from))" } ?? name
            }
            let first = gregorian.shortMonthSymbols[from - 1]
            let last = gregorian.shortMonthSymbols[through - 1]
            guard let year else { return "\(first)–\(last)" }
            let endYear = through < from ? year + 1 : year
            let firstYear = shown(year, month: from)
            let lastYear = shown(endYear, month: through)
            // Each end gets its year when they differ (across New Year).
            return firstYear == lastYear ? "\(first)–\(last) \(lastYear)" : "\(first) \(firstYear)–\(last) \(lastYear)"
        case .dates(let start, let end):
            var style = Date.FormatStyle(date: .abbreviated, time: .omitted)
            style.calendar = calendar
            style.timeZone = calendar.timeZone
            style.locale = calendar.locale ?? .current
            return "\(start.formatted(style)) – \(end.formatted(style))"
        }
    }

    /// A Gregorian year as `calendar` numbers it, in the middle of `month`: "2025", or "2568"
    /// in the Buddhist calendar.
    static func year(_ gregorianYear: Int, month: Int = 7, calendar: Calendar) -> String {
        let gregorian = LogbookPeriod.gregorian(matching: calendar)
        guard let interval = LogbookPeriod.month(month, of: gregorianYear, in: gregorian) else {
            return String(gregorianYear)
        }
        return String(calendar.component(.year, from: interval.start + interval.duration / 2))
    }

    /// A metric's value for display: "12.4 km", "1 h 5 min", "14.2 kn", "151 bpm", "8 tacks".
    static func value(_ value: Double, metric: LogbookMetric, display: LiveDisplay) -> String {
        switch metric.kind {
        case .count:
            return sessions(Int(value.rounded()))
        case .distance:
            return display.distance(value)
        case .duration:
            return Formatting.duration(value)
        case .speed:
            return display.speed(value)
        case .heartRate:
            return LiveDisplay.heartRate(value)
        case .maneuvers:
            let count = Int(value.rounded())
            let noun = metric == .tacks ? "tack" : "gybe"
            return "\(count) \(noun)\(count == 1 ? "" : "s")"
        }
    }

    static func sessions(_ count: Int) -> String {
        "\(count) \(count == 1 ? "session" : "sessions")"
    }
}
