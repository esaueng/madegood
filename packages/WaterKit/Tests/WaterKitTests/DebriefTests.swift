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
        case .percent: "\(Int((fact.value * 100).rounded())) %"
        case .angle: "\(Int(fact.value.rounded()))°"
        case .strokeRate: "\(Int(fact.value.rounded())) spm"
        case .lapNumber: "lap \(Int(fact.value))"
        }
    }

    @Test func fixtureInputHasNoCoordinatesDatesOrIdentifiers() throws {
        let session = try Self.fixtureSession()
        let selection = try SessionSelection(session: session)
        let input = DebriefInput(selection: selection)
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

    /// Fifth re-check of #309: the card's turn count came from an analysis without the Apple
    /// Weather wind, so it said one turn (a dead-run gybe 165°→195° and a tack 315°→045°)
    /// while Moments, once a 000° forecast resolved the wind, listed two maneuvers. Nothing
    /// that depends on the wind direction reaches the debrief now.
    @Test func noFactDependsOnTheWindDirection() throws {
        let course = SyntheticCourse.beat(windFrom: 0, legs: [120, 80, 120], noise: 0)
        let selection = try SessionSelection(session: course.session())
        #expect(selection.sailingAnalysis(windFromDegreesTrue: 0).tackCount > 0)
        let input = DebriefInput(selection: selection)
        let windWords = ["tack", "gybe", "turn", "vmg", "angle", "starboard", "port", "pointing", "axis"]
        for fact in input.facts {
            #expect(!windWords.contains { fact.id.contains($0) }, "\(fact.id)")
        }
        #expect(!input.notes.contains { $0.localizedCaseInsensitiveContains("wind") })
        #expect(input.fact("distance") != nil && input.fact("moving_time") != nil)
    }

    /// Review of #309: with 20 laps the model was told 12, and lap 12 could be called the
    /// fastest when lap 13 was. Only the per-lap figures are capped.
    @Test func lapCountAndFastestCoverEveryLapWhenFiguresAreCapped() throws {
        func lap(_ index: Int, distance: Double, time: Double) -> Lap {
            Lap(index: index, start: 0, end: time, movingTime: time, distance: distance, isAuto: false)
        }
        var metrics = try Self.metrics()
        // Lap 13 is the fastest, lap 20 the slowest (1.0 m/s, against 1.1 for lap 19).
        metrics.laps = (1...20).map { index in
            lap(index, distance: index == 13 ? 900 : 600 - 20 * Double(index), time: 200)
        }
        metrics.currentLap = lap(21, distance: 10, time: 5)
        let input = DebriefInput(
            sport: .kayak, metrics: metrics, totalTime: 4_000, strokes: nil, windsurf: nil)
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
            }(), totalTime: 400, strokes: nil, windsurf: nil)
        #expect(few.fact("lap_count")?.value == 2)
        #expect(few.fact("fastest_lap") == nil)
        #expect(!few.notes.contains { $0.hasPrefix("Figures are listed") })
    }

    private static func lapInput(_ laps: [(speed: Double, time: Double)]) throws -> DebriefInput {
        var metrics = try Self.metrics()
        let all = laps.enumerated().map { offset, lap in
            Lap(
                index: offset + 1, start: 0, end: lap.time, movingTime: lap.time, distance: lap.speed * lap.time,
                isAuto: false)
        }
        metrics.laps = Array(all.dropLast())
        metrics.currentLap = all.last!
        return DebriefInput(
            sport: .sailing, metrics: metrics, totalTime: 10_000, strokes: nil, windsurf: nil)
    }

    /// Re-check of #309: lap 1 (40 s) was left out of the ranking but kept its figures, so
    /// the card could rank lap 2 the fastest and also say lap 1 was faster than lap 2. One
    /// set of laps now gets both figures and ranking.
    @Test func aLapTooShortToRankHasNoFiguresEither() throws {
        let input = try Self.lapInput([(4, 40), (3, 600), (2, 600)])
        #expect(input.fact("lap_count")?.value == 3)
        #expect(input.fact("lap_1_average_speed") == nil)
        #expect(input.fact("lap_1_distance") == nil)
        #expect(input.fact("lap_2_average_speed")?.value == 3)
        // Lap 1 is still on the session screen and faster than lap 2, so no lap is fastest.
        #expect(input.fact("fastest_lap") == nil)
        #expect(input.fact("slowest_lap")?.value == 3)
        #expect(
            input.notes.contains(
                "Laps shorter than a minute have no figures and are never named fastest or slowest."))
        // The model can't compare a lap it has no figures for.
        let draft = DebriefDraft(
            observations: [.compare("lap_1_average_speed", "lap_2_average_speed", .higher)], title: nil)
        #expect(
            DebriefCheck.verify(draft.observations[0], input: input, format: Self.format)
                == .failure(.unknownFact("lap_1_average_speed")))
    }

    /// Third re-check of #309: laps of 40 s at 4 m/s, 600 s at 3 m/s and 600 s at 2 m/s
    /// named lap 2 the lap with the highest average speed, while lap 1, listed on the same
    /// session screen, was faster. A lap is named fastest or slowest only when it beats (or
    /// undercuts) every lap, short ones included, as displayed in every unit.
    @Test(arguments: [
        ([(4.0, 40.0), (3.0, 600.0), (2.0, 600.0)], nil, 3),  // short lap fastest
        ([(1.0, 40.0), (3.0, 600.0), (2.0, 600.0)], 2, nil),  // short lap slowest
        ([(2.5, 40.0), (3.0, 600.0), (2.0, 600.0)], 2, 3),  // short lap in between
        ([(3.0, 40.0), (3.0, 600.0), (2.0, 600.0)], nil, 3),  // short lap reads the same as the fastest
        ([(3.0, 600.0), (2.0, 600.0), (9.0, 30.0)], nil, 2),  // the current lap, short and fastest
    ] as [([(Double, Double)], Int?, Int?)])
    func aShortLapThatWouldBeatTheNamedLapStopsTheRanking(
        laps: [(Double, Double)], fastest: Int?, slowest: Int?
    ) throws {
        let input = try Self.lapInput(laps.map { (speed: $0.0, time: $0.1) })
        #expect(input.fact("fastest_lap").map { Int($0.value) } == fastest)
        #expect(input.fact("slowest_lap").map { Int($0.value) } == slowest)
        // Whatever is named, no lap on the session screen reads faster (or slower) in any unit.
        for unit in SpeedUnit.allCases {
            if let fastest {
                let named = unit.display(laps[fastest - 1].0)
                for (index, lap) in laps.enumerated() where index != fastest - 1 {
                    #expect(lap.0 < laps[fastest - 1].0 && unit.display(lap.0).text != named.text)
                }
            }
            if let slowest {
                let named = unit.display(laps[slowest - 1].0)
                for (index, lap) in laps.enumerated() where index != slowest - 1 {
                    #expect(lap.0 > laps[slowest - 1].0 && unit.display(lap.0).text != named.text)
                }
            }
        }
    }

    /// Re-check of #309: 30.00 and 30.11 m/s are 0.11 apart but both read "108 km/h", and
    /// laps at 2, 3 and 3 m/s had a single "fastest" lap. A lap is ranked only when its
    /// speed reads differently from every other lap's in every unit the app shows. Found
    /// first with the real model: two identical laps were ranked fastest and slowest.
    @Test(arguments: [
        ([30.00, 30.11], nil, nil),
        ([2.0, 3.0, 3.0], nil, 1),
        ([3.0, 3.0], nil, nil),
        ([3.0, 3.0, 2.0], nil, 3),
        ([2.0, 2.5, 3.0], 3, 1),
    ] as [([Double], Int?, Int?)])
    func lapsAreRankedOnlyWhenNoOtherLapReadsTheSame(speeds: [Double], fastest: Int?, slowest: Int?) throws {
        let input = try Self.lapInput(speeds.map { ($0, 600) })
        #expect(input.fact("fastest_lap").map { Int($0.value) } == fastest)
        #expect(input.fact("slowest_lap").map { Int($0.value) } == slowest)
        for unit in SpeedUnit.allCases {
            for (id, rank) in [("fastest_lap", fastest), ("slowest_lap", slowest)] {
                guard let rank else { continue }
                let text = unit.display(speeds[rank - 1]).text
                let others = speeds.indices.filter { $0 != rank - 1 }.map { unit.display(speeds[$0]).text }
                #expect(!others.contains(text), "\(id) reads like another lap in \(unit)")
            }
        }
    }

    /// Sixth re-check of #309: laps at 5.0 and 5.1 m/s were too close to compare, yet the
    /// card highlighted the fastest and the slowest lap. A superlative now follows the
    /// comparison rule: at least 5 % from every other lap, and reading differently from each
    /// in every unit.
    @Test(arguments: [
        ([5.0, 5.1], nil, nil),
        ([5.0, 5.1, 4.0], nil, 3),  // 5.1 is under 5 % above 5.0; 4.0 is clearly the slowest
        ([5.0, 5.3, 4.0], 2, 3),  // 6 % above
        ([5.0, 5.24, 5.6], 3, nil),  // 5.6 is 6 % above 5.24; 5.0 is under 5 % below 5.24
    ] as [([Double], Int?, Int?)])
    func superlativesNeedAClearDifference(speeds: [Double], fastest: Int?, slowest: Int?) throws {
        let input = try Self.lapInput(speeds.map { ($0, 600) })
        #expect(input.fact("fastest_lap").map { Int($0.value) } == fastest)
        #expect(input.fact("slowest_lap").map { Int($0.value) } == slowest)
        for (rank, sign) in [(fastest, 1.0), (slowest, -1.0)] {
            guard let rank else { continue }
            let named = speeds[rank - 1]
            for (index, speed) in speeds.enumerated() where index != rank - 1 {
                #expect(sign * (named - speed) >= DebriefCheck.minimumDifference * max(named, speed))
            }
        }
    }

    /// Sixth re-check of #309: after the opening strokes were trimmed off, the card said 20 %
    /// of strokes were on "the side paddled first", while in the displayed selection that
    /// share was 80 %. The side share is left out.
    @Test func theSideShareIsLeftOut() throws {
        let cycles = (0..<40).map { StrokeDetector.Cycle(t: Double($0), period: $0 == 0 ? nil : 1, side: $0 % 5 == 0 ? 0 : 1) }
        let detection = StrokeAnalysis.Detection(
            cycles: cycles, strokes: cycles.map { StrokeAnalysis.Stroke(t: $0.t, side: $0.side) })
        let strokes = StrokeAnalysis(detection: detection, sport: .sup, distance: 200)
        #expect(strokes.sideBalance != nil)
        let input = DebriefInput(sport: .sup, metrics: try Self.metrics(), totalTime: 600, strokes: strokes, windsurf: nil)
        #expect(input.fact("stroke_count") != nil)
        #expect(!input.facts.contains { $0.id.contains("side") })
    }

    /// Sixth re-check of #309: 4.6 s planing out of 40 s is 11.5 %; the screen showed 11 %,
    /// the card 12 %, because the fact was the fraction times 100 and the card divided back
    /// (0.11500000000000002). The fact is now the analysis's own fraction, unchanged.
    @Test func thePlaningShareIsTheAnalysisFraction() throws {
        var course = SyntheticCourse()
        course.fixes = (0...40).map { time in
            GPSFix(
                t: Double(time), latitude: 0, longitude: 0, horizontalAccuracy: 3,
                speed: (10...14).contains(time) ? 7 : 4, course: 90)
        }
        let selection = try SessionSelection(session: course.session(sport: .windsurfing))
        let planing = try #require(selection.windsurfAnalysis()?.planing)
        let input = DebriefInput(selection: selection)
        let share = try #require(input.fact("planing_share"))
        #expect(share.value.bitPattern == planing.fraction.bitPattern)
        #expect(share.kind == .percent)
    }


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
        #expect(abs(halves.first - 120) < 1e-9, "\(halves.first)")
        #expect(abs(halves.second - 80) < 1e-9, "\(halves.second)")

        let input = DebriefInput(
            sport: .kayak, metrics: try Self.metrics(), totalTime: 480, strokes: strokes,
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
            sport: .sup, metrics: metrics, totalTime: 1_800, strokes: nil, windsurf: nil)
        let values = Set(input.facts.map(\.value))
        for value in [12.345_678, -45.678_901, 141, 177, 211] { #expect(!values.contains(value)) }
        #expect(!input.facts.contains { $0.label.localizedCaseInsensitiveContains("heart") })
    }

    private static func kayak(periods: [Double]) -> StrokeAnalysis {
        var t = 0.0
        var cycles = [StrokeDetector.Cycle(t: 0, period: nil, side: nil)]
        for period in periods {
            t += period
            cycles.append(StrokeDetector.Cycle(t: t, period: period, side: nil))
        }
        let detection = StrokeAnalysis.Detection(
            cycles: cycles, strokes: cycles.map { StrokeAnalysis.Stroke(t: $0.t, side: nil) })
        return StrokeAnalysis(detection: detection, sport: .kayak, distance: 1_000)
    }

    /// Re-check of #309: five kayak cycles in 6 s, then six in 6 s, is 100 then 120 spm.
    /// Averaging the rolling rates bled the slow cycles into the second half (113, then
    /// 110), so the card said the rate fell when it rose.
    @Test func strokeRateHalvesAreStrokesOverTimeAndKeepTheTrend() throws {
        let halves = try #require(Self.kayak(periods: Array(repeating: 1.2, count: 5) + Array(repeating: 1.0, count: 6)).rateHalves)
        #expect(abs(halves.first - 100) < 1e-9, "\(halves.first)")
        #expect(abs(halves.second - 120) < 1e-9, "\(halves.second)")
    }

    /// A cycle across the halfway point is split by time: 1 s, 1 s, 2 s, 1 s, 1 s has its
    /// middle cycle half in each half, so each half has 3 s and 2.5 cycles (5 strokes).
    @Test func aCycleAcrossTheHalfwayPointIsSplitByTime() throws {
        let halves = try #require(Self.kayak(periods: [1, 1, 2, 1, 1]).rateHalves)
        #expect(abs(halves.first - 100) < 1e-9)
        #expect(abs(halves.second - 100) < 1e-9)
    }

    @Test(arguments: 0..<50)
    func strokeRateHalvesFollowTheCadence(seed: Int) throws {
        var state = UInt64(seed + 1) &* 0x9E37_79B9_7F4A_7C15
        func random() -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(state >> 11) / Double(1 << 53)
        }
        let periods = (0..<(8 + seed % 40)).map { _ in 0.8 + random() * 1.2 }
        let strokes = Self.kayak(periods: periods)
        let halves = try #require(strokes.rateHalves)
        let average = try #require(strokes.averageStrokeRate)
        // Equal halves of time: the halves average to the session's rate (each half is
        // rounded to a millionth of a stroke per minute).
        #expect(abs((halves.first + halves.second) / 2 - average) < 1e-6)
        // Speeding up throughout (shorter and shorter periods) never reads as slowing down.
        let faster = Self.kayak(periods: periods.sorted(by: >)).rateHalves!
        #expect(faster.second >= faster.first - 1e-9)
        let slower = Self.kayak(periods: periods.sorted()).rateHalves!
        #expect(slower.second <= slower.first + 1e-9)
        // A steady cadence reads the same in both halves and in the whole session.
        let steadily = Self.kayak(periods: Array(repeating: periods[0], count: periods.count))
        let steady = steadily.rateHalves!
        #expect(steady.first == steady.second)
        #expect(steady.first == steadily.averageStrokeRate)
    }

    /// The three stroke-rate facts, in every ordered pair.
    private static let strokeRatePairs: [(String, String)] = {
        let ids = ["average_stroke_rate", "stroke_rate_first_half", "stroke_rate_second_half"]
        return ids.flatMap { a in ids.filter { $0 != a }.map { (a, $0) } }
    }()

    /// Third re-check of #309: six kayak cycles of 120/67.5 s gave halves of 67.5 and
    /// 67.49999999999999 spm, which the card shows as 68 and 67 spm, so "the stroke rate
    /// fell" passed the check. Fourth re-check: the halves then read 68 spm but the
    /// session's average, computed apart, still read 67, so "the first half, 68 spm, was
    /// higher than the average, 67 spm" passed. All three are now one computation.
    @Test(arguments: [67.5, 67.499_999_75])
    func aSteadyCadenceGivesIdenticalRates(rate: Double) throws {
        let strokes = Self.kayak(periods: Array(repeating: 120 / rate, count: 6))
        let halves = try #require(strokes.rateHalves)
        let average = try #require(strokes.averageStrokeRate)
        #expect(halves.first == average)
        #expect(halves.second == average)
        let input = DebriefInput(
            sport: .kayak, metrics: try Self.metrics(), totalTime: 600, strokes: strokes,
            windsurf: nil)
        for (a, b) in Self.strokeRatePairs {
            for relation in [DebriefDraft.Relation.higher, .lower] {
                #expect(
                    DebriefCheck.verify(.compare(a, b, relation), input: input, format: Self.format)
                        == .failure(.relationDoesNotHold), "\(a) \(relation) than \(b)")
            }
        }
    }

    /// Fifth re-check of #309: rounding each period to whole microseconds reversed a trend.
    /// Three kayak cycles of 1.9200004, 1.9200004 and 1.9199993 s, then 1.9199996, 1.9199996
    /// and 1.9200007 s, are 62.4999989 then 62.5000011 spm (62 then 63), but computed as 63
    /// then 62. Rates now come from the periods as measured. And a difference that small is
    /// no direction at all: neither "higher" nor "lower" holds.
    @Test func ratesComeFromThePeriodsAsMeasured() throws {
        let strokes = Self.kayak(periods: [1.920_000_4, 1.920_000_4, 1.919_999_3, 1.919_999_6, 1.919_999_6, 1.920_000_7])
        let halves = try #require(strokes.rateHalves)
        #expect(halves.first < halves.second, "\(halves.first) then \(halves.second)")
        #expect(abs(halves.first - 360 / 5.760_000_1) < 1e-6)
        #expect(abs(halves.second - 360 / 5.759_999_9) < 1e-6)
        let input = DebriefInput(
            sport: .kayak, metrics: try Self.metrics(), totalTime: 600, strokes: strokes, windsurf: nil)
        for relation in [DebriefDraft.Relation.higher, .lower] {
            #expect(
                DebriefCheck.verify(
                    .compare("stroke_rate_second_half", "stroke_rate_first_half", relation), input: input,
                    format: Self.format) == .failure(.relationDoesNotHold), "\(relation)")
        }
    }

    /// Fifth re-check of #309: a 6.8 s average tack and a 7.2 s average gybe read 0:06 and
    /// 0:07 on the card, which accepted "the tack was shorter" while both maneuver rows show
    /// "7 s". A direction now needs the values to read differently in every format the app
    /// uses, and to differ by at least 5 %.
    @Test func aDirectionMustReadDifferentlyEverywhereAndClearly() {
        func input(_ a: Double, _ b: Double) -> DebriefInput {
            DebriefInput(
                sport: .kayak,
                facts: [
                    .init(id: "a", label: "A", kind: .duration, value: a),
                    .init(id: "b", label: "B", kind: .duration, value: b),
                ],
                notes: [])
        }
        let clock: (DebriefInput.Fact) -> String = { "0:\(String(format: "%02d", Int($0.value)))" }
        let words: (DebriefInput.Fact) -> [String] = { ["\(Int($0.value.rounded())) s"] }
        func verdicts(_ a: Double, _ b: Double) -> [DebriefDraft.Relation] {
            [.higher, .lower].filter {
                (try? DebriefCheck.verify(.compare("a", "b", $0), input: input(a, b), format: clock, alsoShown: words).get())
                    != nil
            }
        }
        #expect(verdicts(6.8, 7.2) == [])  // 0:06 and 0:07, but "7 s" both
        #expect(verdicts(7.2, 6.8) == [])
        #expect(verdicts(20, 20.9) == [])  // 0:20 and 0:20, and under 5 % apart
        #expect(verdicts(40, 41.6) == [])  // reads differently everywhere, but only 3.8 % apart
        #expect(verdicts(40, 42.2) == [.lower])  // 5.2 % apart, and reads differently everywhere
        #expect(verdicts(42.2, 40) == [.higher])
    }

    /// Steady cadences, many of them on a .5 boundary of the displayed spm, never read as
    /// a higher or lower rate between any two of the average and the two halves, with an
    /// even or odd number of cycles.
    @Test(arguments: 0..<200)
    func aSteadyCadenceNeverReadsHigherOrLower(seed: Int) throws {
        var state = UInt64(seed + 7) &* 0x9E37_79B9_7F4A_7C15
        func random() -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(state >> 11) / Double(1 << 53)
        }
        // A third of the seeds land on k + 0.5 spm (20.5 to 149.5), a third a hair below it,
        // the rest anywhere from 20 to 150.
        let whole = Double(20 + Int(random() * 130))
        let rate =
            switch seed % 3 {
            case 0: whole + 0.5
            case 1: whole + 0.499_999_75
            default: 20 + random() * 130
            }
        let count = 4 + Int(random() * 200)
        let strokes = Self.kayak(periods: Array(repeating: 120 / rate, count: count))
        let halves = try #require(strokes.rateHalves)
        let average = try #require(strokes.averageStrokeRate)
        #expect(
            halves.first == average && halves.second == average,
            "\(rate) spm, \(count) cycles: \(halves.first), \(halves.second), average \(average)")
        let input = DebriefInput(
            sport: .kayak, metrics: try Self.metrics(), totalTime: 600, strokes: strokes,
            windsurf: nil)
        for (a, b) in Self.strokeRatePairs {
            for relation in [DebriefDraft.Relation.higher, .lower] {
                #expect(
                    DebriefCheck.verify(.compare(a, b, relation), input: input, format: Self.format)
                        == .failure(.relationDoesNotHold), "\(rate) spm, \(count) cycles, \(a) \(relation) \(b)")
            }
        }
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
        #expect(fixed.cacheKey == "6a3c65065193bdb1")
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
            .init(id: "planing_share", label: "Share of observed time planing", kind: .percent, value: 0.384),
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
        ]).get()
        #expect(
            debrief.observations == [
                .highlight(Self.fact("distance")),
                .compare(Self.fact("lap_1_average_speed"), Self.fact("lap_2_average_speed"), .higher),
                .compare(Self.fact("lap_1_moving_time"), Self.fact("lap_2_moving_time"), .lower),
            ])
    }

    @Test(arguments: [
        // The relation is the wrong way round.
        (DebriefDraft.Observation.compare("lap_2_average_speed", "lap_1_average_speed", .higher), .relationDoesNotHold),
        (.compare("lap_1_moving_time", "lap_2_moving_time", .higher), .relationDoesNotHold),
        // "Higher" or "lower" for values that read the same, or under 5 % apart (2.5, 2.52).
        (.compare("lap_1_average_speed", "lap_3_average_speed", .higher), .relationDoesNotHold),
        (.compare("lap_3_average_speed", "lap_1_average_speed", .lower), .relationDoesNotHold),
        (.compare("lap_1_average_speed", "lap_1_moving_time", .higher), .differentKinds),
        (.compare("distance", "tack_count", .higher), .differentKinds),
        (.compare("fastest_lap", "slowest_lap", .higher), .notComparable),
        (.compare("lap_1_average_speed", "lap_1_average_speed", .higher), .sameFact),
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

    /// Fourth re-check of #309: a lap of 10:00 and one of 10:59 both read "10 min" on the
    /// card while the Laps rows show 10:00 and 10:59. A direction has to hold in every way
    /// the app shows the values.
    @Test func aDirectionMustHoldWhereverTheValuesAreShown() {
        let input = DebriefInput(
            sport: .kayak,
            facts: [
                .init(id: "lap_1_moving_time", label: "Lap 1 moving time", kind: .duration, value: 600),
                .init(id: "lap_2_moving_time", label: "Lap 2 moving time", kind: .duration, value: 659),
            ],
            notes: [])
        let words: (DebriefInput.Fact) -> String = { "\(Int($0.value) / 60) min" }
        let clock: (DebriefInput.Fact) -> [String] = { ["\(Int($0.value) / 60):\(Int($0.value) % 60)"] }
        let shorter = DebriefDraft.Observation.compare("lap_1_moving_time", "lap_2_moving_time", .lower)
        // "10 min" both: no direction.
        #expect(DebriefCheck.verify(shorter, input: input, format: words) == .failure(.relationDoesNotHold))
        // Written the way the Laps rows show them, lap 1 is shorter (by 9 %)...
        #expect((try? DebriefCheck.verify(shorter, input: input, format: { clock($0)[0] }).get()) != nil)
        // ...but not if the card also had to say it in words.
        #expect(
            DebriefCheck.verify(shorter, input: input, format: { clock($0)[0] }, alsoShown: { [words($0)] })
                == .failure(.relationDoesNotHold))
    }

    /// Sixth re-check of #309: the card accepted "average and best 10 s were the same" for
    /// 2.01 and 2.04 m/s (2.0 m/s both), while Ask Your Logbook in knots shows 3.9 and 4.0.
    /// "Same" can't hold in every unit and place, so the model can't say it at all.
    @Test func thereIsNoSame() {
        #expect(DebriefDraft.Relation.allCases == [.higher, .lower])
        #expect(!DebriefCheck.instructions.contains("same when"))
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
    /// the check; the re-check found "Brisk session" possible for a session spent paused.
    /// The only title is now the factual "laps", and it needs laps.
    @Test func theOnlyTitleIsLapsAndItNeedsLaps() throws {
        let observations: [DebriefDraft.Observation] = [.highlight("distance"), .highlight("tack_count")]
        #expect(try Self.check(observations, title: nil).get().suggestedTitle == nil)
        #expect(try Self.check(observations, title: .laps).get().suggestedTitle == nil)
        let withLaps = DebriefInput(
            sport: .kayak, facts: Self.input.facts + [.init(id: "lap_count", label: "Laps", kind: .count, value: 3)],
            notes: [])
        #expect(DebriefCheck.checkedTitle(.laps, input: withLaps) == .laps)
        #expect(DebriefDraft.Title.allCases.map(\.rawValue) == ["laps"])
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
