import Foundation
import FoundationModels
import WaterKit
import XCTest

@testable import MadeGood

/// The session debrief's gates, setting and cache (docs/session-debrief.md), with a fake
/// model: the real one cannot run in CI.
@MainActor
final class SessionDebriefTests: XCTestCase {
    private actor Calls {
        var count = 0
        func add() { count += 1 }
    }

    private struct CountingModel: DebriefModel {
        let calls = Calls()
        var result: Result<DebriefDraft, DebriefModelError>
        var delay: Duration = .zero

        @MainActor var availability: OnDeviceModelAvailability { .available }

        func draft(instructions: String, prompt: String) async throws -> DebriefDraft {
            await calls.add()
            if delay > .zero { try await Task.sleep(for: delay) }
            return try result.get()
        }
    }

    private static let input = DebriefInput(
        sport: .kayak,
        facts: [
            .init(id: "distance", label: "Distance", kind: .distance, value: 5_000),
            .init(id: "moving_time", label: "Moving time", kind: .duration, value: 2_700),
            .init(id: "average_speed", label: "Average speed", kind: .speed, value: 2),
            .init(id: "max_speed_10s", label: "Best 10-second speed", kind: .speed, value: 2.5),
            .init(id: "lap_1_moving_time", label: "Lap 1 moving time", kind: .duration, value: 1_500),
            .init(id: "lap_2_moving_time", label: "Lap 2 moving time", kind: .duration, value: 1_200),
            .init(id: "tack_count", label: "Tacks", kind: .count, value: 6),
            .init(id: "gybe_count", label: "Gybes", kind: .count, value: 2),
            .init(id: "upwind_vmg", label: "VMG upwind", kind: .speed, value: 2),
            .init(id: "lap_count", label: "Number of laps", kind: .count, value: 2),
        ],
        notes: ["Sport: kayaking."])

    /// A value as the card writes it: no break between number and unit.
    private func u(_ value: String) -> String { SessionDebriefFormat.unbroken(value) }

    private static let goodDraft = DebriefDraft(
        observations: [.highlight("distance"), .compare("max_speed_10s", "average_speed", .higher)],
        title: .laps)

    // MARK: Availability hides the setting and the card

    func testEveryUnavailableReasonHidesTheSettingAndTheCard() {
        let unavailable: [(SystemLanguageModel.Availability, Bool, OnDeviceModelAvailability.Reason)] = [
            (.unavailable(.deviceNotEligible), true, .deviceNotEligible),
            (.unavailable(.appleIntelligenceNotEnabled), true, .appleIntelligenceNotEnabled),
            (.unavailable(.modelNotReady), true, .modelNotReady),
            (.available, false, .unsupportedLocale),
        ]
        for (system, supportsLocale, reason) in unavailable {
            let availability = OnDeviceModelAvailability(system, supportsLocale: supportsLocale)
            XCTAssertEqual(availability, .unavailable(reason))
            XCTAssertFalse(SessionDebriefGate.showsSetting(availability), "\(reason)")
            XCTAssertFalse(SessionDebriefGate.showsCard(enabled: true, availability: availability), "\(reason)")
            XCTAssertFalse(SessionDebriefGate.showsCard(enabled: false, availability: availability), "\(reason)")
        }
        let available = OnDeviceModelAvailability(.available, supportsLocale: true)
        XCTAssertEqual(available, .available)
        XCTAssertTrue(SessionDebriefGate.showsSetting(available))
        XCTAssertTrue(SessionDebriefGate.showsCard(enabled: true, availability: available))
        XCTAssertFalse(SessionDebriefGate.showsCard(enabled: false, availability: available))
    }

    // MARK: The setting

