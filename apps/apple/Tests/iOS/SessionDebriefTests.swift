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
    /// cached the verdict. The store keeps the draft as returned and the card checks it
    /// when it is drawn; a claim holds in every unit setting or in none, so the verdict
    /// never changes with the units.
    func testDraftsAreKeptAsReturnedAndHoldInEveryUnitOrNone() async throws {
        let input = DebriefInput(
            sport: .kayak,
            facts: [
                .init(id: "distance", label: "Distance", kind: .distance, value: 5_000),
                .init(id: "lap_1_average_speed", label: "Lap 1 average speed", kind: .speed, value: 2.0),
                .init(id: "lap_2_average_speed", label: "Lap 2 average speed", kind: .speed, value: 2.02),
                .init(id: "lap_3_average_speed", label: "Lap 3 average speed", kind: .speed, value: 2.2),
            ],
            notes: [])
        // 7.2 and 7.3 km/h, but 3.9 kn both, and only 1 % apart: never "slower".
        let close = DebriefDraft(
            observations: [.highlight("distance"), .compare("lap_1_average_speed", "lap_2_average_speed", .lower)],
            title: nil)
        // 10 % apart, reading differently in every unit.
        let clear = DebriefDraft(
            observations: [.highlight("distance"), .compare("lap_1_average_speed", "lap_3_average_speed", .lower)],
            title: nil)
        for draft in [close, clear] {
            let model = CountingModel(result: .success(draft))
            let store = SessionDebriefStore(model: model)
            let key = SessionDebriefStore.key(sessionID: UUID(), input: input)
            let outcome = await store.outcome(for: key, input: input)
            XCTAssertEqual(outcome, .ready(draft))
            XCTAssertEqual(store.cached(key), .ready(draft))
            _ = await store.outcome(for: key, input: input)
            let calls = await model.calls.count
            XCTAssertEqual(calls, 1)
            for display in Self.displays {
                let debrief = try? SessionDebriefFormat.check(draft, input: input, display: display).get()
                XCTAssertEqual(debrief == nil, draft == close, "\(display.speed)/\(display.distance)")
            }
        }
    }

    /// Every unit setting the app offers.
    private static let displays = SpeedUnit.allCases.flatMap { speed in
        DistanceUnit.allCases.map { LiveDisplay(speed: speed, distance: $0) }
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
        ]
        for (observation, sentence) in sentences {
            XCTAssertEqual(SessionDebriefFormat.sentence(observation, display: display), sentence)
        }
        XCTAssertEqual(
            DebriefDraft.Title.allCases.map(SessionDebriefFormat.title),
            ["Lap session"])
    }

    /// Sixth re-check of #309: the card accepted "average and best 10 s were the same" for
    /// 2.01 and 2.04 m/s (2.0 m/s both), while Ask Your Logbook in knots shows 3.9 and 4.0.
    /// There is no "same" any more, and values that close can't be told apart either way,
    /// in any unit setting.
    func testValuesThatCloseAreNeverCompared() {
        let input = DebriefInput(
            sport: .kayak,
            facts: [
                .init(id: "distance", label: "Distance", kind: .distance, value: 5_000),
                .init(id: "average_speed", label: "Average speed", kind: .speed, value: 2.01),
                .init(id: "max_speed_10s", label: "Best 10-second speed", kind: .speed, value: 2.04),
            ],
            notes: [])
        let metres = LiveDisplay(speed: .metresPerSecond, distance: .metric)
        let knots = LiveDisplay(speed: .knots, distance: .metric)
        XCTAssertEqual(metres.speed(2.01), metres.speed(2.04))
        XCTAssertNotEqual(knots.speed(2.01), knots.speed(2.04))
        for relation in DebriefDraft.Relation.allCases {
            for (a, b) in [("average_speed", "max_speed_10s"), ("max_speed_10s", "average_speed")] {
                let draft = DebriefDraft(observations: [.highlight("distance"), .compare(a, b, relation)], title: nil)
                for display in Self.displays {
                    XCTAssertNil(
                        try? SessionDebriefFormat.check(draft, input: input, display: display).get(),
                        "\(a) \(relation) \(b) in \(display.speed)/\(display.distance)")
                }
            }
        }
    }

    /// Fifth and sixth re-checks of #309: the card printed a planing share the session
    /// screen's Planing time doesn't show: 12.5 % as "13 %" against "(12%)", then 4.6 s of
    /// 40 s as "12%" against "(11%)", the share having gone through ×100 and ÷100. The fact
    /// now holds the analysis's fraction and the card hands it to the screen's formatter.
    func testThePlaningShareReadsAsTheSessionScreenShowsIt() {
        let display = LiveDisplay(speed: .knots, distance: .nauticalMiles)
        let english = Locale(identifier: "en_US")
        for (fraction, screen) in [(60.0 / 480, "12%"), (4.6 / 40, "11%")] {
            XCTAssertEqual(LiveDisplay.planingShare(fraction, locale: english), screen)
            for locale in [english, Locale(identifier: "de_DE")] {
                let share = DebriefInput.Fact(
                    id: "planing_share", label: "Share of observed time planing", kind: .percent, value: fraction)
                let card = SessionDebriefFormat.text(share, display: display, locale: locale)
                XCTAssertEqual(card, LiveDisplay.planingShare(fraction, locale: locale))
                if locale == english { XCTAssertEqual(card, screen) }
                XCTAssertEqual(
                    SessionDebriefFormat.sentence(.highlight(share), display: display, locale: locale),
                    "Share of observed time planing: \(SessionDebriefFormat.unbroken(card)).")
            }
        }
    }
    // MARK: One property over real sessions

    private final class Seeded {
        private var state: UInt64
        init(_ seed: UInt64) { state = seed }
        func next() -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(state >> 11) / Double(1 << 53)
        }
        func pick<T>(_ items: [T]) -> T { items[min(Int(next() * Double(items.count)), items.count - 1)] }
        func range(_ range: ClosedRange<Double>) -> Double {
            range.lowerBound + next() * (range.upperBound - range.lowerBound)
        }
    }

    /// A random recording around a fake origin: GPS at 1 Hz, laps at their own pace (from
    /// equal to far apart, so near ties come up), sometimes a stop, reaches and turns for
    /// the sailing sports with planing bursts for windsurfing, and for the paddling sports
    /// wrist motion whose rate changes halfway by a few percent or not at all, switching
    /// sides for canoe and SUP.
    private static func randomSession(_ random: Seeded) -> RawSession {
        let sport = random.pick(Sport.allCases)
        let duration = random.range(480...1_200).rounded()
        let lapTimes = (0..<random.pick([0, 0, 1, 2, 3, 4])).map { _ in random.range(20...(duration - 20)).rounded() }
            .sorted()
        let base: Double =
            switch sport {
            case .windsurfing: random.range(5...8)
            case .motorboating: random.range(4...12)
            case .sailing: random.range(2...4)
            case .kayak, .canoe, .sup: random.range(1.5...2.5)
            }
        let spread = random.pick([0, 0.01, 0.03, 0.05, 0.08, 0.3])
        let paces = (0...lapTimes.count).map { _ in base * (1 + spread * (random.next() * 2 - 1)) }
        var stop: Range<Double>?
        if random.next() < 0.3 {
            let start = random.range(100...(duration - 200)).rounded()
            stop = start..<(start + random.range(60...150).rounded())
        }
        let leg = random.range(100...200)
        let heading = random.range(0...359)
        var (lat, lon) = (10.0, -30.0)
        var gps: [GPSFix] = []
        for second in 0...Int(duration) {
            let t = Double(second)
            var speed = paces[lapTimes.count { $0 <= t }] * (1 + 0.03 * sin(t / 7))
            var course = (heading + 40 * sin(t / 300) + 360).truncatingRemainder(dividingBy: 360)
            if sport == .sailing || sport == .windsurfing {
                // Reaches back and forth, turning over 6 s.
                let into = t.truncatingRemainder(dividingBy: leg)
                let odd = Int(t / leg) % 2 == 1
                course = heading + (odd ? 180 : 0) - (into < 6 && t >= leg ? (6 - into) / 6 * 180 : 0)
                course = (course + 720).truncatingRemainder(dividingBy: 360)
            }
            if sport == .windsurfing { speed *= t.truncatingRemainder(dividingBy: 140) < 100 ? 1.3 : 0.6 }
            if stop?.contains(t) == true { speed = 0 }
            gps.append(GPSFix(t: t, latitude: lat, longitude: lon, horizontalAccuracy: 5, speed: speed, course: course))
            (lat, lon) = Geo.destination(lat: lat, lon: lon, bearing: course, distance: speed)
        }
        let events =
            [SessionEvent(t: 0, type: .start)] + lapTimes.map { SessionEvent(t: $0, type: .lap) }
            + [SessionEvent(t: duration, type: .stop)]
        var motion: [MotionSample] = []
        if sport.isPaddling {
            let rate = random.range(40...75)
            let later = rate * (1 + random.pick([0, 0.02, 0.04, 0.06, 0.1]))
            let switches = sport != .kayak
            let segments: [PaddleMotionSimulator.Segment] =
                if let stop {
                    [
                        .init(duration: stop.lowerBound, strokeRate: rate),
                        .init(duration: stop.upperBound - stop.lowerBound, strokeRate: 0),
                        .init(duration: duration - stop.upperBound, strokeRate: later, side: switches ? 1 : 0),
                    ]
                } else {
                    [
                        .init(duration: (duration / 2).rounded(), strokeRate: rate),
                        .init(duration: duration - (duration / 2).rounded(), strokeRate: later, side: switches ? 1 : 0),
                    ]
                }
            var simulator = PaddleMotionSimulator(sport: sport, segments: segments)
            simulator.sampleRate = 25
            simulator.seed = UInt64(random.next() * 1_000_000)
            motion = simulator.generate().samples.filter { $0.t >= 0 && $0.t <= duration }
        }
        let meta = RawFormat.Meta(
            sessionId: UUID(), sport: sport, startedAt: 1_000_000, endedAt: 1_000_000 + duration,
            device: RawFormat.Device(kind: "watch", model: "Test", os: "watchOS"),
            app: RawFormat.App(version: "0", build: "test"))
        return RawSession(meta: meta, gps: gps, motion: motion, hr: [], events: events)
    }

    /// A fact as the app shows it, from the session's analysis the way the screens compute
    /// it (SessionDetailView, MotorboatStats, LiveDisplay), never from the fact: the value,
    /// and the session screen's text for it.
    private struct Shown {
        let value: Double
        let screen: (LiveDisplay, Locale) -> String
    }

    /// Every format the app shows a kind of value in, anywhere (the session screen's tiles,
    /// rows and Laps, History, Statistics, Ask Your Logbook), for checking a comparison.
    private static let formats: [DebriefInput.Kind: [(Double, LiveDisplay, Locale) -> String]] = [
        .duration: [{ v, _, _ in Formatting.elapsed(v) }, { v, _, _ in Formatting.duration(v) }],
        .distance: [{ v, d, _ in d.distance(v) }],
        .speed: [{ v, d, _ in d.speed(v) }],
        .count: [{ v, _, _ in "\(Int(v))" }],
        .percent: [{ v, _, l in LiveDisplay.planingShare(v, locale: l) }],
        .angle: [{ v, _, _ in "\(Int(v.rounded()))°" }],
        .strokeRate: [{ v, _, _ in LiveDisplay.strokeRate(v) }],
        .shortLength: [{ v, d, _ in d.distance.shortLength(v).text }],
        .lapNumber: [{ v, _, _ in "lap \(Int(v))" }],
    ]

    /// What the session screen shows for this selection, keyed by fact ID.
    private static func shown(selection: SessionSelection, strokes: StrokeAnalysis?) -> [String: Shown] {
        let metrics = selection.replay.metrics
        var shown: [String: Shown] = [:]
        func time(_ id: String, _ value: Double) {
            shown[id] = Shown(value: value) { _, _ in Formatting.elapsed(value) }
        }
        func speed(_ id: String, _ value: Double?) {
            guard let value else { return }
            shown[id] = Shown(value: value) { d, _ in d.speed(value) }
        }
        func distance(_ id: String, _ value: Double) {
            shown[id] = Shown(value: value) { d, _ in d.distance(value) }
        }
        time("total_time", selection.retainedDuration)
        time("moving_time", metrics.movingTime)
        time("under_way_time", metrics.underWayTime)
        distance("distance", metrics.distance)
        speed("average_speed", metrics.averageSpeed)
        speed("max_speed_10s", metrics.maxSpeed10s)
        speed("max_speed_2s", metrics.maxSpeed2s)
        if !metrics.laps.isEmpty {
            let laps = metrics.laps + [metrics.currentLap]
            shown["lap_count"] = Shown(value: Double(laps.count)) { _, _ in "\(laps.count)" }
            for lap in laps {
                distance("lap_\(lap.index)_distance", lap.distance)
                time("lap_\(lap.index)_moving_time", lap.movingTime)
                // Not on the session screen: the card's speed format.
                speed("lap_\(lap.index)_average_speed", lap.averageSpeed)
            }
        }
        if let categories = metrics.speedCategories {
            speed("best_5x10s", categories.best5x10s)
            speed("best_100m", categories.best100m?.speed)
            speed("best_500m", categories.best500m?.speed)
            speed("best_nautical_mile", categories.nauticalMile?.speed)
            speed("best_hour", categories.hour?.speed)
            speed("alpha_500", categories.alpha500?.speed)
        }
        if let windsurf = selection.windsurfAnalysis() {
            if let planing = windsurf.planing {
                time("planing_time", planing.time)
                // Planing time's "(11%)".
                shown["planing_share"] = Shown(value: planing.fraction) { _, locale in
                    let text = LiveDisplay.planing(planing, locale: locale)
                    return String(text[text.index(after: text.lastIndex(of: "(")!)...].dropLast())
                }
            }
            if let gybes = windsurf.estimatedGybeCount {
                shown["estimated_gybes"] = Shown(value: Double(gybes)) { _, _ in String(gybes) }
            }
        }
        if let strokes, strokes.strokeCount > 0 {
            shown["stroke_count"] = Shown(value: Double(strokes.strokeCount)) { _, _ in
                LiveDisplay.strokeCount(strokes.strokeCount)
            }
            if let rate = strokes.averageStrokeRate {
                shown["average_stroke_rate"] = Shown(value: rate) { _, _ in LiveDisplay.strokeRate(rate) }
            }
            shown["distance_per_stroke"] = Shown(value: metrics.distance / Double(strokes.strokeCount)) { d, _ in
                d.distancePerStroke(distance: metrics.distance, strokes: strokes.strokeCount)
            }
            // Not on the session screen: the stroke rate's format.
            if let halves = strokes.rateHalves {
                shown["stroke_rate_first_half"] = Shown(value: halves.first) { _, _ in LiveDisplay.strokeRate(halves.first) }
                shown["stroke_rate_second_half"] = Shown(value: halves.second) { _, _ in
                    LiveDisplay.strokeRate(halves.second)
                }
            }
        }
        return shown
    }

    /// Fifth and sixth re-checks of #309: one property over random sessions (every sport,
    /// half of them trimmed), analyzed as the session screen analyzes them, and random
    /// drafts, in every unit setting and a locale with a decimal point and one with a comma.
    /// The expected side never reads a fact: it is the screens' own formatting of the
    /// session's own analysis.
    ///
    /// - Every fact is one the screen shows, with the same value.
    /// - A highlight the card accepts prints the session screen's text.
    /// - A comparison the card accepts holds in the session's values, 5 % or more apart,
    ///   and reads differently in every format the app shows, in every unit setting.
    /// - A fastest or slowest lap is that lap, a minute or more long, 5 % or more from every
    ///   other lap the screen lists and reading differently from each in every speed unit.
    func testEveryAcceptedClaimAgreesWithTheAppEverywhere() throws {
        let random = Seeded(0x9E37_79B9_7F4A_7C15)
        let locales = [Locale(identifier: "en_US"), Locale(identifier: "de_DE")]
        var accepted = (highlights: 0, directions: 0, laps: 0, trimmed: 0)
        var withheld = 0
        var factsSeen = Set<String>()
        for _ in 0..<48 {
            let session = Self.randomSession(random)
            let sport = session.meta.sport
            let duration = try XCTUnwrap(session.meta.elapsed)
            var trim: SessionTrim?
            if random.next() < 0.5 {
                let start = random.range(0...(duration * 0.3)).rounded()
                trim = try SessionTrim(start: start, end: duration - random.range(0...(duration * 0.3)).rounded())
            }
            // As SessionDetailView's analysis: one detection, the selection, its strokes.
            let detection = sport.isPaddling ? StrokeAnalysis.detect(session: session) : nil
            let selection = try SessionSelection(session: session, trim: trim, activity: detection?.activity)
            let strokes = detection.map { StrokeAnalysis(detection: $0, sport: sport, selection: selection) }
            let input = DebriefInput(selection: selection, strokes: strokes)
            var shown = Self.shown(selection: selection, strokes: strokes)
            let context = "\(sport), \(trim.map { "trimmed \($0.range)" } ?? "untrimmed")"

            // Laps as the screen's Laps rows list them.
            let metrics = selection.replay.metrics
            let laps = metrics.laps.isEmpty ? [] : metrics.laps + [metrics.currentLap]
            let speeds = laps.compactMap { lap in lap.averageSpeed.map { (lap: lap, speed: $0) } }
            let eligible = speeds.filter { $0.lap.movingTime >= DebriefInput.minimumLapTime }
            for (id, order) in [("fastest_lap", { (a: Double, b: Double) in a > b }), ("slowest_lap", { $0 < $1 })] {
                guard let fact = input.fact(id) else {
                    // Two laps of a minute or more, and still none named: a near tie.
                    if eligible.count >= 2 { withheld += 1 }
                    continue
                }
                accepted.laps += 1
                let named = Int(fact.value)
                guard let top = speeds.first(where: { $0.lap.index == named }) else {
                    XCTFail("\(id) \(named) is no lap the screen lists, \(context)")
                    continue
                }
                XCTAssertGreaterThanOrEqual(top.lap.movingTime, DebriefInput.minimumLapTime, context)
                for other in speeds where other.lap.index != named {
                    let claim = "\(id) \(named) \(top.speed) against lap \(other.lap.index) \(other.speed), \(context)"
                    XCTAssertTrue(order(top.speed, other.speed), claim)
                    XCTAssertGreaterThanOrEqual(
                        abs(top.speed - other.speed), DebriefCheck.minimumDifference * max(top.speed, other.speed), claim)
                    for display in Self.displays {
                        XCTAssertNotEqual(display.speed(top.speed), display.speed(other.speed), claim)
                    }
                }
                shown[id] = Shown(value: Double(named)) { _, _ in "lap \(named)" }
            }

            for fact in input.facts {
                factsSeen.insert(fact.id.replacingOccurrences(of: #"\d+"#, with: "N", options: .regularExpression))
                guard let screen = shown[fact.id] else {
                    XCTFail("\(fact.id) is not a figure the session screen shows, \(context)")
                    continue
                }
                XCTAssertEqual(fact.value.bitPattern, screen.value.bitPattern, "\(fact.id), \(context)")
            }

            // Drafts: two to four observations each, comparisons within a kind, mostly in the
            // right direction so that many are accepted.
            for _ in 0..<8 {
                var observations: [DebriefDraft.Observation] = []
                for _ in 0..<(2 + Int(random.next() * 3)) {
                    let first = random.pick(input.facts)
                    let partners = input.facts.filter { $0.kind == first.kind && $0.id != first.id }
                    if random.next() < 0.3 || partners.isEmpty {
                        observations.append(.highlight(first.id))
                    } else {
                        let second = random.pick(partners)
                        let right: DebriefDraft.Relation = first.value > second.value ? .higher : .lower
                        let wrong: DebriefDraft.Relation = right == .higher ? .lower : .higher
                        observations.append(.compare(first.id, second.id, random.next() < 0.8 ? right : wrong))
                    }
                }
                let draft = DebriefDraft(observations: observations, title: nil)
                for display in Self.displays {
                    for locale in locales {
                        guard
                            let debrief = try? SessionDebriefFormat.check(
                                draft, input: input, display: display, locale: locale
                            ).get()
                        else { continue }
                        if trim != nil { accepted.trimmed += 1 }
                        let place = "\(display.speed)/\(display.distance), \(locale.identifier), \(context)"
                        for observation in debrief.observations {
                            switch observation {
                            case .highlight(let fact):
                                accepted.highlights += 1
                                XCTAssertEqual(
                                    SessionDebriefFormat.text(fact, display: display, locale: locale),
                                    shown[fact.id]?.screen(display, locale), "\(fact.id), \(place)")
                            case .compare(let a, let b, let relation):
                                accepted.directions += 1
                                guard let x = shown[a.id]?.value, let y = shown[b.id]?.value else {
                                    XCTFail("\(a.id) or \(b.id) not shown, \(place)")
                                    continue
                                }
                                let claim = "\(a.id) \(x) \(relation) \(b.id) \(y), \(place)"
                                XCTAssertTrue(relation == .higher ? x > y : x < y, claim)
                                XCTAssertGreaterThanOrEqual(
                                    abs(x - y), DebriefCheck.minimumDifference * max(abs(x), abs(y)), claim)
                                for format in Self.formats[a.kind] ?? [] {
                                    for anywhere in Self.displays {
                                        for anyLocale in locales {
                                            let (p, q) = (format(x, anywhere, anyLocale), format(y, anywhere, anyLocale))
                                            let unit = "\(anywhere.speed)/\(anywhere.distance)"
                                            XCTAssertNotEqual(p, q, "\(claim): \(unit) \(anyLocale.identifier)")
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        XCTAssertGreaterThan(accepted.highlights, 500)
        XCTAssertGreaterThan(accepted.directions, 200)
        XCTAssertGreaterThan(accepted.trimmed, 100)
        XCTAssertGreaterThan(accepted.laps, 5)
        XCTAssertGreaterThan(withheld, 5)
        print("debrief property: \(accepted), withheld laps \(withheld)")
        // Every kind of figure came up: planing, strokes, rate halves, laps, speed bests.
        for id in [
            "planing_share", "planing_time", "stroke_count", "average_stroke_rate", "distance_per_stroke",
            "stroke_rate_first_half", "lap_N_average_speed", "best_Nm", "under_way_time", "total_time", "fastest_lap",
            "slowest_lap",
        ] {
            XCTAssertTrue(factsSeen.contains(id), "no session had \(id): \(factsSeen.sorted())")
        }
    }
}
