import Foundation
import WaterKit

/// One History session as the logbook reads it: its stored summary's numbers, SI.
struct LogbookSession: Hashable, Sendable {
    /// History's item ID (the recording folder), for links.
    var id: URL
    var sessionId: UUID
    var sport: Sport
    /// The recording's start, as History's date filters use.
    var startedAt: Date
    var metrics: LiveMetrics
    /// The total time History and session detail show, s: the retained time, so an interior
    /// trim's removed interval isn't counted (`metrics.elapsed` runs on the replay clock,
    /// which still includes it).
    var totalTime: Double

    /// History's sessions with a summary. Only `items`: Recently Deleted is never read, so a
    /// deleted session is never counted or linked. Sessions still being analyzed are left out
    /// and counted in `pending`.
    @MainActor
    static func sessions(in items: [SessionLibrary.Item]) -> (sessions: [LogbookSession], pending: Int) {
        var pending = 0
        var sessions: [LogbookSession] = []
        for item in items {
            guard let meta = item.entry.meta, let startedAt = item.entry.startedAt else { continue }
            guard let summary = item.summary else {
                pending += 1
                continue
            }
            sessions.append(
                LogbookSession(
                    id: item.id, sessionId: meta.sessionId, sport: summary.sport, startedAt: startedAt,
                    metrics: summary.metrics, totalTime: summary.totalTime))
        }
        return (sessions, pending)
    }

    /// The metric's value from the stored summary, or nil when the summary doesn't have it
    /// (another sport's metric, no heart rate, or a personal record).
    func value(_ metric: LogbookMetric) -> Double? {
        let categories = metrics.speedCategories
        switch metric {
        case .sessions: return 1
        case .distance: return metrics.distance
        case .movingTime: return metrics.movingTime
        case .elapsed: return totalTime
        case .averageSpeed: return metrics.averageSpeed
        case .maxSpeed2s: return metrics.maxSpeed2s
        case .maxSpeed10s: return metrics.maxSpeed10s
        case .heartRateAverage: return metrics.heartRateAverage
        case .heartRateMax: return metrics.heartRateMax
        case .tacks: return metrics.sailing.map { Double($0.tacks) }
        case .gybes: return metrics.sailing.map { Double($0.gybes) }
        case .best100m: return categories?.best100m?.speed
        case .best500m: return categories?.best500m?.speed
        case .nauticalMile: return categories?.nauticalMile?.speed
        case .bestHour: return categories?.hour?.speed
        case .alpha500: return categories?.alpha500?.speed
        case .best5x10s: return categories?.best5x10s
        case .best1km, .best5km, .bestUpwindVMG: return nil
        }
    }
}

/// The hook for personal records (#249): per-session values the stored summaries don't
/// carry, such as a paddling session's fastest 1 km. Until the records store provides them,
/// `NoRecordValues` answers none and questions about them get "I can't answer that yet".
protocol LogbookRecordValues: Sendable {
    /// The metrics this source can answer.
    var metrics: Set<LogbookMetric> { get }
    /// The session's value, SI, or nil when it has none.
    func value(_ metric: LogbookMetric, sessionId: UUID) -> Double?
}

struct NoRecordValues: LogbookRecordValues {
    var metrics: Set<LogbookMetric> { [] }
    func value(_ metric: LogbookMetric, sessionId: UUID) -> Double? { nil }
}

/// An answer computed by app code. Values are SI.
enum LogbookAnswer: Equatable, Sendable {
    /// The best value and every session that reached it (more than one on a tie), newest first.
    case best(value: Double, sessions: [LogbookSession])
    /// The sum and the sessions it adds up, newest first.
    case total(value: Double, sessions: [LogbookSession])
    case count(sessions: [LogbookSession])
    /// Sessions with their values, highest first (newest first for plain sessions).
    case list([Row])
    /// No session matches the query (or none has the metric).
    case noSessions
    /// The metric isn't available yet (a personal record before #249).
    case unavailableMetric(LogbookMetric)

    struct Row: Equatable, Sendable {
        var session: LogbookSession
        var value: Double
    }
}

/// Runs a `LogbookQuery` over History's sessions. Pure: everything it reads is passed in.
struct LogbookExecutor {
    var records: any LogbookRecordValues = NoRecordValues()

    func canAnswer(_ metric: LogbookMetric) -> Bool {
        !metric.isRecord || records.metrics.contains(metric)
    }

    /// The sessions the query selects, by sport, period and filters, newest first: those the
    /// answer reads and whose units it shows.
    func matching(
        _ query: LogbookQuery, sessions: [LogbookSession], now: Date, calendar: Calendar
    ) -> [LogbookSession] {
        let range = query.period.range(now: now, calendar: calendar)
        return sessions.filter { session in
            guard query.sport.includes(session.sport) else { return false }
            if let range, !range.contains(session.startedAt) { return false }
            if let minimum = query.filters.minimumDistance, session.metrics.distance < minimum { return false }
            if let minimum = query.filters.minimumMovingTime, session.metrics.movingTime < minimum { return false }
            return true
        }
        .sorted { $0.startedAt > $1.startedAt }
    }

    func answer(
        _ query: LogbookQuery, sessions: [LogbookSession], now: Date, calendar: Calendar
    ) -> LogbookAnswer {
        guard canAnswer(query.metric) else { return .unavailableMetric(query.metric) }
        let matching = matching(query, sessions: sessions, now: now, calendar: calendar)
        let rows = matching.compactMap { session in
            value(query.metric, of: session).map { LogbookAnswer.Row(session: session, value: $0) }
        }
        guard !rows.isEmpty else { return .noSessions }
        switch query.aggregation {
        case .count:
            return .count(sessions: rows.map(\.session))
        case .total:
            return .total(value: rows.reduce(0) { $0 + $1.value }, sessions: rows.map(\.session))
        case .best:
            // Exact ties share the best; displays round, so a near-tie shows one winner.
            let best = rows.map(\.value).max()!
            return .best(value: best, sessions: rows.filter { $0.value == best }.map(\.session))
        case .list:
            guard query.metric != .sessions else { return .list(rows) }
            // Stable: equal values stay newest first.
            return .list(
                rows.enumerated().sorted { a, b in
                    a.element.value != b.element.value ? a.element.value > b.element.value : a.offset < b.offset
                }.map(\.element))
        }
    }

    private func value(_ metric: LogbookMetric, of session: LogbookSession) -> Double? {
        if let value = session.value(metric) { return value.isFinite ? value : nil }
        guard records.metrics.contains(metric) else { return nil }
        return records.value(metric, sessionId: session.sessionId).flatMap { $0.isFinite ? $0 : nil }
    }
}