    func testSettingIsOffByDefaultAndStaysOutOfWatchSync() throws {
        let suite = "SessionDebriefTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertFalse(SessionDebriefGate.isEnabled(in: defaults))
        defaults.set(true, forKey: UserSettings.Key.sessionDebrief)
        XCTAssertTrue(SessionDebriefGate.isEnabled(in: defaults))
        // Something unexpected stored under the key reads as off.
        defaults.set("yes", forKey: UserSettings.Key.sessionDebrief)
        XCTAssertFalse(SessionDebriefGate.isEnabled(in: defaults))

        // Device-local: never in a snapshot for the watch, and a snapshot from the watch
        // (an older build's or a current one) never sets or clears it.
        XCTAssertFalse(SettingsSync.storedKeys.contains(UserSettings.Key.sessionDebrief))
        var stored: [String: Any] = [UserSettings.Key.sessionDebrief: true]
        let snapshot = SettingsSync.snapshot { stored[$0] }
        XCTAssertNil(snapshot[UserSettings.Key.sessionDebrief])
        let remote: [String: Any] = [
            SettingsSync.Key.revision: 5_000_000_000_000, UserSettings.Key.sessionDebrief: false,
        ]
        _ = SettingsSync.apply(
            remote: remote, now: 1, device: "phone", reading: { stored[$0] }, writing: { stored[$0] = $1 })
        XCTAssertEqual(stored[UserSettings.Key.sessionDebrief] as? Bool, true)
        var fresh: [String: Any] = [:]
        _ = SettingsSync.apply(
            remote: remote, now: 1, device: "phone", reading: { fresh[$0] }, writing: { fresh[$0] = $1 })
        XCTAssertNil(fresh[UserSettings.Key.sessionDebrief])
    }

    // MARK: The cache

    func testSameSessionAndNumbersAreWrittenOnce() async {
        let model = CountingModel(result: .success(Self.goodDraft))
        let store = SessionDebriefStore(model: model)
        let session = UUID()
        let key = SessionDebriefStore.key(sessionID: session, input: Self.input)
        XCTAssertNil(store.cached(key))
        let first = await store.outcome(for: key, input: Self.input)
        XCTAssertEqual(first, .ready(Self.goodDraft))
        let again = await store.outcome(for: key, input: Self.input)
        XCTAssertEqual(again, first)
        var calls = await model.calls.count
        XCTAssertEqual(calls, 1)

        // Other numbers (a trim, a wind edit) or another session ask again.
        var trimmed = Self.input
        trimmed.facts[0].value = 4_000
        let trimmedKey = SessionDebriefStore.key(sessionID: session, input: trimmed)
        XCTAssertNotEqual(trimmedKey, key)
        _ = await store.outcome(for: trimmedKey, input: trimmed)
        _ = await store.outcome(for: SessionDebriefStore.key(sessionID: UUID(), input: Self.input), input: Self.input)
        calls = await model.calls.count
        XCTAssertEqual(calls, 3)
    }

    func testModelErrorsShowNothingAndAreNotRetried() async {
        let model = CountingModel(result: .failure(DebriefModelError()))
        let store = SessionDebriefStore(model: model)
        let key = SessionDebriefStore.key(sessionID: UUID(), input: Self.input)
        let outcome = await store.outcome(for: key, input: Self.input)
        XCTAssertEqual(outcome, .failed)
        _ = await store.outcome(for: key, input: Self.input)
        let calls = await model.calls.count
        XCTAssertEqual(calls, 1)
    }

