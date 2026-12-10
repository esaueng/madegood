import AppIntents
import Foundation
import Observation
import WaterKit

// Questions about past sessions for Siri and Shortcuts (#293): "How far did I paddle this
// week?", "Show my last sail". The app computes each answer; Siri only says it.
//
// Locked iPhone: the totals and the last session answer with a summary (distance, count,
// time, date) and run without unlocking. Listing sessions and opening one show History
// itself, so they ask to unlock first (`requiresAuthentication`).

/// What a question is about: one sport, or paddling in any boat.
enum ActivityOption: String, AppEnum {
    case sailing, windsurfing, motorboating, paddling, kayak, canoe, sup

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Activity"
    static let caseDisplayRepresentations: [ActivityOption: DisplayRepresentation] = [
        .sailing: DisplayRepresentation(title: "Sailing", synonyms: ["sail", "sailed"]),
        .windsurfing: DisplayRepresentation(title: "Windsurfing", synonyms: ["windsurf", "windsurfed"]),
        .motorboating: DisplayRepresentation(title: "Motorboating", synonyms: ["motorboat", "boat", "boating"]),
        .paddling: DisplayRepresentation(title: "Paddling", synonyms: ["paddle", "paddled"]),
        .kayak: DisplayRepresentation(title: "Kayak", synonyms: ["kayaking", "kayaked"]),
        .canoe: DisplayRepresentation(title: "Canoe", synonyms: ["canoeing", "canoed"]),
        .sup: DisplayRepresentation(
            title: "SUP", synonyms: ["paddleboard", "paddle board", "stand-up paddle", "paddleboarding"]),
    ]

    var sports: Set<Sport> {
        switch self {
        case .paddling: Set(Sport.allCases.filter(\.isPaddling))
        default: [Sport(rawValue: rawValue) ?? .sailing]
        }
    }

    /// "Paddling", "Kayak": how an answer names it.
    var title: String {
        switch self {
        case .paddling: "Paddling"
        default: (Sport(rawValue: rawValue) ?? .sailing).displayName
        }
    }

    /// The sports a typed or spoken word names ("paddle", "Kayak"), or nil.
    static func sports(matching text: String) -> Set<Sport>? {
        let word = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !word.isEmpty else { return nil }
        let matches = allCases.filter { option in
            let display = caseDisplayRepresentations[option]
            let names = [option.rawValue, option.title] + (display?.synonyms.map { String(localized: $0) } ?? [])
            return names.contains { $0.lowercased() == word }
        }
        return matches.isEmpty ? nil : matches.reduce(into: Set<Sport>()) { $0.formUnion($1.sports) }
    }

    /// Extra Spotlight keywords for a sport: "paddling" finds every paddling session.
    static func keywords(for sport: Sport) -> [String] {
        allCases.filter { $0.sports.contains(sport) }.flatMap { option in
            [option.title] + (caseDisplayRepresentations[option]?.synonyms.map { String(localized: $0) } ?? [])
        }
        .filter { $0 != sport.displayName }
    }
}

enum PeriodOption: String, AppEnum {
    case today, thisWeek, lastWeek, thisMonth, lastMonth, thisYear, last7Days, last30Days, allTime

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Period"
    static let caseDisplayRepresentations: [PeriodOption: DisplayRepresentation] = [
        .today: "Today",
        .thisWeek: "This Week",
        .lastWeek: "Last Week",
        .thisMonth: "This Month",
        .lastMonth: "Last Month",
        .thisYear: "This Year",
        .last7Days: DisplayRepresentation(title: "Last 7 Days", synonyms: ["past week"]),
        .last30Days: DisplayRepresentation(title: "Last 30 Days", synonyms: ["past month"]),
        .allTime: DisplayRepresentation(title: "All Time", synonyms: ["ever", "in total"]),
    ]

    var period: SessionPeriod { SessionPeriod(rawValue: rawValue) ?? .thisWeek }
}

/// The spoken answers, in the units the user set (converted only here).
enum SessionAnswers {
    /// "Paddling this week: 12.4 km in 3 sessions, 2:05:00 moving."
    static func totals(
        _ totals: SessionTotals, activity: ActivityOption?, period: SessionPeriod,
        display: (Sport) -> LiveDisplay = UserSettings.display(for:)
    ) -> String {
        let subject = activity?.title ?? "On the water"
        guard totals.count > 0 else {
            let what = activity.map { "\(noun($0.title)) sessions" } ?? "sessions"
            return "No \(what) \(period.phrase)."
        }
        let units = totalsDisplay(totals, activity: activity, display: display)
        let sessions = totals.count == 1 ? "1 session" : "\(totals.count) sessions"
        return "\(subject) \(period.phrase): \(units.distance(totals.distance)) in \(sessions), "
            + "\(Formatting.duration(totals.movingTime)) moving."
    }

    /// The distance unit for totals: the sport's, or the one most of the sessions use, as
    /// History's totals card picks it.
    static func totalsDisplay(
        _ totals: SessionTotals, activity: ActivityOption?, display: (Sport) -> LiveDisplay
    ) -> LiveDisplay {
        if let activity, activity.sports.count == 1, let sport = activity.sports.first { return display(sport) }
        return HistoryView.sharedDisplay(sports: totals.sports, display: display)
    }

