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
            if from == through {
                let name = calendar.monthSymbols[from - 1]
                return year.map { "\(name) \($0)" } ?? name
            }
            let first = calendar.shortMonthSymbols[from - 1]
            let last = calendar.shortMonthSymbols[through - 1]
            guard let year else { return "\(first)–\(last)" }
            // Across New Year, each end gets its year.
            return through < from ? "\(first) \(year)–\(last) \(year + 1)" : "\(first)–\(last) \(year)"
        }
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
