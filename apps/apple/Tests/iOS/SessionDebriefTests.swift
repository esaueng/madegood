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

        @MainActor var availability: DebriefAvailability { .available }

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
        ],
        notes: ["Sport: kayaking."])

    private static let goodDraft = DebriefDraft(
        observations: ["You covered {distance} in {moving_time}.", "Average speed held at {average_speed}."],
        title: "Even paddle")

    // MARK: Availability hides the setting and the card

    func testEveryUnavailableReasonHidesTheSettingAndTheCard() {
        let unavailable: [(SystemLanguageModel.Availability, Bool, DebriefAvailability.Reason)] = [
            (.unavailable(.deviceNotEligible), true, .deviceNotEligible),
            (.unavailable(.appleIntelligenceNotEnabled), true, .appleIntelligenceNotEnabled),
            (.unavailable(.modelNotReady), true, .modelNotReady),
            (.available, false, .unsupportedLocale),
        ]
        for (system, supportsLocale, reason) in unavailable {
            let availability = OnDeviceDebriefModel.availability(system, supportsLocale: supportsLocale)
            XCTAssertEqual(availability, .unavailable(reason))
            XCTAssertFalse(SessionDebriefGate.showsSetting(availability), "\(reason)")
            XCTAssertFalse(SessionDebriefGate.showsCard(enabled: true, availability: availability), "\(reason)")
            XCTAssertFalse(SessionDebriefGate.showsCard(enabled: false, availability: availability), "\(reason)")
        }
        let available = OnDeviceDebriefModel.availability(.available, supportsLocale: true)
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

    func testRejectedOrFailedDraftsShowNothingAndAreNotRetried() async {
        let invented = DebriefDraft(
            observations: ["You covered 5.2 km in {moving_time}.", "Average speed held at {average_speed}."],
            title: nil)
        for result in [Result<DebriefDraft, DebriefModelError>.success(invented), .failure(DebriefModelError())] {
            let model = CountingModel(result: result)
            let store = SessionDebriefStore(model: model)
            let key = SessionDebriefStore.key(sessionID: UUID(), input: Self.input)
            let outcome = await store.outcome(for: key, input: Self.input)
            XCTAssertEqual(outcome, .failed)
            _ = await store.outcome(for: key, input: Self.input)
            let calls = await model.calls.count
            XCTAssertEqual(calls, 1)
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
        let debrief = try? DebriefCheck.check(Self.goodDraft, input: Self.input) {
            SessionDebriefFormat.text($0, display: kilometers)
        }.get()
        XCTAssertEqual(debrief?.observations.first, "You covered \(kilometers.distance(5_000)) in 45 min.")
        XCTAssertEqual(debrief?.suggestedTitle, "Even paddle")
    }
}
