import Foundation
import FoundationModels
import WaterKit

/// Apple's on-device model (`SystemLanguageModel`), and only that: no Private Cloud Compute,
/// server model or network. Guided generation fills in a query; the model is given the
/// question and these instructions, never a session, date, place or number from History.
struct OnDeviceLogbookModel: LogbookModel {
    /// Properties are generated in order: the topic first, then the query. The topic is a
    /// choice of names rather than a Bool: on iOS 27.2's model a Bool came out the same for
    /// every question, whichever way it was phrased.
    @Generable
    struct Response {
        @Guide(
            description: "What the question asks about.",
            .anyOf([Topic.sessions, Topic.weather, Topic.gear, Topic.otherPeople, Topic.advice, Topic.other]))
        var topic: String

        @Guide(description: "Which sport's sessions.", .anyOf(LogbookSport.choices.map(\.draftValue)))
        var sport: String

        @Guide(description: "What is measured.", .anyOf(LogbookMetric.allCases.map(\.rawValue)))
        var metric: String

        @Guide(description: "How sessions are combined.", .anyOf(LogbookAggregation.allCases.map(\.rawValue)))
        var aggregation: String

        @Guide(description: "When.", .anyOf(LogbookQueryDraft.PeriodKind.allCases.map(\.rawValue)))
        var period: String

        @Guide(description: "For lastDays: how many days, else 0.", .range(LogbookQueryDraft.Limits.days))
        var days: Int

        @Guide(description: "For months: the first month, 1 to 12, else 0.", .range(LogbookQueryDraft.Limits.month))
        var fromMonth: Int

        @Guide(description: "For months: the last month, 1 to 12, else 0.", .range(LogbookQueryDraft.Limits.month))
        var throughMonth: Int

        @Guide(description: "For months: the year only if the question names one, else 0.", .range(LogbookQueryDraft.Limits.year))
        var year: Int

        @Guide(description: "Only sessions at least this far, in distanceUnit; 0 for no limit.", .range(LogbookQueryDraft.Limits.minimumDistance))
        var minimumDistance: Double

        @Guide(
            description: "The unit of minimumDistance.", .anyOf(Array(LogbookQueryDraft.distanceUnits.keys).sorted()))
        var distanceUnit: String

        @Guide(
            description: "Only sessions with at least this many minutes of moving time; 0 for no limit.",
            .range(LogbookQueryDraft.Limits.minimumMinutes))
        var minimumMinutes: Double
    }

    enum Topic {
        /// The user's own recorded sessions: the only topic the logbook answers.
        static let sessions = "mySessions"
        static let weather = "weather"
        static let gear = "whichSailOrBoard"
        static let otherPeople = "otherPeople"
        static let advice = "advice"
        static let other = "other"
    }

    static let instructions = """
        You turn a question about the user's own logbook of water sports sessions into a \
        query. You never answer the question and never invent numbers: the app computes the \
        answer.
        Topic: mySessions for any question about the user's own sessions: how far, how long, \
        how fast, how many, which sessions. Paddling, sailing and the other sports are \
        sessions, not gear.
        Sports: sailing, windsurfing, motorboating, kayak, canoe, sup (stand-up paddleboard). \
        "paddling" means kayak, canoe and sup together; "any" means every sport.
        Metrics: distance, movingTime, elapsed (start to finish), averageSpeed, maxSpeed2s and \
        maxSpeed10s (top speed; "fastest" alone means maxSpeed10s), heartRateAverage, \
        heartRateMax, tacks, gybes, windsurfing speed categories best100m, best500m, \
        nauticalMile, bestHour, alpha500, best5x10s, and personal records best1km, best5km, \
        bestUpwindVMG. "Fastest 1 km" is the metric best1km, not a distance filter. Use \
        sessions with count or list.
        Aggregations: best (the highest: fastest, longest, most), total (sum of distance, \
        time, tacks or gybes), count (how many sessions), list (show the sessions).
        Periods: all, lastDays (with days), thisWeek, thisMonth, thisYear, lastMonth, \
        lastYear, months (with fromMonth and throughMonth). Seasons are months: spring 3 to 5, \
        summer 6 to 8, autumn or fall 9 to 11, winter 12 to 2. "This autumn" is months 9 to \
        11 with year 0. Set year only when the question names a year, such as 2024.
        Examples:
        "How far did I paddle this year?" mySessions, paddling, distance, total, thisYear.
        "My fastest 1 km on the SUP this autumn" mySessions, sup, best1km, best, months 9 to 11.
        "How many sailing sessions last month?" mySessions, sailing, sessions, count, lastMonth.
        "Kayak sessions over 5 km" mySessions, kayak, sessions, list, all, minimumDistance 5 km.
        "Will it be windy tomorrow?" weather.
        """

    @MainActor var availability: OnDeviceModelAvailability { .system }

    func interpret(_ question: String) async throws(LogbookModelError) -> LogbookQueryDraft {
        guard question.count <= LogbookQuestions.maximumLength else { throw .tooLong }
        // A new session each time: nothing from an earlier question carries over.
        let session = LanguageModelSession(model: SystemLanguageModel.default, instructions: Self.instructions)
        let content: Response
        do {
            content = try await session.respond(
                to: question, generating: Response.self, includeSchemaInPrompt: true,
                options: GenerationOptions(samplingMode: .greedy, maximumResponseTokens: 200)
            ).content
        } catch let error as LanguageModelSession.GenerationError {
            switch error {
            case .guardrailViolation, .refusal: throw .refused
            case .exceededContextWindowSize: throw .tooLong
            case .unsupportedLanguageOrLocale: throw .unsupportedLanguage
            default: throw .failed
            }
        } catch {
            throw .failed
        }
        return LogbookQueryDraft(
            answerable: content.topic == Topic.sessions, sport: content.sport, metric: content.metric,
            aggregation: content.aggregation, period: content.period, days: content.days,
            fromMonth: content.fromMonth, throughMonth: content.throughMonth, year: content.year,
            minimumDistance: content.minimumDistance, distanceUnit: content.distanceUnit,
            minimumMinutes: content.minimumMinutes)
    }
}
