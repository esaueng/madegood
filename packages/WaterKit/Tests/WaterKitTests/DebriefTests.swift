import Foundation
import Testing

@testable import WaterKit

struct DebriefTests {
    // MARK: Input: what the model is given

    private static func fixtureSession() throws -> RawSession {
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let folder = repository.appendingPathComponent("fixtures/sailing/synthetic-straight-line")
        return try RawSessionReader.read(folder: folder, includeMotion: false)
    }

    /// A plain formatter for tests: SI values with their unit.
    private static func format(_ fact: DebriefInput.Fact) -> String {
        switch fact.kind {
        case .distance, .shortLength: "\(Int(fact.value.rounded())) m"
        case .duration: "\(Int(fact.value.rounded())) s"
        case .speed: String(format: "%.1f m/s", fact.value)
        case .count: "\(Int(fact.value))"
        case .percent: "\(Int(fact.value.rounded())) %"
        case .angle: "\(Int(fact.value.rounded()))°"
        case .strokeRate: "\(Int(fact.value.rounded())) spm"
        case .lapNumber: "lap \(Int(fact.value))"
        }
    }

    @Test func fixtureInputHasNoCoordinatesDatesOrIdentifiers() throws {
        let session = try Self.fixtureSession()
        let selection = try SessionSelection(session: session)
        let input = DebriefInput(selection: selection, windFromDegreesTrue: 0)
        #expect(input.fact("distance") != nil)
        #expect(input.fact("moving_time") != nil)

        // No value is a position: compare against every fix, exactly.
        let coordinates = Set(session.gps.flatMap { [$0.latitude, $0.longitude] })
        for fact in input.facts {
            #expect(!coordinates.contains(fact.value), "\(fact.id) holds a coordinate")
        }

        let json = String(decoding: try JSONEncoder().encode(input), as: UTF8.self)
        let prompt = DebriefCheck.prompt(for: input, format: Self.format)
        let startedAt = session.startedAt
        let year = Calendar(identifier: .gregorian).dateComponents(in: TimeZone(identifier: "UTC")!, from: startedAt)
            .year!
        let forbidden = [
            session.meta.sessionId.uuidString, session.meta.sessionId.uuidString.lowercased(),
            session.meta.device.model, "\(year)", "\(Int(session.meta.startedAt))",
            ISO8601DateFormatter().string(from: startedAt), "latitude", "longitude", "position", "date",
        ]
        for text in [json, prompt, DebriefCheck.instructions] {
            for word in forbidden where text.localizedCaseInsensitiveContains(word) {
                // "date" may only appear as part of "dates" in the instructions' prohibition.
                if word == "date", text == DebriefCheck.instructions { continue }
                Issue.record("found \(word) in \(text.prefix(80))")
            }
        }
    }

    /// The input type has no room for a date, a coordinate or an identifier: adding a field
    /// means revisiting this test and docs/session-debrief.md.
    @Test func inputCarriesOnlyFactsNotesAndSport() throws {
        let session = try Self.fixtureSession()
        let input = DebriefInput(selection: try SessionSelection(session: session))
        #expect(Mirror(reflecting: input).children.compactMap(\.label) == ["sport", "facts", "notes"])
        let fact = try #require(input.facts.first)
        #expect(Mirror(reflecting: fact).children.compactMap(\.label) == ["id", "label", "kind", "value"])
        for fact in input.facts {
            #expect(fact.id.allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "_") })
            #expect(fact.value.isFinite && fact.value >= 0)
        }
        #expect(Set(input.facts.map(\.id)).count == input.facts.count)
    }

    @Test func sailingInputHasManeuverFactsWithTheWindEntered() throws {
        let course = SyntheticCourse.beat(windFrom: 0, legs: [120, 80, 120], noise: 0)
        let selection = try SessionSelection(session: course.session())
        let analysis = selection.sailingAnalysis(windFromDegreesTrue: 0)
        let input = DebriefInput(selection: selection, windFromDegreesTrue: 0)
        #expect(input.fact("tack_count")?.value == Double(analysis.tackCount))
        #expect(input.fact("upwind_vmg")?.value == analysis.upwindVMG)
        #expect(input.notes.contains("The sailor entered the wind direction."))
        #expect(input.fact("turn_count") == nil)
        // Estimated without a side: tacks and gybes are not told apart.
        let estimated = DebriefInput(selection: selection)
        #expect(estimated.fact("tack_count") == nil)
        #expect(estimated.fact("turn_count") != nil)
    }

    @Test func lapsAreCappedAndRankedOnlyWhenComparable() throws {
        func lap(_ index: Int, distance: Double, time: Double) -> Lap {
            Lap(index: index, start: 0, end: time, movingTime: time, distance: distance, isAuto: false)
        }
        var metrics = try Self.metrics()
        metrics.laps = (1...20).map { lap($0, distance: 500 + Double($0), time: 200) }
        metrics.currentLap = lap(21, distance: 10, time: 5)
        let input = DebriefInput(
            sport: .kayak, metrics: metrics, totalTime: 4_000, sailing: nil, strokes: nil, windsurf: nil)
        #expect(input.fact("lap_count")?.value == Double(DebriefInput.maximumLaps))
        #expect(input.fact("lap_13_distance") == nil)
        #expect(input.fact("fastest_lap")?.value == 12)
        #expect(input.fact("slowest_lap")?.value == 1)
    }

