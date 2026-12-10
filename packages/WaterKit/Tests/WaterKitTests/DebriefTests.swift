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

    /// Review of #309: with 20 laps the model was told 12, and lap 12 could be called the
    /// fastest when lap 13 was. Only the per-lap figures are capped.
    @Test func lapCountAndFastestCoverEveryLapWhenFiguresAreCapped() throws {
        func lap(_ index: Int, distance: Double, time: Double) -> Lap {
            Lap(index: index, start: 0, end: time, movingTime: time, distance: distance, isAuto: false)
        }
        var metrics = try Self.metrics()
        // Lap 13 is the fastest, lap 20 the slowest.
        metrics.laps = (1...20).map { index in
            lap(index, distance: index == 13 ? 900 : 600 - Double(index), time: 200)
        }
        metrics.currentLap = lap(21, distance: 10, time: 5)
        let input = DebriefInput(
            sport: .kayak, metrics: metrics, totalTime: 4_000, sailing: nil, strokes: nil, windsurf: nil)
        #expect(input.fact("lap_count")?.value == 21)
        #expect(input.fact("lap_12_distance") != nil)
        #expect(input.fact("lap_13_distance") == nil)
        #expect(input.fact("fastest_lap")?.value == 13)
        #expect(input.fact("slowest_lap")?.value == 20)
        #expect(input.notes.contains { $0.hasPrefix("Figures are listed for the first laps only") })
        // A just-started lap is too short to rank.
        let few = DebriefInput(
            sport: .kayak,
            metrics: {
                var m = metrics
                m.laps = [lap(1, distance: 600, time: 200)]
                return m
            }(), totalTime: 400, sailing: nil, strokes: nil, windsurf: nil)
        #expect(few.fact("lap_count")?.value == 2)
        #expect(few.fact("fastest_lap") == nil)
        #expect(!few.notes.contains { $0.hasPrefix("Figures are listed") })
    }

    /// Found trying the real model on #309: with two identical laps, `max` and `min` picked
    /// different laps, so the debrief said the laps were the same and that lap 1 was the
    /// fastest. Laps that could read the same are not ranked.
    @Test func lapsThatCouldReadTheSameAreNotRanked() throws {
        func lap(_ index: Int, distance: Double) -> Lap {
            Lap(index: index, start: 0, end: 1_000, movingTime: 1_000, distance: distance, isAuto: false)
        }
        var metrics = try Self.metrics()
        for (second, ranked) in [(3_000.0, false), (3_040, false), (3_100, true)] {
            // 3.00 m/s against 3.00, 3.04 and 3.10 m/s.
            metrics.laps = [lap(1, distance: 3_000)]
            metrics.currentLap = lap(2, distance: second)
            let input = DebriefInput(
                sport: .sailing, metrics: metrics, totalTime: 2_000, sailing: nil, strokes: nil, windsurf: nil)
            #expect((input.fact("fastest_lap") != nil) == ranked, "\(second)")
            #expect((input.fact("slowest_lap") != nil) == ranked, "\(second)")
            if ranked { #expect(input.fact("fastest_lap")?.value == 2) }
        }
    }

    /// Review of #309: with 0–2 min and 4–10 min kept, the halves were split at 4:00 on the
    /// replay clock, so paddling at 4:30 (2:30 into the kept time) counted as the second
    /// half. Halves are now of the paddling time itself.
    @Test func strokeRateHalvesSplitTheKeptPaddlingTimeNotTheClock() throws {
        // Kayak (two strokes a cycle): one-second cycles (120 spm) until 6:00, then 1.5 s
        // cycles (80 spm). Kept: 0–2:00 and 4:00–10:00, 8 minutes, so the paddling time's
        // halfway point is at 6:00 on the clock.
        var cycles: [StrokeDetector.Cycle] = []
        var t = 0.0
        while t <= 600 {
            let period = t <= 360 ? 1.0 : 1.5
            cycles.append(StrokeDetector.Cycle(t: t, period: t == 0 ? nil : period, side: nil))
            t += t < 360 ? 1 : 1.5
        }
        let detection = StrokeAnalysis.Detection(
            cycles: cycles, strokes: cycles.map { StrokeAnalysis.Stroke(t: $0.t, side: nil) })
        let strokes = StrokeAnalysis(
            detection: detection, sport: .kayak, distance: 2_000, retained: [0...120, 240...600])
        let halves = try #require(strokes.rateHalves)
        #expect(abs(halves.first - 120) < 0.5, "\(halves.first)")
        #expect(abs(halves.second - 80) < 1.5, "\(halves.second)")

        let input = DebriefInput(
            sport: .kayak, metrics: try Self.metrics(), totalTime: 480, sailing: nil, strokes: strokes,
            windsurf: nil)
        #expect(input.fact("stroke_rate_first_half")?.value == halves.first)
        #expect(input.fact("stroke_rate_second_half")?.value == halves.second)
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
        #expect(fixed.cacheKey == "2611ef75502dba8a")
        #expect(fixed.cacheKey == DebriefInput(sport: .kayak, facts: fixed.facts, notes: []).cacheKey)
        #expect(fixed.cacheKey != DebriefInput(sport: .canoe, facts: fixed.facts, notes: []).cacheKey)
    }

    // MARK: Check: the model chooses, the app writes

    private static let input = DebriefInput(
        sport: .sailing,
        facts: [
            .init(id: "distance", label: "Distance", kind: .distance, value: 8_200),
            .init(id: "tack_count", label: "Tacks", kind: .count, value: 6),
            .init(id: "gybe_count", label: "Gybes", kind: .count, value: 2),
            .init(id: "tack_average_speed_loss", label: "Speed lost in a tack", kind: .percent, value: 38.4),
            .init(id: "fastest_lap", label: "Fastest lap", kind: .lapNumber, value: 2),
            .init(id: "slowest_lap", label: "Slowest lap", kind: .lapNumber, value: 1),
            .init(id: "lap_1_average_speed", label: "Lap 1 average speed", kind: .speed, value: 2.5),
            .init(id: "lap_2_average_speed", label: "Lap 2 average speed", kind: .speed, value: 2.3),
            .init(id: "lap_3_average_speed", label: "Lap 3 average speed", kind: .speed, value: 2.52),
            .init(id: "lap_4_average_speed", label: "Lap 4 average speed", kind: .speed, value: 2.9),
            .init(id: "lap_1_moving_time", label: "Lap 1 moving time", kind: .duration, value: 300),
            .init(id: "lap_2_moving_time", label: "Lap 2 moving time", kind: .duration, value: 320),
        ],
        notes: ["Sport: sailing."])

    private static func check(
        _ observations: [DebriefDraft.Observation], title: DebriefDraft.Title? = nil
    ) -> Result<Debrief, DebriefCheck.Failure> {
        DebriefCheck.check(DebriefDraft(observations: observations, title: title), input: input, format: format)
    }

    private static func fact(_ id: String) -> DebriefInput.Fact { input.fact(id)! }

    @Test func highlightsAndTrueComparisonsAreKeptWithTheirFacts() throws {
        let debrief = try Self.check([
            .highlight("distance"),
            .compare("lap_1_average_speed", "lap_2_average_speed", .higher),
            .compare("lap_1_moving_time", "lap_2_moving_time", .lower),
            // 2.5 and 2.52 m/s both read "2.5 m/s".
            .compare("lap_1_average_speed", "lap_3_average_speed", .same),
        ]).get()
        #expect(
            debrief.observations == [
                .highlight(Self.fact("distance")),
                .compare(Self.fact("lap_1_average_speed"), Self.fact("lap_2_average_speed"), .higher),
                .compare(Self.fact("lap_1_moving_time"), Self.fact("lap_2_moving_time"), .lower),
                .compare(Self.fact("lap_1_average_speed"), Self.fact("lap_3_average_speed"), .same),
            ])
    }

    @Test(arguments: [
        // The relation is the wrong way round.
        (DebriefDraft.Observation.compare("lap_2_average_speed", "lap_1_average_speed", .higher), .relationDoesNotHold),
        (.compare("lap_1_moving_time", "lap_2_moving_time", .higher), .relationDoesNotHold),
        // "Higher" for values that read the same; "same" for values that don't.
        (.compare("lap_1_average_speed", "lap_3_average_speed", .higher), .relationDoesNotHold),
        (.compare("lap_1_average_speed", "lap_2_average_speed", .same), .relationDoesNotHold),
        (.compare("lap_1_average_speed", "lap_1_moving_time", .higher), .differentKinds),
        (.compare("distance", "tack_count", .higher), .differentKinds),
        (.compare("fastest_lap", "slowest_lap", .higher), .notComparable),
        (.compare("lap_1_average_speed", "lap_1_average_speed", .same), .sameFact),
        (.compare("lap_1_average_speed", "lap_9_average_speed", .higher), .unknownFact("lap_9_average_speed")),
        (.highlight("{distance}"), .unknownFact("{distance}")),
        (.highlight("Distance"), .unknownFact("Distance")),
        (.highlight("heart_rate"), .unknownFact("heart_rate")),
        (.highlight(""), .unknownFact("")),
    ] as [(DebriefDraft.Observation, DebriefCheck.Rejection)])
    func observationsThatDoNotHoldAreDropped(observation: DebriefDraft.Observation, rejection: DebriefCheck.Rejection) {
        #expect(DebriefCheck.verify(observation, input: Self.input, format: Self.format) == .failure(rejection))
        // Dropped on its own: the others still make a debrief.
        let debrief = try? Self.check([.highlight("distance"), observation, .highlight("tack_count")]).get()
        #expect(debrief?.observations == [.highlight(Self.fact("distance")), .highlight(Self.fact("tack_count"))])
    }

    /// Review of #309: "{a} was not faster than {b}" and "{a} was faster than {b} and {c}"
    /// passed the text check. A relation is now one of three values about exactly two
    /// facts, each checked; there is no "not" and no third value to slip past it.
    @Test func everyComparisonIsOnePairChecked() throws {
        // 2.9 > 2.5 > 2.3: lap 4 is faster than lap 1, and lap 1 is not faster than lap 4.
        let debrief = try Self.check([
            .compare("lap_4_average_speed", "lap_1_average_speed", .higher),
            .compare("lap_1_average_speed", "lap_4_average_speed", .higher),
            .compare("lap_4_average_speed", "lap_2_average_speed", .higher),
            .compare("lap_2_average_speed", "lap_4_average_speed", .lower),
        ]).get()
        #expect(
            debrief.observations == [
                .compare(Self.fact("lap_4_average_speed"), Self.fact("lap_1_average_speed"), .higher),
                .compare(Self.fact("lap_4_average_speed"), Self.fact("lap_2_average_speed"), .higher),
            ])
    }

    @Test func repeatsAreDroppedAndAtMostFourKept() throws {
        let debrief = try Self.check([
            .highlight("distance"), .highlight("distance"),
            .compare("lap_1_average_speed", "lap_2_average_speed", .higher),
            .compare("lap_2_average_speed", "lap_1_average_speed", .lower),
            .highlight("tack_count"), .highlight("gybe_count"), .highlight("fastest_lap"),
        ]).get()
        #expect(debrief.observations.count == DebriefCheck.maximumObservations)
        #expect(debrief.observations.last == .highlight(Self.fact("gybe_count")))
    }

    /// Tried with the real model on #309: "First-half rate: 66 spm" followed by "the
    /// second-half rate, 71 spm, was higher than the first-half rate, 66 spm".
    @Test func aHighlightOfAComparedFactIsDropped() throws {
        let debrief = try Self.check([
            .highlight("lap_1_average_speed"), .highlight("distance"),
            .compare("lap_4_average_speed", "lap_1_average_speed", .higher),
        ]).get()
        #expect(
            debrief.observations == [
                .highlight(Self.fact("distance")),
                .compare(Self.fact("lap_4_average_speed"), Self.fact("lap_1_average_speed"), .higher),
            ])
    }

    @Test func fewerThanTwoThatHoldShowNothing() {
        #expect(
            Self.check([.highlight("distance")])
                == .failure(.tooFewObservations(kept: 1, rejected: [])))
        #expect(
            Self.check([.highlight("distance"), .compare("lap_2_average_speed", "lap_1_average_speed", .higher)])
                == .failure(.tooFewObservations(kept: 1, rejected: [.relationDoesNotHold])))
        #expect(Self.check([]) == .failure(.tooFewObservations(kept: 0, rejected: [])))
    }

    /// Review of #309: a free-text title such as "Half the session" carried a number past
    /// the check. Titles are now one of a fixed list; "laps" needs laps.
    @Test func titlesComeFromAFixedListAndLapsNeedsLaps() throws {
        let observations: [DebriefDraft.Observation] = [.highlight("distance"), .highlight("tack_count")]
        #expect(try Self.check(observations, title: .steady).get().suggestedTitle == .steady)
        #expect(try Self.check(observations, title: nil).get().suggestedTitle == nil)
        #expect(try Self.check(observations, title: .laps).get().suggestedTitle == nil)
        let withLaps = DebriefInput(
            sport: .kayak, facts: Self.input.facts + [.init(id: "lap_count", label: "Laps", kind: .count, value: 3)],
            notes: [])
        #expect(DebriefCheck.checkedTitle(.laps, input: withLaps) == .laps)
        #expect(DebriefDraft.Title.allCases.map(\.rawValue) == ["steady", "brisk", "easy", "laps"])
    }

    @Test func promptListsEveryFactWithItsKindAndFormattedValue() {
        let prompt = DebriefCheck.prompt(for: Self.input, format: Self.format)
        #expect(prompt.contains("- Sport: sailing."))
        #expect(prompt.contains("- distance, distance: Distance = 8200 m"))
        #expect(prompt.contains("- fastest_lap, lapNumber: Fastest lap = lap 2"))
        #expect(prompt.contains("- lap_1_average_speed, speed: Lap 1 average speed = 2.5 m/s"))
    }

    /// Real metrics from the fixture, to edit: the memberwise initializer is not public.
    private static func metrics() throws -> LiveMetrics {
        try SessionSelection(session: fixtureSession()).replay.metrics
    }
}
