import Foundation
import WaterKit
import XCTest

@testable import MadeGood

/// The turnaround alert on the screens and the mirror (docs/metrics.md "Turnaround alert",
/// #273): its text, the optional mirror fields, and showing each alert once on the iPhone.
@MainActor
final class TurnaroundAlertAppTests: XCTestCase {
    func testHeadingBackRejectsATapAcrossTheAutomaticPageChange() {
        let start = ContinuousClock.now
        let alert = HeadingBackGuard(presentedAt: start)
        XCTAssertFalse(alert.acceptsTap(at: start))
        XCTAssertFalse(alert.acceptsTap(at: start.advanced(by: .milliseconds(600))))
        XCTAssertTrue(alert.acceptsTap(at: start.advanced(by: .milliseconds(1500))))
        let repeatTime = start.advanced(by: .seconds(120))
        XCTAssertTrue(alert.acceptsTap(at: repeatTime))
        XCTAssertFalse(HeadingBackGuard(presentedAt: repeatTime).acceptsTap(at: repeatTime))
    }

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
        // After "Heading back", still due: the screens say so instead.
        let headedBack = BackToLaunchReadings(
            estimate(), elapsed: 1200, turnaround: status(margin: -30, due: true), headedBack: true)
        XCTAssertEqual(BackToLaunchText.turnaround(headedBack), "Heading back")
        XCTAssertNil(BackToLaunchReadings(estimate(), elapsed: 1200, headedBack: true).isTurnaroundHeadedBack)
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
        var readings = LiveReadings(nil, turnaroundAlerts: 2, turnaroundHeadedBack: true)
        readings.backToLaunch = BackToLaunchReadings(
            estimate(), elapsed: 1200, turnaround: status(margin: -30, due: true), headedBack: true)
        let snapshot = WorkoutMirrorSnapshot(
            sessionID: UUID(), sequence: 1, sport: .kayak, sentAt: Date(timeIntervalSince1970: 0), readings: readings)
        let data = try JSONEncoder().encode(snapshot)
        XCTAssertEqual(try JSONDecoder().decode(WorkoutMirrorSnapshot.self, from: data).readings, readings)

        // Older: no turnaround fields at all.
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var fields = try XCTUnwrap(object["readings"] as? [String: Any])
        fields["turnaroundAlerts"] = nil
        fields["turnaroundHeadedBack"] = nil
        var launch = try XCTUnwrap(fields["backToLaunch"] as? [String: Any])
        launch["turnaroundMargin"] = nil
        launch["isTurnaroundDue"] = nil
        launch["isTurnaroundHeadedBack"] = nil
        fields["backToLaunch"] = launch
        object["readings"] = fields
        let older = try JSONDecoder().decode(
            WorkoutMirrorSnapshot.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(older.readings.turnaroundAlerts)
        XCTAssertNil(older.readings.turnaroundHeadedBack)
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
        XCTAssertFalse(store.deliver(session: session, alerts: 1, held: true, isDue: true, headedBack: nil))
        XCTAssertTrue(store.shown.isEmpty)
        // Relaunched during the mark: still nothing claimed.
        let relaunched = TurnaroundDelivery(defaults: defaults)
        XCTAssertFalse(relaunched.deliver(session: session, alerts: 1, held: true, isDue: true, headedBack: nil))
        // The mark clears and the boat is still over budget: shown, once.
        XCTAssertTrue(relaunched.deliver(session: session, alerts: 1, held: false, isDue: true, headedBack: nil))
        XCTAssertFalse(relaunched.deliver(session: session, alerts: 1, held: false, isDue: true, headedBack: nil))
        // Cleared while no longer due (heading home): not shown, and not used up either.
        let other = UUID()
        XCTAssertFalse(relaunched.deliver(session: other, alerts: 1, held: true, isDue: true, headedBack: nil))
        XCTAssertFalse(relaunched.deliver(session: other, alerts: 1, held: false, isDue: false, headedBack: nil))
        XCTAssertTrue(relaunched.deliver(session: other, alerts: 2, held: false, isDue: true, headedBack: nil))
        // An old mirror without the field still shows.
        XCTAssertTrue(relaunched.deliver(session: UUID(), alerts: 1, held: false, isDue: nil, headedBack: nil))
    }

