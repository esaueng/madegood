import Foundation
import WaterKit

/// Whether the on-device model can write a debrief on this iPhone now.
enum DebriefAvailability: Equatable, Sendable {
    case available
    case unavailable(Reason)

    enum Reason: Equatable, Sendable {
        case deviceNotEligible
        case appleIntelligenceNotEnabled
        case modelNotReady
        case unsupportedLocale
        case unknown
    }

    var isAvailable: Bool { self == .available }
}

/// The model behind the session debrief (docs/session-debrief.md). The app uses Apple's
/// on-device model (`OnDeviceDebriefModel`); tests and demo launches use `FakeDebriefModel`.
protocol DebriefModel: Sendable {
    /// Read on the main actor while drawing, so an observable model redraws when it changes.
    @MainActor var availability: DebriefAvailability { get }
    /// The model's draft for the prompt; throws when generation fails or is refused.
    func draft(instructions: String, prompt: String) async throws -> DebriefDraft
}

/// When the setting and the card show: never while the model is unavailable, whatever the
/// setting says, so an iPhone that cannot run it is never asked about it.
enum SessionDebriefGate {
    static func showsSetting(_ availability: DebriefAvailability) -> Bool {
        availability.isAvailable
    }

    static func showsCard(enabled: Bool, availability: DebriefAvailability) -> Bool {
        enabled && availability.isAvailable
    }

    /// The setting as stored: off unless the user turned it on. Device-local; it is not one of
    /// the settings synced with the watch, which has no on-device model.
    static func isEnabled(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: UserSettings.Key.sessionDebrief) as? Bool ?? false
    }
}

/// A model with fixed answers, for unit tests and `-demoDebrief` launches.
struct FakeDebriefModel: DebriefModel {
    let fixedAvailability: DebriefAvailability
    let result: Result<DebriefDraft, DebriefModelError>

    @MainActor var availability: DebriefAvailability { fixedAvailability }

    func draft(instructions: String, prompt: String) async throws -> DebriefDraft {
        try result.get()
    }

    /// The demo debrief: placeholders every demo session has, so it passes the check.
    static let demo = FakeDebriefModel(
        fixedAvailability: .available,
        result: .success(
            DebriefDraft(
                observations: [
                    "You covered {distance} in {moving_time} of moving time.",
                    "Your average speed while moving was {average_speed}.",
                ],
                title: "Steady session")))
}

struct DebriefModelError: Error, Equatable {}

enum DebriefModels {
    /// The model this launch uses. Debug launches in demo mode never touch the real model,
    /// so UI tests do not depend on whether the simulator has Apple Intelligence:
    /// `-demoDebrief` gives the demo debrief, `-demoDebriefUnavailable` an unavailable
    /// model, and any other demo launch an unavailable one too. `-realDebriefModel` uses
    /// the real model in a demo launch, to try it by hand.
    @MainActor static let shared: any DebriefModel = {
        #if DEBUG
            let arguments = ProcessInfo.processInfo.arguments
            if arguments.contains("-demoDebriefUnavailable") {
                return FakeDebriefModel(
                    fixedAvailability: .unavailable(.deviceNotEligible), result: .failure(DebriefModelError()))
            }
            if arguments.contains("-demoDebrief") { return FakeDebriefModel.demo }
            if DemoFeed.isEnabled, !arguments.contains("-realDebriefModel") {
                return FakeDebriefModel(
                    fixedAvailability: .unavailable(.deviceNotEligible), result: .failure(DebriefModelError()))
            }
        #endif
        return OnDeviceDebriefModel()
    }()
}