    /// Re-check of #309: the store checked a draft in the units it was written in and
    /// cached the verdict, so a draft rejected in km/h stayed "unavailable" after a switch to
    /// knots, where it holds. The store now keeps the draft as returned; the card checks it
    /// in the units it is drawn in.
    func testDraftsAreKeptAsReturnedAndCheckedInTheUnitsTheyAreDrawnIn() async throws {
        let input = DebriefInput(
            sport: .kayak,
            facts: [
                .init(id: "distance", label: "Distance", kind: .distance, value: 5_000),
                .init(id: "lap_1_average_speed", label: "Lap 1 average speed", kind: .speed, value: 2.0),
                .init(id: "lap_2_average_speed", label: "Lap 2 average speed", kind: .speed, value: 2.02),
            ],
            notes: [])
        // 7.2 and 7.3 km/h (a kayak's standard units), but 3.9 kn both.
        let draft = DebriefDraft(
            observations: [.highlight("distance"), .compare("lap_1_average_speed", "lap_2_average_speed", .same)],
            title: nil)
        let model = CountingModel(result: .success(draft))
        let store = SessionDebriefStore(model: model)
        let key = SessionDebriefStore.key(sessionID: UUID(), input: input)
        let outcome = await store.outcome(for: key, input: input)
        XCTAssertEqual(outcome, .ready(draft))
        XCTAssertEqual(store.cached(key), .ready(draft))
        func check(_ display: LiveDisplay) -> Debrief? {
            try? SessionDebriefFormat.check(draft, input: input, display: display).get()
        }
        XCTAssertNil(check(LiveDisplay.standard(for: .kayak)))
        XCTAssertNotNil(check(LiveDisplay(speed: .knots, distance: .nauticalMiles)))
        // A draft that holds in no unit is kept too, and not asked for again: the card shows
        // "Debrief unavailable" in every unit.
        let wrong = DebriefDraft(
            observations: [.highlight("distance"), .compare("average_speed", "max_speed_10s", .higher)], title: nil)
        let wrongModel = CountingModel(result: .success(wrong))
        let wrongStore = SessionDebriefStore(model: wrongModel)
        let wrongKey = SessionDebriefStore.key(sessionID: UUID(), input: Self.input)
        _ = await wrongStore.outcome(for: wrongKey, input: Self.input)
        _ = await wrongStore.outcome(for: wrongKey, input: Self.input)
        let calls = await wrongModel.calls.count
        XCTAssertEqual(calls, 1)
        for speed in SpeedUnit.allCases {
            let display = LiveDisplay(speed: speed, distance: .metric)
            XCTAssertNil(
                try? SessionDebriefFormat.check(wrong, input: Self.input, display: display)
                    .get())
        }
    }

    func testClosingTheScreenCancelsWithoutCaching() async {
        let model = CountingModel(result: .success(Self.goodDraft), delay: .seconds(30))
        let store = SessionDebriefStore(model: model)
        let key = SessionDebriefStore.key(sessionID: UUID(), input: Self.input)
        let task = Task { await store.outcome(for: key, input: Self.input) }
        try? await Task.sleep(for: .milliseconds(100))
        task.cancel()
        let outcome = await task.value
        XCTAssertNil(outcome)
        XCTAssertNil(store.cached(key))
    }

    // MARK: Values in the user's units

    func testFactsAreWrittenInTheUsersUnits() {
        let speed = DebriefInput.Fact(id: "average_speed", label: "", kind: .speed, value: 2)
        let distance = DebriefInput.Fact(id: "distance", label: "", kind: .distance, value: 5_000)
        let kilometers = LiveDisplay(speed: .kilometresPerHour, distance: .metric)
        XCTAssertEqual(SessionDebriefFormat.text(speed, display: kilometers), kilometers.speed(2))
        XCTAssertEqual(SessionDebriefFormat.text(distance, display: kilometers), kilometers.distance(5_000))
        let lap = DebriefInput.Fact(id: "fastest_lap", label: "", kind: .lapNumber, value: 3)
        XCTAssertEqual(SessionDebriefFormat.text(lap, display: kilometers), "lap 3")
        let debrief = try? SessionDebriefFormat.check(Self.goodDraft, input: Self.input, display: kilometers).get()
        XCTAssertEqual(
            debrief?.observations.map { SessionDebriefFormat.sentence($0, display: kilometers) },
            [
                "Distance: \(u(kilometers.distance(5_000))).",
                "Best 10-second speed, \(u(kilometers.speed(2.5))), was faster than average speed, \(u(kilometers.speed(2))).",
            ])
        XCTAssertEqual(debrief?.suggestedTitle.map(SessionDebriefFormat.title), "Lap session")
    }

    // MARK: The app writes every word