    /// Review of #300 (round 3), 4: a man-overboard mark holds the screen while the phone
    /// receives alert 1. The app is closed, the mark cleared, the boat brought back to
    /// launch, and the app reopened on a snapshot still counting 1 alert but no longer due:
    /// the view appearing shows nothing (no "Turn back" at launch) and uses nothing up.
    func testAnAlertPassedOverIsNotShownOnAppearWhenNoLongerDue() {
        let (store, defaults) = delivery()
        let session = UUID()
        XCTAssertFalse(store.deliver(session: session, alerts: 1, held: true, isDue: true, headedBack: nil))
        let reopened = TurnaroundDelivery(defaults: defaults)
        XCTAssertFalse(reopened.deliver(session: session, alerts: 1, held: false, isDue: false, headedBack: nil))
        XCTAssertTrue(reopened.shown.isEmpty)
        XCTAssertTrue(reopened.deliver(session: session, alerts: 2, held: false, isDue: true, headedBack: nil))
    }

    /// Review of #300 (round 4), 5: an open iPhone view last saw count 0, missed the snapshot
    /// that was due, and then sees count 1 with the boat no longer due (back at launch): no
    /// buzz or banner, and the alert is not used up.
    func testACountSeenLateIsNotShownWhenNoLongerDue() {
        let (store, _) = delivery()
        let session = UUID()
        XCTAssertFalse(store.deliver(session: session, alerts: 0, held: false, isDue: false, headedBack: nil))
        XCTAssertFalse(store.deliver(session: session, alerts: 1, held: false, isDue: false, headedBack: nil))
        XCTAssertTrue(store.shown.isEmpty)
    }

    /// Review of #300 (round 5), 5: the view last saw count 1 while not due (so nothing was
    /// shown), and the next snapshot says due with the same count. The change in `isDue`
    /// alone is a change the view acts on, and the alert then shows, once.
    func testAnIsDueOnlyChangeShowsTheAlert() {
        let (store, _) = delivery()
        let session = UUID()
        let notDue = TurnaroundAlertState(session: session, alerts: 1, isDue: false)
        let due = TurnaroundAlertState(session: session, alerts: 1, isDue: true)
        XCTAssertNotEqual(notDue, due)
        func deliver(_ state: TurnaroundAlertState) -> Bool {
            store.deliver(
                session: state.session, alerts: state.alerts, held: false, isDue: state.isDue,
                headedBack: state.headedBack)
        }
        XCTAssertFalse(deliver(notDue))
        XCTAssertTrue(deliver(due))
        XCTAssertFalse(deliver(due))
    }

    /// Review of #300 (round 6), 2: the phone was away when alert 1 fired and the watch user
    /// tapped "Heading back"; the first snapshot after the reconnect carries count 1, due,
    /// and headed back. Nothing is shown or played, and nothing for that session after.
    func testASnapshotThatSaysHeadedBackShowsNothing() {
        let (store, _) = delivery()
        let session = UUID()
        XCTAssertFalse(store.deliver(session: session, alerts: 1, held: false, isDue: true, headedBack: true))
        XCTAssertTrue(store.shown.isEmpty)
        XCTAssertFalse(store.deliver(session: session, alerts: 2, held: false, isDue: true, headedBack: true))
        XCTAssertTrue(store.shown.isEmpty)
        // Not headed back on the watch: shown as before.
        XCTAssertTrue(store.deliver(session: UUID(), alerts: 1, held: false, isDue: true, headedBack: false))
    }

    /// Review of #300 (round 6), 3, and round 7, 2: "Heading back" tapped on the phone, the
    /// command dropped, and the phone relaunched before the next snapshot. Nothing was queued
    /// in memory: a new mirror on the same stored state sends the command again on the first
    /// snapshot that says the watch has not taken it, again on the next (the watch takes it
    /// once), and not once a snapshot says it has.
    func testAHeadingBackTapIsResentAfterARelaunch() {
        let (store, defaults) = delivery()
        let session = UUID()
        store.headBack(session: session)
        // The relaunch: a new store and mirror on the same defaults.
        var sent: [WorkoutMirrorCommand] = []
        let mirror = WatchWorkoutMirror(delivery: TurnaroundDelivery(defaults: defaults)) { sent.append($0) }
        let source = NSObject()
        let connection = ObjectIdentifier(source)
        mirror.connect(connection)
        func snapshot(_ id: UUID, _ sequence: UInt64, headedBack: Bool?) -> WorkoutMirrorSnapshot {
            WorkoutMirrorSnapshot(
                sessionID: id, sequence: sequence, sport: .canoe, sentAt: .now,
                readings: LiveReadings(nil, turnaroundAlerts: 1, turnaroundHeadedBack: headedBack),
                manOverboard: nil, manOverboardMarks: [], manOverboardCleared: [])
        }
        let command = WorkoutMirrorCommand(sessionID: session, kind: .turnaroundHeadingBack)
        mirror.receive(snapshot(session, 1, headedBack: false), from: connection)
        XCTAssertEqual(sent, [command])
        mirror.receive(snapshot(session, 2, headedBack: false), from: connection)
        XCTAssertEqual(sent, [command, command])
        mirror.receive(snapshot(session, 3, headedBack: true), from: connection)
        // The alert off (or an older watch app): nothing to send.
        mirror.receive(snapshot(session, 4, headedBack: nil), from: connection)
        XCTAssertEqual(sent, [command, command])
        // Another session the phone never headed back: nothing.
        let other = WatchWorkoutMirror(delivery: TurnaroundDelivery(defaults: defaults)) { sent.append($0) }
        other.connect(connection)
        other.receive(snapshot(UUID(), 1, headedBack: false), from: connection)
        XCTAssertEqual(sent.count, 2)
        withExtendedLifetime(source) {}
    }

