import Foundation
import WaterKit
import XCTest

@testable import MadeGood

/// The turnaround alert on the screens and the mirror (docs/metrics.md "Turnaround alert",
/// #273): its text, the optional mirror fields, and showing each alert once on the iPhone.
@MainActor
final class TurnaroundAlertAppTests: XCTestCase {
    private func estimate(distance: Double = 600, atLaunch: Bool = false) -> ReturnToLaunch.Estimate {
        ReturnToLaunch.Estimate(
            t: 1200, distance: distance, isAtLaunch: atLaunch, bearing: atLaunch ? nil : 270,
            arrow: atLaunch ? nil : 270, isCourseRelative: false, speedTowardLaunch: nil, returnSpeed: 0.8,
            basis: .outbound, timeHome: 750, isObserved: true)
    }

    private func status(margin: Double?, due: Bool, atLaunch: Bool = false) -> TurnaroundAlert.Status {
        TurnaroundAlert.Status(
            distance: 600, isAtLaunch: atLaunch, returnSpeed: 0.5, timeHome: 900, margin: margin, isDue: due)
    }

    func testTurnaroundText() {
        let ahead = BackToLaunchReadings(estimate(), elapsed: 1200, turnaround: status(margin: 720, due: false))
        XCTAssertEqual(BackToLaunchText.turnaround(ahead), "Turn back in 12 min")
        let due = BackToLaunchReadings(estimate(), elapsed: 1200, turnaround: status(margin: -30, due: true))
        XCTAssertEqual(BackToLaunchText.turnaround(due), "Turn back now")
        // Off, or a time home not known yet: no line.
        XCTAssertNil(BackToLaunchText.turnaround(BackToLaunchReadings(estimate(), elapsed: 1200)))
        let unknown = BackToLaunchReadings(estimate(), elapsed: 1200, turnaround: status(margin: nil, due: false))
        XCTAssertNil(BackToLaunchText.turnaround(unknown))
        // Nowhere to turn back to at launch.
        let home = BackToLaunchReadings(
            estimate(distance: 10, atLaunch: true), elapsed: 1200, turnaround: status(margin: nil, due: false))
        XCTAssertNil(BackToLaunchText.turnaround(home))
        XCTAssertEqual(BackToLaunchText.budget(minutes: nil), "Off")
        XCTAssertEqual(BackToLaunchText.budget(minutes: 90), "1 h 30 min")
    }

    /// A return speed of 0 gives an infinite time home and margin: the readings keep it
    /// finite, so the mirror can still encode them.
    func testAnInfiniteMarginStaysEncodable() throws {
        let readings = BackToLaunchReadings(
            estimate(), elapsed: 1200, turnaround: status(margin: -.infinity, due: true))
        XCTAssertEqual(readings.turnaroundMargin, -86_400)
        XCTAssertEqual(readings.isTurnaroundDue, true)
        let data = try JSONEncoder().encode(readings)
        XCTAssertEqual(try JSONDecoder().decode(BackToLaunchReadings.self, from: data), readings)
    }