    /// "Your last kayak session, Dec 3, 2026: 8.20 km in 1 h 5 min."
    static func last(_ session: SessionEntity?, activity: ActivityOption?) -> String {
        guard let session else {
            return "No \(activity.map { "\(noun($0.title)) " } ?? "")sessions in History yet."
        }
        let moving = Formatting.duration(session.movingTime.converted(to: .seconds).value)
        return "Your last \(noun(session.sport.sport.displayName)) session, \(session.date): "
            + "\(session.distanceText) in \(moving) moving."
    }

    /// A sport's name inside a sentence: "kayak", but "SUP".
    static func noun(_ title: String) -> String {
        title == title.uppercased() ? title : title.lowercased()
    }

    /// The distance as a value for Shortcuts, in the unit the answer used.
    static func measurement(_ metres: Double, unit: DistanceUnit) -> Measurement<UnitLength> {
        let unitLength: UnitLength =
            switch unit {
            case .metric: .kilometers
            case .nauticalMiles: .nauticalMiles
            case .statuteMiles: .miles
            }
        return Measurement(value: unit.fromSI(metres), unit: unitLength)
    }
}

struct SessionTotalsIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Session Totals"
    static let description = IntentDescription(
        "Totals the distance, sessions and moving time for a sport over a period, from History on this iPhone.")
    static let authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed

    @Parameter(title: "Activity", description: "Leave empty for every sport.")
    var activity: ActivityOption?

    @Parameter(title: "Period", default: .thisWeek)
    var period: PeriodOption

    static var parameterSummary: some ParameterSummary {
        Summary("Get \(\.$activity) totals for \(\.$period)")
    }

    init() {}

    init(activity: ActivityOption?, period: PeriodOption) {
        self.activity = activity
        self.period = period
    }

    func perform() async throws -> some IntentResult & ReturnsValue<Measurement<UnitLength>> & ProvidesDialog {
        let period = period.period
        let filter = SessionFilter(
            sports: activity?.sports, range: period.range(on: DemoClock.now, calendar: .current))
        let totals = SessionCatalog.live.totals(matching: filter)
        let display = SessionAnswers.totalsDisplay(totals, activity: activity, display: UserSettings.display(for:))
        return .result(
            value: SessionAnswers.measurement(totals.distance, unit: display.distance),
            dialog: "\(SessionAnswers.totals(totals, activity: activity, period: period))")
    }
}

struct LastSessionIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Last Session"
    static let description = IntentDescription("Finds your most recent session, or your most recent one of a sport.")
    static let authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed

    @Parameter(title: "Activity", description: "Leave empty for any sport.")
    var activity: ActivityOption?

    static var parameterSummary: some ParameterSummary {
        Summary("Get the last \(\.$activity) session")
    }

    init() {}

    init(activity: ActivityOption?) {
        self.activity = activity
    }

    func perform() async throws -> some IntentResult & ReturnsValue<SessionEntity?> & ProvidesDialog {
        let session = SessionCatalog.live.latest(matching: SessionFilter(sports: activity?.sports))
            .map(SessionEntity.init)
        return .result(value: session, dialog: "\(SessionAnswers.last(session, activity: activity))")
    }
}

struct FindSessionsIntent: AppIntent {
    static let title: LocalizedStringResource = "Find Sessions"
    static let description = IntentDescription(
        "Finds sessions in History by sport and by the days they started, newest first.")
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "Activity", description: "Leave empty for every sport.")
    var activity: ActivityOption?

    @Parameter(title: "From", kind: .date)
    var from: Date?

    @Parameter(title: "Through", kind: .date)
    var through: Date?

    @Parameter(title: "Limit", inclusiveRange: (1, 1000))
    var limit: Int?

    static var parameterSummary: some ParameterSummary {
        Summary("Find \(\.$activity) sessions from \(\.$from) through \(\.$through)") {
            \.$limit
        }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<[SessionEntity]> {
        let range = Self.days(from: from, through: through, calendar: .current)
        let sessions = SessionCatalog.live.sessions(
            matching: SessionFilter(sports: activity?.sports, range: range), limit: limit)
        return .result(value: sessions.map(SessionEntity.init))
    }

    /// Whole local days, both included, as History's custom dates; open at either end.
    static func days(from: Date?, through: Date?, calendar: Calendar) -> Range<Date>? {
        guard from != nil || through != nil else { return nil }
        let start = from.map { calendar.startOfDay(for: $0) } ?? .distantPast
        let end = through.flatMap { calendar.dateInterval(of: .day, for: $0)?.end } ?? .distantFuture
        return start < end ? start..<end : start..<start
    }
}

/// Opens a session's detail in History: from Spotlight, Siri or a shortcut.
struct OpenSessionIntent: OpenIntent {
    static let title: LocalizedStringResource = "Open Session"
    static let description = IntentDescription("Opens a session in History.")
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "Session")
    var target: SessionEntity

    init() {}

    init(target: SessionEntity) {
        self.target = target
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        SessionNavigator.shared.open(target.id)
        return .result()
    }
}

/// A request to show a session's detail, which the History tab carries out.
@MainActor
@Observable
final class SessionNavigator {
    static let shared = SessionNavigator()

    struct Request: Equatable {
        let sessionId: UUID
        /// Opening the same session again is a new request.
        let token = UUID()
    }

    private(set) var request: Request?

    func open(_ sessionId: UUID) {
        request = Request(sessionId: sessionId)
    }

    /// The session is showing, or gone (deleted since): either way the request is done.
    func finish(_ request: Request) {
        if self.request == request { self.request = nil }
    }
}