    /// Review of #309: with free text, "{tack_count}{gybe_count}" showed "62", "−{tack_count}"
    /// showed "−6", and navigation advice passed the word list. The model now only picks
    /// facts and a relation; each sentence is one of these, with the app's values set apart
    /// by commas.
    func testEverySentenceIsAFixedTemplateAroundTheAppsValues() {
        let display = LiveDisplay(speed: .kilometresPerHour, distance: .metric)
        func fact(_ id: String) -> DebriefInput.Fact { Self.input.fact(id)! }
        let sentences: [(Debrief.Observation, String)] = [
            (.highlight(fact("tack_count")), "Tacks: 6."),
            (.compare(fact("tack_count"), fact("gybe_count"), .higher), "Tacks, 6, was higher than gybes, 2."),
            (.compare(fact("gybe_count"), fact("tack_count"), .lower), "Gybes, 2, was lower than tacks, 6."),
            (
                .compare(fact("lap_1_moving_time"), fact("lap_2_moving_time"), .higher),
                "Lap 1 moving time, 25:00, was longer than lap 2 moving time, 20:00."
            ),
            (
                .compare(fact("lap_2_moving_time"), fact("lap_1_moving_time"), .lower),
                "Lap 2 moving time, 20:00, was shorter than lap 1 moving time, 25:00."
            ),
            (
                .compare(fact("average_speed"), fact("max_speed_10s"), .lower),
                "Average speed, \(u(display.speed(2))), was slower than best 10-second speed, \(u(display.speed(2.5)))."
            ),
            (
                .compare(fact("average_speed"), fact("upwind_vmg"), .same),
                "Average speed and VMG upwind were the same, \(u(display.speed(2)))."
            ),
        ]
        for (observation, sentence) in sentences {
            XCTAssertEqual(SessionDebriefFormat.sentence(observation, display: display), sentence)
        }
        XCTAssertEqual(
            DebriefDraft.Title.allCases.map(SessionDebriefFormat.title),
            ["Lap session"])
    }

    /// "The same" is checked in the user's units when the card is drawn, not only in the
    /// units the model was shown.
    func testSameIsCheckedAgainInTheUsersUnits() {
        let input = DebriefInput(
            sport: .kayak,
            facts: [
                .init(id: "distance", label: "Distance", kind: .distance, value: 5_000),
                .init(id: "lap_1_average_speed", label: "Lap 1 average speed", kind: .speed, value: 2.0),
                .init(id: "lap_2_average_speed", label: "Lap 2 average speed", kind: .speed, value: 2.02),
            ],
            notes: [])
        let draft = DebriefDraft(
            observations: [.highlight("distance"), .compare("lap_1_average_speed", "lap_2_average_speed", .same)],
            title: nil)
        for display in [
            LiveDisplay(speed: .kilometresPerHour, distance: .metric), LiveDisplay(speed: .knots, distance: .nauticalMiles),
        ] {
            // 3.9 kn both; 7.2 and 7.3 km/h.
            let readSame = display.speed(2.0) == display.speed(2.02)
            XCTAssertEqual(readSame, display.speed == .knots)
            let result = SessionDebriefFormat.check(draft, input: input, display: display)
            XCTAssertEqual((try? result.get()) != nil, readSame, "\(display.speed(2.0)) vs \(display.speed(2.02))")
        }
    }

