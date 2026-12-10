#if MADEGOOD_VOYAGES
    import Foundation
    import FoundationModels
    import WaterKit

    /// Finds the words for each log field with the on-device Foundation Models language
    /// model (`SystemLanguageModel`, never Private Cloud Compute or a server model). The
    /// model only copies words. `VoyageLogExtraction` checks that they are in the transcript
    /// and reads the numbers and units itself.
    @MainActor
    final class LiveVoiceLogExtractor: VoiceLogExtracting {
        private let model = SystemLanguageModel.default

        var isAvailable: Bool {
            model.availability == .available && model.supportsLocale()
        }

        func spans(in transcript: String) async throws -> VoyageLogSpans {
            let session = LanguageModelSession(model: model, instructions: Self.instructions)
            let response = try await session.respond(
                to: transcript, generating: SpokenLogFields.self,
                options: GenerationOptions(samplingMode: .greedy))
            return response.content.spans
        }

        static let instructions = """
            You fill in a boat's logbook from a sailor's spoken log entry. For each field, copy \
            the exact words from the entry that state it, including the number and the unit as \
            they were spoken. Never convert a unit, never add a unit or a direction that was not \
            said, and never guess. Leave a field out when the entry does not state it.
            """
    }

    @Generable(description: "Words copied exactly from a spoken log entry, one group for each logbook field.")
    struct SpokenLogFields {
        @Guide(description: "The words that give the wind speed with its unit, such as '15 knots' or 'force 5'.")
        var windSpeed: String?
        @Guide(description: "The words that give the direction the wind comes from, such as 'southwest' or '220 true'.")
        var windDirection: String?
        @Guide(description: "The words that give the barometer reading, such as 'barometer 1012' or '1009 millibars'.")
        var barometer: String?
        @Guide(
            description: "The words about the sails set or reefed, such as 'reefed the main' or 'genoa and full main'.")
        var sails: String?
        @Guide(description: "The words that give the number of reefs, such as 'two reefs' or 'second reef'.")
        var reefs: String?
        @Guide(description: "The words about the engine, such as 'engine on' or 'motoring'.")
        var engine: String?
        @Guide(description: "The words that give the boat's course or heading, such as 'course 270 true'.")
        var course: String?
        @Guide(description: "The words that give the boat's speed, such as 'making 6 knots'.")
        var speed: String?
        @Guide(description: "The words that describe the sea, such as 'moderate sea' or 'flat calm'.")
        var seaState: String?
        @Guide(description: "A short note with anything else in the entry, in the sailor's words.")
        var note: String?

        var spans: VoyageLogSpans {
            VoyageLogSpans(
                windSpeed: windSpeed, windDirection: windDirection, barometer: barometer, sails: sails, reefs: reefs,
                engine: engine, course: course, speed: speed, seaState: seaState, note: note)
        }
    }
#endif