    /// Review of #300 (round 7), 1: the phone shows the banner for a mirrored alert, and the
    /// user taps "Heading back" on the watch. The next snapshot for that session says headed
    /// back, and the banner goes at once rather than staying tappable for the rest of its
    /// timer; likewise when one says no longer due. A snapshot that changes nothing else
    /// keeps it.
    func testAVisibleBannerGoesWhenASnapshotSaysHeadedBackOrNotDue() {
        let (store, _) = delivery()
        let session = UUID()
        let shown = TurnaroundAlertState(session: session, alerts: 1, isDue: true, headedBack: false)
        XCTAssertTrue(
            store.deliver(session: session, alerts: 1, held: false, isDue: true, headedBack: false))
        XCTAssertTrue(store.keepsBanner(shownFor: session, now: shown))
        var unknown = shown
        unknown.isDue = nil
        XCTAssertTrue(store.keepsBanner(shownFor: session, now: unknown))
        var headedBack = shown
        headedBack.headedBack = true
        XCTAssertFalse(store.keepsBanner(shownFor: session, now: headedBack))
        var notDue = shown
        notDue.isDue = false
        XCTAssertFalse(store.keepsBanner(shownFor: session, now: notDue))
        // Another session's readings are not this banner's.
        XCTAssertFalse(store.keepsBanner(shownFor: UUID(), now: shown))
        // "Heading back" tapped on the phone, before the watch confirms.
        store.headBack(session: session)
        XCTAssertFalse(store.keepsBanner(shownFor: session, now: shown))
    }

    /// "Heading back" tapped on a mirroring iPhone: no more of that session's alerts show on
    /// the phone, also after a relaunch and before the watch confirms; other sessions are
    /// unaffected, and the list keeps only the latest sessions.
    func testHeadingBackOnThePhoneStopsItsBanners() {
        let (store, defaults) = delivery()
        let session = UUID()
        XCTAssertTrue(store.deliver(session: session, alerts: 1, held: false, isDue: true, headedBack: nil))
        store.headBack(session: session)
        XCTAssertFalse(store.deliver(session: session, alerts: 2, held: false, isDue: true, headedBack: nil))
        let relaunched = TurnaroundDelivery(defaults: defaults)
        XCTAssertTrue(relaunched.hasHeadedBack(session: session))
        XCTAssertFalse(relaunched.deliver(session: session, alerts: 3, held: false, isDue: true, headedBack: nil))
        XCTAssertTrue(relaunched.deliver(session: UUID(), alerts: 1, held: false, isDue: true, headedBack: nil))
        for _ in 0..<TurnaroundDelivery.limit { relaunched.headBack(session: UUID()) }
        XCTAssertFalse(relaunched.hasHeadedBack(session: session))
    }

    /// The command the iPhone sends the watch for "Heading back" round-trips, and a kind this
    /// build does not know fails to decode, so the watch ignores it.
    func testTheHeadingBackCommandRoundTrips() throws {
        let command = WorkoutMirrorCommand(sessionID: UUID(), kind: .turnaroundHeadingBack)
        let data = try JSONEncoder().encode(command)
        XCTAssertEqual(try JSONDecoder().decode(WorkoutMirrorCommand.self, from: data), command)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["kind"] = "turnaroundTideWarning"
        XCTAssertThrowsError(
            try JSONDecoder().decode(WorkoutMirrorCommand.self, from: JSONSerialization.data(withJSONObject: object)))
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
        // The new record alert is on by default: named only while nothing else is on.
        XCTAssertEqual(AlertsSummary.text(settings, sport: .kayak), "Personal bests")
        settings.recordAlert = false
        XCTAssertEqual(AlertsSummary.text(settings, sport: .kayak), "Off")
        settings.recordAlert = true
        settings.turnaroundMinutes = 90
        XCTAssertEqual(AlertsSummary.text(settings, sport: .kayak), "Turn back 1 h 30 min")
    }
}