    /// Fourth re-check of #309: a lap of 10:00 and one of 10:59 both read "10 min" on the
    /// card, which accepted "were the same" while the session screen's Laps rows show 10:00
    /// and 10:59. For every kind of fact, in every unit, a "same" the card accepts never
    /// reads differently in any of the ways the session screen shows that kind (listed here
    /// from the screen's own code, apart from the debrief's).
    func testSameNeverReadsDifferentlyOnTheSessionScreen() {
        var state: UInt64 = 0x2545_F491_4F6C_DD1D
        func random() -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(state >> 11) / Double(1 << 53)
        }
        let displays = SpeedUnit.allCases.flatMap { speed in
            DistanceUnit.allCases.map { LiveDisplay(speed: speed, distance: $0) }
        }
        typealias Screen = (Double, LiveDisplay) -> [String]
        let kinds: [(kind: DebriefInput.Kind, range: ClosedRange<Double>, whole: Bool, screen: Screen)] = [
            // Stat tiles, Laps rows, splits, tack totals, planing time; session rows and maneuvers.
            (.duration, 0...8_000, false, { v, _ in [Formatting.elapsed(v), Formatting.duration(v)] }),
            (.distance, 0...60_000, false, { v, d in [d.distance(v)] }),
            (.speed, 0...40, false, { v, d in [d.speed(v)] }),
            (.count, 0...60, true, { v, _ in [LiveDisplay.strokeCount(Int(v)), "\(Int(v))"] }),
            // Side balance, speed loss; planing share.
            (
                .percent, 0...100, false,
                { v, _ in ["\(Int(v.rounded())) %", (v / 100).formatted(.percent.precision(.fractionLength(0)))] }
            ),
            (.angle, 0...180, false, { v, _ in ["\(Int(v.rounded()))°"] }),
            (.strokeRate, 10...160, false, { v, _ in [LiveDisplay.strokeRate(v)] }),
            // Per stroke (`LiveDisplay.distancePerStroke`).
            (.shortLength, 0.3...15, false, { v, d in [d.distance.shortLength(v).text] }),
        ]
        // Pairs found by hand: the reviewer's 10:00 and 10:59 ("10 min" both), and a
        // planing share of 12.5 and 13.2 % ("13 %" both; the screen's percentage rounds half
        // to even, "12%").
        let edges: [DebriefInput.Kind: [(Double, Double)]] = [.duration: [(600, 659)], .percent: [(12.5, 13.2)]]
        for (kind, range, whole, screen) in kinds {
            var accepted = 0
            var pairs = edges[kind] ?? []
            for _ in 0..<400 {
                var a = range.lowerBound + random() * (range.upperBound - range.lowerBound)
                let scale = (range.upperBound - range.lowerBound) * pow(10, -1 - 4 * random())
                var b = a + (random() - 0.5) * scale
                if whole { (a, b) = (a.rounded(), b.rounded()) }
                pairs.append((a, max(b, 0)))
            }
            for (a, b) in pairs {
                let input = DebriefInput(
                    sport: .kayak,
                    facts: [
                        .init(id: "a", label: "A", kind: kind, value: a),
                        .init(id: "b", label: "B", kind: kind, value: b),
                        .init(id: "distance", label: "Distance", kind: .distance, value: 1_000),
                    ],
                    notes: [])
                let draft = DebriefDraft(observations: [.compare("a", "b", .same), .highlight("distance")], title: nil)
                for display in displays {
                    guard (try? SessionDebriefFormat.check(draft, input: input, display: display).get()) != nil
                    else { continue }
                    accepted += 1
                    XCTAssertEqual(
                        screen(a, display), screen(b, display),
                        "\(kind) \(a) and \(b) accepted as the same in \(display.speed)/\(display.distance)")
                }
            }
            XCTAssertGreaterThan(accepted, 100, "\(kind): too few accepted pairs to test")
        }
    }

    /// Fifth re-check of #309: 60 s planing in 480 s observed is 12.5 %. The card printed
    /// "13 %" while the session screen's Planing time shows "(12%)" (en_US rounds half to
    /// even). The card now prints the share with the screen's own formatter.
    func testThePlaningShareReadsAsTheSessionScreenShowsIt() {
        let display = LiveDisplay(speed: .knots, distance: .nauticalMiles)
        for locale in [Locale(identifier: "en_US"), Locale(identifier: "de_DE")] {
            let share = DebriefInput.Fact(
                id: "planing_share", label: "Share of observed time planing", kind: .percent, value: 12.5)
            let card = SessionDebriefFormat.text(share, display: display, locale: locale)
            XCTAssertEqual(card, 0.125.formatted(.percent.precision(.fractionLength(0)).locale(locale)))
            XCTAssertEqual(
                SessionDebriefFormat.sentence(.highlight(share), display: display, locale: locale),
                "Share of observed time planing: \(SessionDebriefFormat.unbroken(card)).")
        }
        // The screen's own formatter: 12.5 % rounds half to even.
        XCTAssertEqual(LiveDisplay.planingShare(0.125, locale: Locale(identifier: "en_US")), "12%")
    }

    /// A fact as the app shows it: every place's formatter, the session screen's first.
    /// Written from the screens' own code (SessionDetailView, MotorboatStats, LiveDisplay,
    /// HistoryView, StatisticsView), apart from the debrief's formatters.
    private struct ShownFact {
        typealias Format = (Double, LiveDisplay, Locale) -> String
        let id: String
        let kind: DebriefInput.Kind
        let range: ClosedRange<Double>
        var whole = false
        let formats: [Format]
    }

    private static let shownFacts: [ShownFact] = {
        let elapsed: ShownFact.Format = { v, _, _ in Formatting.elapsed(v) }
        let words: ShownFact.Format = { v, _, _ in Formatting.duration(v) }
        let distance: ShownFact.Format = { v, d, _ in d.distance(v) }
        let speed: ShownFact.Format = { v, d, _ in d.speed(v) }
        let whole: ShownFact.Format = { v, _, _ in "\(Int(v))" }
        let rate: ShownFact.Format = { v, _, _ in LiveDisplay.strokeRate(v) }
        var facts: [ShownFact] = [
            // Moving time: the stat tile; the session's History row and Statistics in words.
            ShownFact(id: "moving_time", kind: .duration, range: 30...20_000, formats: [elapsed, words]),
            ShownFact(id: "total_time", kind: .duration, range: 30...30_000, formats: [elapsed]),
            ShownFact(id: "planing_time", kind: .duration, range: 0...5_000, formats: [elapsed]),
            ShownFact(id: "under_way_time", kind: .duration, range: 0...20_000, formats: [elapsed]),
            ShownFact(id: "distance", kind: .distance, range: 0...60_000, formats: [distance]),
            ShownFact(id: "average_speed", kind: .speed, range: 0...30, formats: [speed]),
            ShownFact(id: "max_speed_10s", kind: .speed, range: 0...30, formats: [speed]),
            ShownFact(id: "best_500m", kind: .speed, range: 0...30, formats: [speed]),
            ShownFact(id: "lap_count", kind: .count, range: 2...40, whole: true, formats: [whole]),
            ShownFact(id: "estimated_gybes", kind: .count, range: 0...40, whole: true, formats: [whole]),
            ShownFact(id: "stroke_count", kind: .count, range: 0...6_000, whole: true, formats: [whole]),
            // Planing time's "(12%)".
            ShownFact(
                id: "planing_share", kind: .percent, range: 0...100,
                formats: [{ v, _, l in (v / 100).formatted(.percent.precision(.fractionLength(0)).locale(l)) }]),
            // Side balance's first figure, "52 / 48 %".
            ShownFact(
                id: "first_side_share", kind: .percent, range: 0...100,
                formats: [{ v, _, _ in "\(Int(v.rounded())) %" }]),
            ShownFact(id: "average_stroke_rate", kind: .strokeRate, range: 10...160, formats: [rate]),
            ShownFact(id: "stroke_rate_first_half", kind: .strokeRate, range: 10...160, formats: [rate]),
            ShownFact(id: "stroke_rate_second_half", kind: .strokeRate, range: 10...160, formats: [rate]),
            ShownFact(
                id: "distance_per_stroke", kind: .shortLength, range: 0.3...15,
                formats: [{ v, d, _ in d.distance.shortLength(v).text }]),
        ]
        for lap in 1...3 {
            facts += [
                ShownFact(id: "lap_\(lap)_moving_time", kind: .duration, range: 60...3_000, formats: [elapsed]),
                ShownFact(id: "lap_\(lap)_distance", kind: .distance, range: 0...10_000, formats: [distance]),
                // Not on the session screen: the card's speed format is the only one.
                ShownFact(id: "lap_\(lap)_average_speed", kind: .speed, range: 0...30, formats: [speed]),
            ]
        }
        return facts
    }()

    /// Fifth re-check of #309: one property over random sessions and random drafts, for every
    /// fact kind, every unit setting, and a locale with a decimal point and one with a comma.
    /// Every claim the card accepts agrees with every format the app shows its values in: a
    /// highlight prints the session screen's own text; "same" reads the same in every format;
    /// "higher" or "lower" reads differently in every format, in the claimed order.
    func testEveryAcceptedClaimAgreesWithEveryFormatTheAppShows() {
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        func random() -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(state >> 11) / Double(1 << 53)
        }
        func pick<T>(_ items: [T]) -> T { items[min(Int(random() * Double(items.count)), items.count - 1)] }
        let displays = SpeedUnit.allCases.flatMap { speed in
            DistanceUnit.allCases.map { LiveDisplay(speed: speed, distance: $0) }
        }
        let locales = [Locale(identifier: "en_US"), Locale(identifier: "de_DE")]
        var accepted = (highlights: 0, same: 0, directions: 0)
        for _ in 0..<300 {
            // A session: a random set of facts, near one another within each kind (one
            // spread per kind, from equal to far apart), so rounding edges come up often.
            var shown: [String: ShownFact] = [:]
            var facts: [DebriefInput.Fact] = []
            var base: [DebriefInput.Kind: (value: Double, spread: Double)] = [:]
            for fact in Self.shownFacts where random() < 0.6 {
                let kind = base[fact.kind] ?? (
                    fact.range.lowerBound + random() * (fact.range.upperBound - fact.range.lowerBound),
                    pick([0, 1e-6, 1e-4, 1e-3, 1e-2, 0.04, 0.06, 0.3]))
                base[fact.kind] = kind
                var value = min(max(kind.value * (1 + (random() * 2 - 1) * kind.spread), fact.range.lowerBound), fact.range.upperBound)
                if fact.whole { value = value.rounded() }
                if random() < 0.15 { value = (value * 2).rounded() / 2 }  // on a .5 boundary
                shown[fact.id] = fact
                facts.append(.init(id: fact.id, label: fact.id, kind: fact.kind, value: value))
            }
            guard facts.count >= 2 else { continue }
            let input = DebriefInput(sport: .kayak, facts: facts, notes: [])
            // A draft: two to four random observations, comparisons within a kind.
            var observations: [DebriefDraft.Observation] = []
            for _ in 0..<(2 + Int(random() * 3)) {
                let first = pick(facts)
                let partners = facts.filter { $0.kind == first.kind && $0.id != first.id }
                if random() < 0.25 || partners.isEmpty {
                    observations.append(.highlight(first.id))
                } else {
                    observations.append(.compare(first.id, pick(partners).id, pick([.higher, .lower, .same])))
                }
            }
            let draft = DebriefDraft(observations: observations, title: nil)
            for display in displays {
                for locale in locales {
                    guard
                        let debrief = try? SessionDebriefFormat.check(
                            draft, input: input, display: display, locale: locale
                        ).get()
                    else { continue }
                    let context = "\(display.speed)/\(display.distance), \(locale.identifier)"
                    for observation in debrief.observations {
                        switch observation {
                        case .highlight(let fact):
                            accepted.highlights += 1
                            let screen = shown[fact.id]!.formats[0](fact.value, display, locale)
                            XCTAssertEqual(
                                SessionDebriefFormat.text(fact, display: display, locale: locale), screen,
                                "\(fact.id) \(fact.value), \(context)")
                        case .compare(let a, let b, let relation):
                            let formats = shown[a.id]!.formats + shown[b.id]!.formats
                            let readings = formats.map { ($0(a.value, display, locale), $0(b.value, display, locale)) }
                            let claim = "\(a.id) \(a.value) \(relation) \(b.id) \(b.value), \(context): \(readings)"
                            switch relation {
                            case .same:
                                accepted.same += 1
                                XCTAssertTrue(readings.allSatisfy { $0.0 == $0.1 }, claim)
                            case .higher, .lower:
                                accepted.directions += 1
                                XCTAssertTrue(readings.allSatisfy { $0.0 != $0.1 }, claim)
                                XCTAssertTrue(relation == .higher ? a.value > b.value : a.value < b.value, claim)
                            }
                        }
                    }
                }
            }
        }
        XCTAssertGreaterThan(accepted.highlights, 100)
        XCTAssertGreaterThan(accepted.same, 100)
        XCTAssertGreaterThan(accepted.directions, 100)
    }
}
