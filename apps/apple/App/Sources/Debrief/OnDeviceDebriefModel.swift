import Foundation
import FoundationModels
import WaterKit

/// Apple's on-device model (`SystemLanguageModel`), and only that: no Private Cloud
/// Compute, server model or network. Guided generation returns choices, not text: which
/// facts to point out, how two of them compare, and a title from a fixed list. The app
/// checks each choice (`DebriefCheck`) and writes every word itself.
struct OnDeviceDebriefModel: DebriefModel {
    @Generable
    enum Kind {
        case highlight
        case compare
    }

    @Generable
    enum Relation {
        case higher
        case lower
        case same
    }

    @Generable
    enum Title {
        case steady
        case brisk
        case easy
        case laps
        case none
    }

    @Generable
    struct Observation {
        @Guide(description: "highlight one fact, or compare two facts of the same kind")
        var kind: Kind

        @Guide(description: "A fact ID from the list, exactly as written")
        var fact: String

        @Guide(description: "For compare, a second fact ID of the same kind; for highlight, an empty string")
        var other: String

        @Guide(description: "For compare, how the first fact's value compares with the second's")
        var relation: Relation
    }

    @Generable
    struct Response {
        @Guide(description: "Two to four observations about the session", .count(2...4))
        var observations: [Observation]

        @Guide(description: "The session's title style, or none")
        var title: Title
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
        return Self.draft(response.content)
    }

    /// The model's choices as a draft for `DebriefCheck`: nothing it wrote is shown.
    static func draft(_ response: Response) -> DebriefDraft {
        DebriefDraft(
            observations: response.observations.map { observation in
                switch observation.kind {
                case .highlight: .highlight(observation.fact)
                case .compare: .compare(observation.fact, observation.other, relation(observation.relation))
                }
            },
            title: title(response.title))
    }

    private static func relation(_ relation: Relation) -> DebriefDraft.Relation {
        switch relation {
        case .higher: .higher
        case .lower: .lower
        case .same: .same
        }
    }

    private static func title(_ title: Title) -> DebriefDraft.Title? {
        switch title {
        case .steady: .steady
        case .brisk: .brisk
        case .easy: .easy
        case .laps: .laps
        case .none: nil
        }
    }
}