    /// The new mirror fields are optional: a snapshot from an older watch app (none of them)
    /// decodes with the alert unknown, and one from a newer app with fields this build does
    /// not know still decodes.
    func testMirrorFieldsAreOptionalBothWays() throws {
        var readings = LiveReadings(nil, turnaroundAlerts: 2)
        readings.backToLaunch = BackToLaunchReadings(
            estimate(), elapsed: 1200, turnaround: status(margin: -30, due: true))
        let snapshot = WorkoutMirrorSnapshot(
            sessionID: UUID(), sequence: 1, sport: .kayak, sentAt: Date(timeIntervalSince1970: 0), readings: readings)
        let data = try JSONEncoder().encode(snapshot)
        XCTAssertEqual(try JSONDecoder().decode(WorkoutMirrorSnapshot.self, from: data).readings, readings)

        // Older: no turnaround fields at all.
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var fields = try XCTUnwrap(object["readings"] as? [String: Any])
        fields["turnaroundAlerts"] = nil
        var launch = try XCTUnwrap(fields["backToLaunch"] as? [String: Any])
        launch["turnaroundMargin"] = nil
        launch["isTurnaroundDue"] = nil
        fields["backToLaunch"] = launch
        object["readings"] = fields
        let older = try JSONDecoder().decode(
            WorkoutMirrorSnapshot.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(older.readings.turnaroundAlerts)
        XCTAssertNil(older.readings.backToLaunch?.turnaroundMargin)
        XCTAssertNil(older.readings.backToLaunch.flatMap(BackToLaunchText.turnaround))

        // Newer: fields this build does not know are ignored.
        launch["turnaroundReason"] = "tide"
        fields["backToLaunch"] = launch
        fields["turnaroundAlerts"] = 3
        fields["turnaroundSnoozedUntil"] = 99
        object["readings"] = fields
        let newer = try JSONDecoder().decode(
            WorkoutMirrorSnapshot.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(newer.readings.turnaroundAlerts, 3)
    }

    private func delivery() -> (TurnaroundDelivery, UserDefaults) {
        let name = "TurnaroundAlertAppTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        return (TurnaroundDelivery(defaults: defaults), defaults)
    }

    /// Each alert is shown once per session: not again when the view is recreated, the app
    /// relaunches or the mirror reconnects; a later alert (a repeat) is shown.
    func testEachAlertIsShownOnce() {
        let (store, defaults) = delivery()
        let session = UUID()
        XCTAssertFalse(store.claim(session: session, alerts: nil))
        XCTAssertFalse(store.claim(session: session, alerts: 0))
        XCTAssertFalse(store.claim(session: nil, alerts: 1))
        XCTAssertTrue(store.claim(session: session, alerts: 1))
        XCTAssertFalse(store.claim(session: session, alerts: 1))
        // Relaunched: the same store on disk.
        let relaunched = TurnaroundDelivery(defaults: defaults)
        XCTAssertFalse(relaunched.claim(session: session, alerts: 1))
        // The repeat.
        XCTAssertTrue(relaunched.claim(session: session, alerts: 2))
        XCTAssertFalse(relaunched.claim(session: session, alerts: 2))
        // A mirror first seen after the watch fired three times shows one banner, once.
        let other = UUID()
        XCTAssertTrue(relaunched.claim(session: other, alerts: 3))
        XCTAssertFalse(relaunched.claim(session: other, alerts: 3))
        XCTAssertFalse(relaunched.claim(session: other, alerts: 2))
    }

    /// Review of #300, 2: the iPhone reconnects after the watch fired a turnaround alert and
    /// then marked man overboard, and one snapshot carries both. Nothing is shown or claimed
    /// while the mark holds the screen (the live view plays no haptic then), so the alert is
    /// not used up unseen: once the mark clears it shows, if it is still due.
    func testAnAlertHeldByAManOverboardMarkShowsOnceItClears() {
        let (store, defaults) = delivery()
        let session = UUID()
        XCTAssertFalse(store.deliver(session: session, alerts: 1, held: true, isNew: true, isDue: true))
        XCTAssertTrue(store.shown.isEmpty)
        // Relaunched during the mark: still nothing claimed.
        let relaunched = TurnaroundDelivery(defaults: defaults)
        XCTAssertFalse(relaunched.deliver(session: session, alerts: 1, held: true, isNew: false, isDue: true))
        // The mark clears and the boat is still over budget: shown, once.
        XCTAssertTrue(relaunched.deliver(session: session, alerts: 1, held: false, isNew: false, isDue: true))
        XCTAssertFalse(relaunched.deliver(session: session, alerts: 1, held: false, isNew: false, isDue: true))
        // Cleared while no longer due (heading home): not shown, and not used up either.
        let other = UUID()
        XCTAssertFalse(relaunched.deliver(session: other, alerts: 1, held: true, isNew: true, isDue: true))
        XCTAssertFalse(relaunched.deliver(session: other, alerts: 1, held: false, isNew: false, isDue: false))
        XCTAssertTrue(relaunched.deliver(session: other, alerts: 2, held: false, isNew: true, isDue: false))
    }

    /// Review of #300 (round 3), 4: a man-overboard mark holds the screen while the phone
    /// receives alert 1. The app is closed, the mark cleared, the boat brought back to
    /// launch, and the app reopened on a snapshot still counting 1 alert but no longer due:
    /// the view appearing shows nothing (no "Turn back" at launch) and uses nothing up. An
    /// alert that fires while the view watches shows.
    func testAnAlertPassedOverIsNotShownOnAppearWhenNoLongerDue() {
        let (store, defaults) = delivery()
        let session = UUID()
        typealias State = TurnaroundAlertState
        let before = State(session: session, alerts: 0)
        let fired = State(session: session, alerts: 1)
        XCTAssertTrue(fired.isNew(after: before))
        XCTAssertFalse(store.deliver(session: session, alerts: 1, held: true, isNew: true, isDue: true))
        // Reopened: the view's first look is not a new alert, and the reading says not due.
        let reopened = TurnaroundDelivery(defaults: defaults)
        XCTAssertFalse(fired.isNew(after: fired))
        XCTAssertFalse(reopened.deliver(session: session, alerts: 1, held: false, isNew: false, isDue: false))
        XCTAssertTrue(reopened.shown.isEmpty)
        // A mirror first seen for another session is not a new alert either.
        XCTAssertFalse(fired.isNew(after: State(session: nil, alerts: nil)))
        XCTAssertFalse(fired.isNew(after: State(session: UUID(), alerts: 0)))
        // The next alert fires while the view watches: shown.
        let repeated = State(session: session, alerts: 2)
        XCTAssertTrue(repeated.isNew(after: fired))
        XCTAssertTrue(reopened.deliver(session: session, alerts: 2, held: false, isNew: true, isDue: true))
    }

    /// The store keeps only the latest sessions.
    func testTheStorePrunesItself() {
        let (store, _) = delivery()
        let sessions = (0..<(TurnaroundDelivery.limit + 5)).map { _ in UUID() }
        for session in sessions { XCTAssertTrue(store.claim(session: session, alerts: 1)) }
        XCTAssertEqual(store.shown.count, TurnaroundDelivery.limit)
        XCTAssertEqual(store.shown.last?.session, sessions.last)
        XCTAssertFalse(store.shown.contains { $0.session == sessions[0] })
    }

    func testAlertsSummaryShowsTheBudget() {
        var settings = SportSettings.standard(for: .kayak)
        XCTAssertEqual(AlertsSummary.text(settings, sport: .kayak), "Off")
        settings.turnaroundMinutes = 90
        XCTAssertEqual(AlertsSummary.text(settings, sport: .kayak), "Turn back 1 h 30 min")
    }
}
