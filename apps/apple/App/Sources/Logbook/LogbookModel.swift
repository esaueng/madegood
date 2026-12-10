import Foundation
import WaterKit

/// Turns a question into a `LogbookQueryDraft`. That is all the model does: it sees the
/// question and nothing else, and app code checks the draft and computes the answer. The app
/// uses Apple's on-device model (`OnDeviceLogbookModel`); tests and demo launches use
/// `FakeLogbookModel`.
protocol LogbookModel: Sendable {
    /// Read on the main actor while drawing, so an observable model redraws when it changes.
    @MainActor var availability: OnDeviceModelAvailability { get }
    func interpret(_ question: String) async throws(LogbookModelError) -> LogbookQueryDraft
}

enum LogbookModelError: Error, Equatable {
    /// The model declined the question or its safety checks stopped it.
    case refused
    /// The question is longer than `LogbookQuestions.maximumLength` or the model's context.
    case tooLong
    /// The device's language isn't one the model supports.
    case unsupportedLanguage
    /// Anything else: not ready, busy, or the output couldn't be read.
    case failed
}

/// When the setting and the question field show: never while the model is unavailable,
/// whatever the setting says, so an iPhone that can't run it is never asked about it.
enum LogbookQuestions {
    /// Longer questions are refused before the model sees them. Well inside the model's
    /// context (4,096 tokens on iOS 26) with the instructions and schema.
    static let maximumLength = 300

    static func showsSetting(_ availability: OnDeviceModelAvailability) -> Bool {
        availability.isAvailable
    }

    static func showsField(enabled: Bool, availability: OnDeviceModelAvailability) -> Bool {
        enabled && availability.isAvailable
    }

    /// The setting as stored, read as History and Settings read it: off unless the user
    /// turned it on. Device-local; it is not one of the settings synced with the watch, which
    /// has no on-device model.
    static func isEnabled(in defaults: UserDefaults) -> Bool {
        defaults.bool(forKey: UserSettings.Key.logbookQuestions)
    }

    /// Questions the logbook can answer, shown when it can't answer one.
    static let examples = [
        "How far did I paddle this month?",
        "My fastest 10 s windsurfing this year",
        "How many sailing sessions last month?",
        "My longest kayak sessions",
    ]
}

/// A model with fixed answers, for unit tests and `-demoLogbook` launches: each known
/// question (compared without case or surrounding spaces) gives its draft; any other is not
/// answerable.
struct FakeLogbookModel: LogbookModel {
    let fixedAvailability: OnDeviceModelAvailability
    var answers: [String: LogbookQueryDraft] = [:]
    var error: LogbookModelError?

    @MainActor var availability: OnDeviceModelAvailability { fixedAvailability }

    func interpret(_ question: String) async throws(LogbookModelError) -> LogbookQueryDraft {
        if let error { throw error }
        let key = question.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return answers[key]
            ?? LogbookQueryDraft(
                answerable: false, sport: "any", metric: "sessions", aggregation: "count", period: "all")
    }

    /// The demo: questions the UI tests and design review ask of the demo history.
    static let demo = FakeLogbookModel(
        fixedAvailability: .available,
        answers: [
            "how far did i paddle?": LogbookQueryDraft(
                answerable: true, sport: "paddling", metric: "distance", aggregation: "total", period: "all"),
            "my fastest windsurf": LogbookQueryDraft(
                answerable: true, sport: "windsurfing", metric: "maxSpeed10s", aggregation: "best", period: "all"),
            "my fastest 1 km on the sup this autumn": LogbookQueryDraft(
                answerable: true, sport: "sup", metric: "best1km", aggregation: "best", period: "months",
                fromMonth: 9, throughMonth: 11),
            // Misreads the real model has made, for the UI test that corrects them with the
            // period chip: "this autumn" as this year, and 60 days as 30.
            "how far did i paddle this autumn?": LogbookQueryDraft(
                answerable: true, sport: "paddling", metric: "distance", aggregation: "total", period: "thisYear"),
            "kayak sessions in the last 60 days": LogbookQueryDraft(
                answerable: true, sport: "kayak", metric: "sessions", aggregation: "list", period: "lastDays",
                days: 30),
        ])
}

enum LogbookModels {
    /// The model this launch uses. Debug launches in demo mode never touch the real model,
    /// so UI tests don't depend on whether the simulator has Apple Intelligence:
    /// `-demoLogbook` gives the demo model, `-demoLogbookUnavailable` an unavailable one,
    /// and any other demo launch an unavailable one too. `-realLogbookModel` uses the real
    /// model in a demo launch, to try it by hand.
    @MainActor static let shared: any LogbookModel = {
        #if DEBUG
            let arguments = ProcessInfo.processInfo.arguments
            let unavailable = FakeLogbookModel(fixedAvailability: .unavailable(.deviceNotEligible))
            if arguments.contains("-demoLogbookUnavailable") { return unavailable }
            if arguments.contains("-demoLogbook") { return FakeLogbookModel.demo }
            if DemoFeed.isEnabled || DemoHistory.seeds(arguments: arguments),
                !arguments.contains("-realLogbookModel")
            {
                return unavailable
            }
        #endif
        return OnDeviceLogbookModel()
    }()
}
