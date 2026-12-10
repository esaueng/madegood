import Foundation
import FoundationModels
import WaterKit

/// Apple's on-device model (`SystemLanguageModel`), and only that: no Private Cloud
/// Compute, server model or network. Guided generation returns sentences with fact
/// placeholders; `DebriefCheck` decides whether any of it is shown.
struct OnDeviceDebriefModel: DebriefModel {
    @Generable
    struct Response {
        @Guide(
            description: """
                Two to four short observations, one sentence each. Write each value as its \
                placeholder in braces, such as {distance}; never digits, number words or units.
                """,
            .count(2...4))
        var observations: [String]

        @Guide(description: "A session title of two to five words with no numbers, or an empty string.")
        var title: String
    }

    @MainActor var availability: DebriefAvailability {
        let model = SystemLanguageModel.default
        return Self.availability(model.availability, supportsLocale: model.supportsLocale())
    }

    /// The system's answer, plus the language check: the system says `available` even
    /// when the device's language is one the model does not support.
    static func availability(
        _ system: SystemLanguageModel.Availability, supportsLocale: Bool
    ) -> DebriefAvailability {
        switch system {
        case .available:
            return supportsLocale ? .available : .unavailable(.unsupportedLocale)
        case .unavailable(.deviceNotEligible): return .unavailable(.deviceNotEligible)
        case .unavailable(.appleIntelligenceNotEnabled): return .unavailable(.appleIntelligenceNotEnabled)
        case .unavailable(.modelNotReady): return .unavailable(.modelNotReady)
        case .unavailable: return .unavailable(.unknown)
        }
    }

    func draft(instructions: String, prompt: String) async throws -> DebriefDraft {
        // A new session each time: nothing from another session's debrief carries over.
        let session = LanguageModelSession(model: SystemLanguageModel.default, instructions: instructions)
        let response = try await session.respond(
            to: prompt, generating: Response.self, includeSchemaInPrompt: true,
            options: GenerationOptions(samplingMode: .greedy, maximumResponseTokens: 400))
        let content = response.content
        return DebriefDraft(observations: content.observations, title: content.title)
    }
}