    @Test func heartRateAndPositionNeverReachTheInput() throws {
        var metrics = try Self.metrics()
        metrics.latitude = 12.345_678
        metrics.longitude = -45.678_901
        metrics.heartRateAverage = 141
        metrics.heartRateMax = 177
        metrics.course = 211
        let input = DebriefInput(
            sport: .sup, metrics: metrics, totalTime: 1_800, sailing: nil, strokes: nil, windsurf: nil)
        let values = Set(input.facts.map(\.value))
        for value in [12.345_678, -45.678_901, 141, 177, 211] { #expect(!values.contains(value)) }
        #expect(!input.facts.contains { $0.label.localizedCaseInsensitiveContains("heart") })
    }

    // MARK: Cache key

    @Test func cacheKeyIsStableAndFollowsTheNumbers() throws {
        let selection = try SessionSelection(session: Self.fixtureSession())
        let first = DebriefInput(selection: selection)
        let again = DebriefInput(selection: selection)
        #expect(first.cacheKey == again.cacheKey)
        #expect(first.cacheKey.count == 16)
        var changed = first
        changed.facts[0].value += 0.001
        #expect(changed.cacheKey != first.cacheKey)
        var noted = first
        noted.notes.append("The sailor entered the wind direction.")
        #expect(noted.cacheKey != first.cacheKey)
        // A known value pins the hash, so it never silently changes between launches.
        let fixed = DebriefInput(
            sport: .kayak, facts: [.init(id: "distance", label: "Distance", kind: .distance, value: 1000)], notes: [])
        #expect(fixed.cacheKey == "3721e4a5bf5a2b7f")
        #expect(fixed.cacheKey == DebriefInput(sport: .kayak, facts: fixed.facts, notes: []).cacheKey)
        #expect(fixed.cacheKey != DebriefInput(sport: .canoe, facts: fixed.facts, notes: []).cacheKey)
    }

    // MARK: Number check

    private static let input = DebriefInput(
        sport: .sailing,
        facts: [
            .init(id: "distance", label: "Distance", kind: .distance, value: 8_200),
            .init(id: "tack_count", label: "Tacks", kind: .count, value: 6),
            .init(id: "tack_average_speed_loss", label: "Speed lost in a tack", kind: .percent, value: 38.4),
            .init(id: "fastest_lap", label: "Fastest lap", kind: .lapNumber, value: 2),
            .init(id: "lap_1_average_speed", label: "Lap 1 average speed", kind: .speed, value: 2.5),
            .init(id: "lap_2_average_speed", label: "Lap 2 average speed", kind: .speed, value: 2.3),
            .init(id: "lap_3_average_speed", label: "Lap 3 average speed", kind: .speed, value: 2.52),
            .init(id: "lap_1_moving_time", label: "Lap 1 moving time", kind: .duration, value: 300),
            .init(id: "lap_2_moving_time", label: "Lap 2 moving time", kind: .duration, value: 320),
            .init(id: "stroke_rate_first_half", label: "First half", kind: .strokeRate, value: 62),
            .init(id: "stroke_rate_second_half", label: "Second half", kind: .strokeRate, value: 58),
        ],
        notes: ["Sport: sailing."])

    private static func check(_ observations: [String], title: String? = nil) -> Result<Debrief, DebriefCheck.Failure> {
        DebriefCheck.check(DebriefDraft(observations: observations, title: title), input: input, format: format)
    }

    @Test func placeholdersAreFilledWithTheAppsValues() throws {
        let result = Self.check(
            [
                "You covered {distance} with {tack_count} tacks.",
                "Each tack cost about {tack_average_speed_loss} of your speed; {fastest_lap} was quickest.",
                "Speed held steady through the { Distance }.",
            ], title: "\u{201C}Steady upwind beats.\u{201D}")
        let debrief = try result.get()
        #expect(
            debrief.observations == [
                "You covered 8200 m with 6 tacks.", "Each tack cost about 38 % of your speed; lap 2 was quickest.",
                "Speed held steady through the 8200 m.",
            ])
        #expect(debrief.suggestedTitle == "Steady upwind beats")
        let capitalized = try Self.check(["{fastest_lap} was quickest.", "You covered {distance}."]).get()
        #expect(capitalized.observations.first == "Lap 2 was quickest.")
    }

    @Test(arguments: [
        ("You sailed 8.2 km today.", DebriefCheck.Failure.number("8")),
        ("You made {tack_count} tacks, losing 40 {tack_average_speed_loss}.", .number("4")),
        ("You made six tacks over {distance}.", .number("six")),
        ("The third lap was quickest at {distance}.", .number("third")),
        ("The second lap was quickest.", .number("second lap")),
        ("Each tack lost {tack_average_speed_loss} percent of speed.", .number("percent")),
        ("You covered {distance} km in all.", .unit("km")),
        ("Tacks took about {tack_count} seconds.", .unit("seconds")),
        ("Speed loss was {tack_average_speed_loss}%.", .unit("%")),
        ("You covered {distance} at {average_speed}.", .unknownFact("average_speed")),
        ("You covered {distance at speed.", .malformedPlaceholder),
        ("You covered distance} quickly.", .malformedPlaceholder),
        ("You covered {Distance-Total} quickly.", .malformedPlaceholder),
    ])
    func inventedOrChangedNumbersDropTheDebrief(sentence: String, failure: DebriefCheck.Failure) {
        let result = Self.check(["Your tacks were consistent across {distance}.", sentence])
        #expect(result == .failure(failure))
    }

    @Test(arguments: [
        "You should tack less often next time.",
        "Wear a life jacket when the wind is up.",
        "Your heart worked hard on the beats.",
        "Navigate closer to the shore for flatter water.",
        "Make sure to stay safe in gusts.",
        "Signs of fatigue showed after {distance}.",
    ])
    func adviceSafetyHealthAndNavigationDropTheDebrief(sentence: String) {
        guard case .failure(.outOfScope) = Self.check(["You covered {distance}.", sentence]) else {
            Issue.record("accepted: \(sentence)")
            return
        }
    }

    @Test(arguments: [
        "{lap_1_average_speed} was faster than {lap_2_average_speed}.",
        "{lap_2_average_speed} was slower than {lap_1_average_speed}.",
        "Stroke rate dropped from {stroke_rate_first_half} to {stroke_rate_second_half}.",
        "Stroke rate eased between halves, {stroke_rate_first_half} then {stroke_rate_second_half}.",
        "{lap_1_average_speed} and {lap_3_average_speed} were the same.",
        "{lap_1_moving_time} was quicker than {lap_2_moving_time}.",
        "Speed held at {lap_1_average_speed} early on.",
    ])
    func comparisonsTheNumbersShowPass(sentence: String) throws {
        _ = try Self.check(["You covered {distance}.", sentence]).get()
    }

    @Test(arguments: [
        "{lap_2_average_speed} was faster than {lap_1_average_speed}.",
        "{lap_1_average_speed} was higher than {lap_3_average_speed}.",
        "Stroke rate rose from {stroke_rate_first_half} to {stroke_rate_second_half}.",
        "Speed was higher at {lap_1_average_speed}.",
        "{lap_1_average_speed} matched {lap_2_average_speed}.",
        "{lap_1_average_speed} was faster, ahead of {lap_2_average_speed}.",
        "{lap_1_moving_time} was slower than {lap_2_moving_time}.",
        "{distance} included more than {lap_1_moving_time}.",
        "{lap_1_average_speed} was higher than {lap_2_average_speed} but slower overall.",
    ])
    func comparisonsTheNumbersContradictDropTheDebrief(sentence: String) {
        guard case .failure(.comparison) = Self.check(["You covered {distance}.", sentence]) else {
            Issue.record("accepted: \(sentence)")
            return
        }
    }

    @Test func observationCountIsTwoToFour() {
        #expect(Self.check(["You covered {distance}."]) == .failure(.observationCount(1)))
        #expect(Self.check(["You covered {distance}.", "  "]) == .failure(.observationCount(1)))
        let five = Array(repeating: "You covered {distance}.", count: 5)
        #expect(Self.check(five) == .failure(.observationCount(5)))
        let long = String(repeating: "steady ", count: 40) + "{distance}."
        #expect(Self.check(["You covered {distance}.", long]) == .failure(.tooLong))
    }

    @Test func aTitleThatFailsIsDroppedAlone() throws {
        let observations = ["You covered {distance}.", "There were {tack_count} tacks."]
        for title in ["Six tacks upwind", "Beat {distance}", "A safe afternoon", "", "   ",
            "A very long title with far too many words in it"]
        {
            let debrief = try Self.check(observations, title: title).get()
            #expect(debrief.suggestedTitle == nil, "kept \(title)")
            #expect(debrief.observations.count == 2)
        }
        #expect(try Self.check(observations, title: nil).get().suggestedTitle == nil)
        #expect(try Self.check(observations, title: "Upwind work").get().suggestedTitle == "Upwind work")
    }

    @Test func wordsKeepApostrophesAndSplitUnits() {
        #expect(DebriefCheck.words("The boat's speed: km/h, tacks'.") == ["the", "boat's", "speed", "km", "h", "tacks"])
        #expect(DebriefCheck.screen("The boat’s speed held through the first half.") == nil)
        #expect(DebriefCheck.screen("Pace eased in the second half.") == nil)
    }

    @Test func promptListsEveryPlaceholderWithItsFormattedValue() {
        let prompt = DebriefCheck.prompt(for: Self.input, format: Self.format)
        #expect(prompt.contains("- Sport: sailing."))
        #expect(prompt.contains("- {distance}: Distance = 8200 m"))
        #expect(prompt.contains("- {fastest_lap}: Fastest lap = lap 2"))
    }

    /// Real metrics from the fixture, to edit: the memberwise initializer is not public.
    private static func metrics() throws -> LiveMetrics {
        try SessionSelection(session: fixtureSession()).replay.metrics
    }
}
