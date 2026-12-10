import Foundation
import WaterKit
import XCTest

@testable import MadeGood

/// The records store, its sync from History, and the live new-record alert
/// (docs/metrics.md "Personal records").
@MainActor
final class PersonalRecordsAppTests: XCTestCase {
    private var suites: [String] = []

    override func tearDown() {
        for suite in suites { UserDefaults.standard.removePersistentDomain(forName: suite) }
        suites = []
        super.tearDown()
    }

    private func defaults() throws -> UserDefaults {
        let suite = "PersonalRecordsAppTests.\(UUID().uuidString)"
        suites.append(suite)
        return try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    private static func id(_ n: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-4000-8000-%012d", n))!
    }

    private func session(_ n: Int, _ sport: Sport, startedAt: Double, _ values: [PersonalRecordKind: Double])
        -> PersonalRecordSession
    {
        PersonalRecordSession(sessionId: Self.id(n), sport: sport, startedAt: startedAt, values: values)
    }

    // MARK: Store

    func testTheStoreKeepsRecordsAndLocalSessionsAcrossLaunches() throws {
        let defaults = try defaults()
        let now = Date(timeIntervalSince1970: 10_000)
        let store = PersonalRecordsStore(defaults: defaults, persists: true)
        XCTAssertTrue(store.records(for: .kayak).isEmpty, "no records before the iPhone's")
        store.replace(
            with: PersonalRecordsSnapshot(values: [.kayak: [.paddle500m: 150]], recentSessions: [], computedAt: 1),
            now: now)
        store.remember(session(1, .kayak, startedAt: 9_000, [.paddle500m: 140]), now: now)

        let relaunched = PersonalRecordsStore(defaults: defaults, persists: true)
        XCTAssertEqual(relaunched.records(for: .kayak), [.paddle500m: 140])
        XCTAssertEqual(relaunched.snapshotForWatch?.values, [.kayak: [.paddle500m: 150]])

        // The iPhone's next records include that session: it is no longer kept here.
        relaunched.replace(
            with: PersonalRecordsSnapshot(
                values: [.kayak: [.paddle500m: 145]], recentSessions: [Self.id(1)], computedAt: 2),
            now: now)
        XCTAssertTrue(relaunched.local.isEmpty)
        XCTAssertEqual(relaunched.records(for: .kayak), [.paddle500m: 145])
    }

    func testADemoLaunchNeitherReadsNorWritesNorSendsRecords() throws {
        let defaults = try defaults()
        let stored = PersonalRecordsStore(defaults: defaults, persists: true)
        stored.replace(with: PersonalRecordsSnapshot(values: [.sup: [.longestTime: 60]], recentSessions: [], computedAt: 1))

        let demo = PersonalRecordsStore(defaults: defaults, persists: false)
        XCTAssertNil(demo.snapshot)
        demo.replace(with: PersonalRecordsSnapshot(values: [.sup: [.longestTime: 5]], recentSessions: [], computedAt: 2))
        XCTAssertEqual(demo.records(for: .sup), [.longestTime: 5])
        XCTAssertNil(demo.snapshotForWatch, "a demo library's records must never reach the watch")
        XCTAssertEqual(PersonalRecordsStore(defaults: defaults, persists: true).records(for: .sup), [.longestTime: 60])

        XCTAssertFalse(PersonalRecordsStore.persists(arguments: ["-demoSession"]))
        XCTAssertTrue(PersonalRecordsStore.persists(arguments: []))
        // Review of #304: the off-water demo keeps its own History but used the real records,
        // so its synthetic 249 m outing could replace a real one and reach the watch.
        XCTAssertFalse(PersonalRecordsStore.persists(arguments: ["-demoOffWater"]))
        XCTAssertFalse(PersonalRecordsStore.persists(arguments: ["-demoMoments", "-demoHistoryNamespace", "x"]))
    }

    func testTheWatchKeepsItsCopyWithoutRecordsAndDropsOneItCannotRead() throws {
        let store = PersonalRecordsStore(defaults: try defaults(), persists: true)
        let snapshot = PersonalRecordsSnapshot(values: [.windsurfing: [.speed2s: 12]], recentSessions: [], computedAt: 1)
        store.receive(snapshot.propertyList)
        XCTAssertEqual(store.records(for: .windsurfing), [.speed2s: 12])
        // An iPhone app from before records sends none: keep the copy.
        store.receive(nil)
        XCTAssertEqual(store.records(for: .windsurfing), [.speed2s: 12])
        // A newer format: no records rather than stale ones.
        var newer = snapshot.propertyList
        newer["version"] = 2
        store.receive(newer)
        XCTAssertNil(store.snapshot)
        XCTAssertTrue(store.records(for: .windsurfing).isEmpty)
    }

    func testReplaceReportsOnlyRealChanges() throws {
        let store = PersonalRecordsStore(defaults: try defaults(), persists: true)
        let first = PersonalRecordsSnapshot(values: [.canoe: [.paddle1km: 300]], recentSessions: [Self.id(1)], computedAt: 1)
        XCTAssertTrue(store.replace(with: first))
        var later = first
        later.computedAt = 50
        XCTAssertFalse(store.replace(with: later), "a recomputation with the same records is not sent again")
        later.recentSessions.insert(Self.id(2))
        XCTAssertTrue(store.replace(with: later))
    }

    // MARK: Sync from History

    func testRecordsWaitForHistoryToFinishAnalyzing() throws {
        let store = PersonalRecordsStore(defaults: try defaults(), persists: true)
        let now = Date(timeIntervalSince1970: 1_000)
        let sessions = [
            session(1, .kayak, startedAt: 100, [.paddle500m: 150]),
            session(2, .kayak, startedAt: 200, [.paddle500m: 140]),
        ]
        // Half analyzed: a record would look easier to beat than it is.
        PersonalRecordsSync.update(.init(sessions: [sessions[0]], complete: false), store: store, now: now)
        XCTAssertNil(store.snapshot)
        PersonalRecordsSync.update(.init(sessions: sessions, complete: true), store: store, now: now)
        XCTAssertEqual(store.records(for: .kayak), [.paddle500m: 140])
        XCTAssertEqual(store.snapshot?.recentSessions, [Self.id(1), Self.id(2)])
        // The record session is deleted: the next best.
        PersonalRecordsSync.update(.init(sessions: [sessions[0]], complete: true), store: store, now: now)
        XCTAssertEqual(store.records(for: .kayak), [.paddle500m: 150])
    }

    // MARK: Live alert

    private final class Log {
        var haptics: [Haptics.Event] = []
    }

    private final class FakeSynthesizer: CueSynthesizer {
        var spoken: [String] = []
        var speaking = false
        var onEvent: ((CueSynthesizerEvent) -> Void)?
        var isSpeaking: Bool { speaking }
        func speak(_ text: String) {
            spoken.append(text)
            speaking = true
        }
        func stopNow() { speaking = false }
    }

    private final class FakeSession: CueAudioSession {
        func activate() -> Bool { true }
        func deactivate() {}
    }

    /// A snapshot settled through `settledThrough` (by default its latest fix: nothing left
    /// for a rollback to take back). Its 500 m ends at `best500Ends` (by default it starts
    /// at 0) and is settled, as the engine reports it, once that end is.
    private func metrics(
        elapsed: Double, movingTime: Double, distance: Double = 0, best500: Double? = nil,
        best500Ends: Double? = nil, settledThrough: Double? = nil
    ) -> LiveMetrics {
        var metrics = SessionEngine(sport: .sailing).snapshot
        metrics.elapsed = elapsed
        metrics.movingTime = movingTime
        metrics.distance = distance
        let through = settledThrough ?? elapsed
        metrics.settled = SettledTotals(through: through, movingTime: movingTime, distance: distance)
        // As the engine reports a fix at `elapsed`: the step to it.
        metrics.credited = [MovementCredit(from: elapsed, t: elapsed, movingTime: movingTime, distance: distance)]
        metrics.latestFixTime = elapsed
        if let best500 {
            let end = best500Ends ?? best500
            let best = PaddlingDistanceBests(
                best500m: PaddlingDistanceBest(distance: 500, time: best500, range: (end - best500)...end))
            metrics.paddlingBests = best
            if end <= through { metrics.settled?.paddlingBests = best }
        }
        return metrics
    }

    func testARecordAlertTapsShowsAndSpeaksWhenCuesAreOn() throws {
        let synthesizer = FakeSynthesizer()
        let speaker = CueSpeaker(synthesizer: synthesizer, session: FakeSession(), blockers: { _ in .none })
        let log = Log()
        var settings = SportSettings.standard(for: .sailing)
        settings.spokenCues.onLap = true
        var cues = SessionCues(sport: .sailing, settings: settings, speaker: speaker, haptic: { log.haptics.append($0) })
        var alerts = try XCTUnwrap(
            SessionRecordAlerts(
                sport: .sailing, settings: settings, records: { [.longestTime: 3_600] }, speaker: speaker,
                haptic: { log.haptics.append($0) }))

        XCTAssertNil(alerts.update(metrics(elapsed: 3_500, movingTime: 3_500), cues: &cues))
        let played = try XCTUnwrap(alerts.update(metrics(elapsed: 3_700, movingTime: 3_601), cues: &cues))
        XCTAssertEqual(played.alert.kinds, [.longestTime])
        XCTAssertEqual(played.cue, .spoken)
        XCTAssertEqual(log.haptics, [.personalRecord])
        XCTAssertEqual(synthesizer.spoken, ["New personal best. Longest session, 1 hour."])
        // Once a session.
        XCTAssertNil(alerts.update(metrics(elapsed: 4_000, movingTime: 3_900), cues: &cues))
        XCTAssertEqual(log.haptics.count, 1)
    }

    func testWithCuesOffTheAlertStillTapsButSaysNothing() throws {
        let synthesizer = FakeSynthesizer()
        let speaker = CueSpeaker(synthesizer: synthesizer, session: FakeSession(), blockers: { _ in .none })
        let log = Log()
        let settings = SportSettings.standard(for: .sailing)
        var cues = SessionCues(sport: .sailing, settings: settings, speaker: speaker)
        XCTAssertNil(cues)
        var alerts = try XCTUnwrap(
            SessionRecordAlerts(
                sport: .sailing, settings: settings, records: { [.longestTime: 60] }, speaker: speaker,
                haptic: { log.haptics.append($0) }))
        XCTAssertEqual(alerts.update(metrics(elapsed: 100, movingTime: 61), cues: &cues)?.cue, .notSpoken)
        XCTAssertEqual(log.haptics, [.personalRecord])
        XCTAssertTrue(synthesizer.spoken.isEmpty)
    }

    func testUnderWaterLockTheAlertTapsAndItsBannerSaysTheCueWasMuted() throws {
        let synthesizer = FakeSynthesizer()
        let speaker = CueSpeaker(
            synthesizer: synthesizer, session: FakeSession(), blockers: { _ in SpokenCueBlockers(speakerUnavailable: true) })
        let log = Log()
        var settings = SportSettings.standard(for: .kayak)
        settings.spokenCues.onLap = true
        var cues = SessionCues(sport: .kayak, settings: settings, speaker: speaker)
        var alerts = try XCTUnwrap(
            SessionRecordAlerts(
                sport: .kayak, settings: settings, records: { [.longestTime: 60] }, speaker: speaker,
                haptic: { log.haptics.append($0) }))
        let played = try XCTUnwrap(alerts.update(metrics(elapsed: 100, movingTime: 61), cues: &cues))
        XCTAssertEqual(played.cue, .muted(.waterLock))
        XCTAssertEqual(log.haptics, [.personalRecord])
        XCTAssertTrue(synthesizer.spoken.isEmpty)

        let banner = LiveBanner.personalRecord(
            .init(id: 3, alert: played.alert, cue: played.cue), display: .standard(for: .kayak))
        XCTAssertEqual(banner.text, "New personal best · Longest session")
        XCTAssertEqual(banner.note, "Cue muted: water lock")
        XCTAssertEqual(banner.kind, .personalRecord)
        XCTAssertTrue(banner.announces, "nothing was spoken, so VoiceOver reads it")
        XCTAssertTrue(banner.kind > .distanceAlert, "a distance alert in the same second does not cover it")
    }

    func testNoAlertWhenOffOrWithoutRecords() throws {
        var off = SportSettings.standard(for: .kayak)
        off.recordAlert = false
        XCTAssertNil(SessionRecordAlerts(sport: .kayak, settings: off, records: { [.longestTime: 60] }))
        // The first session, or a watch the iPhone has not sent records to: nothing to beat.
        var none = try XCTUnwrap(SessionRecordAlerts(sport: .kayak, settings: .standard(for: .kayak), records: { [:] }))
        var cues: SessionCues?
        XCTAssertNil(none.update(metrics(elapsed: 3_600, movingTime: 3_600, distance: 9_000), cues: &cues))
    }

    func testARecordTheIPhoneSendsMidSessionCountsAtOnce() throws {
        // Review of #304: the watch starts against a 150 s 500 m; the iPhone restores a 120 s
        // session and sends it before the paddler finishes 500 m in 140 s. No false record.
        let store = PersonalRecordsStore(defaults: try defaults(), persists: true)
        store.receive(
            PersonalRecordsSnapshot(values: [.kayak: [.paddle500m: 150]], recentSessions: [], computedAt: 1)
                .propertyList)
        let log = Log()
        var alerts = try XCTUnwrap(
            SessionRecordAlerts(
                sport: .kayak, settings: .standard(for: .kayak), records: { store.records(for: .kayak) },
                speaker: CueSpeaker(synthesizer: FakeSynthesizer(), session: FakeSession(), blockers: { _ in .none }),
                haptic: { log.haptics.append($0) }))
        var cues: SessionCues?
        store.receive(
            PersonalRecordsSnapshot(values: [.kayak: [.paddle500m: 120]], recentSessions: [], computedAt: 2)
                .propertyList)
        XCTAssertNil(alerts.update(metrics(elapsed: 300, movingTime: 300, best500: 140), cues: &cues))
        XCTAssertTrue(log.haptics.isEmpty)
        // Beating the newer one still counts.
        XCTAssertEqual(alerts.update(metrics(elapsed: 400, movingTime: 400, best500: 110), cues: &cues)?.alert.kinds, [.paddle500m])
    }

    func testARecordBeatenUnderManOverboardInTheGapIsNeverPlayed() throws {
        // Review of #304: one record at 100 s; a second at 110 s under a man-overboard mark,
        // cleared at 125 s. It must not play once the 30 s gap is over (130 s).
        var blockers = SpokenCueBlockers.none
        let speaker = CueSpeaker(synthesizer: FakeSynthesizer(), session: FakeSession(), blockers: { _ in blockers })
        let log = Log()
        var alerts = try XCTUnwrap(
            SessionRecordAlerts(
                sport: .sailing, settings: .standard(for: .sailing),
                records: { [.longestTime: 60, .longestDistance: 1_000] }, speaker: speaker,
                haptic: { log.haptics.append($0) }))
        var cues: SessionCues?
        XCTAssertNotNil(alerts.update(metrics(elapsed: 100, movingTime: 61, distance: 900), cues: &cues))
        blockers = SpokenCueBlockers(manOverboard: true)
        XCTAssertNil(alerts.update(metrics(elapsed: 110, movingTime: 70, distance: 1_001), cues: &cues))
        blockers = .none
        for t in stride(from: 125.0, through: 200, by: 5) {
            XCTAssertNil(
                alerts.update(metrics(elapsed: t, movingTime: t - 40, distance: 1_002 + t), cues: &cues), "played at \(t) s")
        }
        XCTAssertEqual(log.haptics, [.personalRecord])
    }

    func testARecordCrossedUnderManOverboardIsNotPlayedOnceItSettles() throws {
        // Review of #304 at 383dc7f: a 200 s record, man overboard from 195 s to 215 s. The
        // live 500 m crosses it at 201 s, under the mark, its span ending then; settled 75 s
        // behind, it settles at 276 s, after the mark. The safety check saw only settled
        // values, so it played then.
        var blockers = SpokenCueBlockers.none
        let speaker = CueSpeaker(synthesizer: FakeSynthesizer(), session: FakeSession(), blockers: { _ in blockers })
        let log = Log()
        var alerts = try XCTUnwrap(
            SessionRecordAlerts(
                sport: .kayak, settings: .standard(for: .kayak), records: { [.paddle500m: 200] }, speaker: speaker,
                haptic: { log.haptics.append($0) }, anchorArmed: { false }))
        var cues: SessionCues?
        XCTAssertNil(alerts.update(metrics(elapsed: 190, movingTime: 190, settledThrough: 115), cues: &cues))
        blockers = SpokenCueBlockers(manOverboard: true)
        let crossing = metrics(elapsed: 201, movingTime: 201, best500: 199.6, best500Ends: 201, settledThrough: 126)
        XCTAssertNil(crossing.settled?.paddlingBests, "not settled when crossed")
        XCTAssertNil(alerts.update(crossing, cues: &cues))
        blockers = .none
        for t in stride(from: 215.0, through: 300, by: 1) {
            let later = metrics(elapsed: t, movingTime: t, best500: 199.6, best500Ends: 201, settledThrough: t - 75)
            XCTAssertNil(alerts.update(later, cues: &cues), "played at \(t) s")
        }
        XCTAssertEqual(log.haptics, [])
    }

    func testOnTheIPhoneARecordCrossedWhileItsAnchorWatchIsArmedIsDropped() throws {
        // The iPhone plays no record alert while its own anchor watch is armed (sounding or
        // not), read locally at every fix; a record crossed then is dropped, and one crossed
        // after it is disarmed (and the 30 s after) is announced.
        var armed = true
        let speaker = CueSpeaker(
            synthesizer: FakeSynthesizer(), session: FakeSession(), blockers: { _ in SpokenCueBlockers.none })
        let log = Log()
        var alerts = try XCTUnwrap(
            SessionRecordAlerts(
                sport: .sailing, settings: .standard(for: .sailing),
                records: { [.longestTime: 200, .longestDistance: 1_000] }, speaker: speaker,
                haptic: { log.haptics.append($0) }, anchorArmed: { armed }))
        var cues: SessionCues?
        XCTAssertNil(alerts.update(metrics(elapsed: 150, movingTime: 150, distance: 500), cues: &cues))
        XCTAssertNil(alerts.update(metrics(elapsed: 201, movingTime: 201, distance: 600), cues: &cues))
        armed = false
        for t in stride(from: 300.0, through: 399, by: 1) {
            XCTAssertNil(
                alerts.update(metrics(elapsed: t, movingTime: t, distance: 600), cues: &cues), "played at \(t) s")
        }
        let next = try XCTUnwrap(alerts.update(metrics(elapsed: 400, movingTime: 400, distance: 1_001), cues: &cues))
        XCTAssertEqual(next.alert.kinds, [.longestDistance])
        XCTAssertEqual(log.haptics, [.personalRecord])
    }

    func testSafetyAlertsWinAndTheRecordIsDroppedNotQueued() throws {
        var blockers = SpokenCueBlockers(manOverboard: true)
        let synthesizer = FakeSynthesizer()
        let speaker = CueSpeaker(synthesizer: synthesizer, session: FakeSession(), blockers: { _ in blockers })
        let log = Log()
        var settings = SportSettings.standard(for: .sailing)
        settings.spokenCues.onLap = true
        var cues = SessionCues(sport: .sailing, settings: settings, speaker: speaker)
        var alerts = try XCTUnwrap(
            SessionRecordAlerts(
                sport: .sailing, settings: settings, records: { [.longestTime: 60, .longestDistance: 100] },
                speaker: speaker, haptic: { log.haptics.append($0) }))
        XCTAssertNil(alerts.update(metrics(elapsed: 100, movingTime: 61), cues: &cues))
        // Cleared later: the dropped record does not come back late.
        blockers = .none
        XCTAssertNil(alerts.update(metrics(elapsed: 200, movingTime: 70), cues: &cues))
        XCTAssertTrue(log.haptics.isEmpty)
        XCTAssertTrue(synthesizer.spoken.isEmpty)
    }

    func testOnlySafetyOwnsAttentionNotAMutedSpeaker() {
        var blockers = SpokenCueBlockers(speakerUnavailable: true)
        let synthesizer = FakeSynthesizer()
        let speaker = CueSpeaker(synthesizer: synthesizer, session: FakeSession(), blockers: { _ in blockers })
        // Water lock silences speech, but the taps and banner still matter.
        XCTAssertTrue(speaker.isBlocked)
        XCTAssertFalse(speaker.safetyOwnsAttention)
        blockers = SpokenCueBlockers(anchorAlarm: true)
        XCTAssertTrue(speaker.safetyOwnsAttention)
        blockers = .none
        XCTAssertTrue(speaker.speak("Turn back now", priority: .safety))
        XCTAssertTrue(speaker.safetyOwnsAttention, "a safety cue still speaking")
        speaker.stop()
        XCTAssertTrue(speaker.speak("Lap 2"))
        XCTAssertFalse(speaker.safetyOwnsAttention)
        XCTAssertTrue(speaker.holdingCues { speaker.safetyOwnsAttention }, "a man-overboard press in progress")
    }

    // MARK: Text

    func testTwelveHoursThroughTheRecorderStayCheap() throws {
        // Review of #304 at 533487f: the recorder copied its record alerts out and back at
        // every fix, so the watch's history (which grows at every fix) was copied each time:
        // quadratic over a session (1.9 s for 12 h at 1 Hz in a debug simulator build, against
        // 0.09 s in place). Through the recorder's own check, 12 h must stay well under that.
        let recorder = SessionRecorder()
        let settings = SportSettings.standard(for: .kayak)
        recorder.recordAlerts = try XCTUnwrap(
            SessionRecordAlerts(
                sport: .kayak, settings: settings, records: { [.longestTime: 100_000, .longestDistance: 1e9] },
                speaker: CueSpeaker(synthesizer: FakeSynthesizer(), session: FakeSession(), blockers: { _ in .none }),
                haptic: { _ in }, anchorArmed: { false }))
        var snapshot = metrics(elapsed: 0, movingTime: 0)
        let clock = ContinuousClock()
        let elapsed = clock.measure {
            for second in 0...43_200 {
                let t = Double(second)
                snapshot.elapsed = t
                snapshot.movingTime = t
                snapshot.distance = 2 * t
                snapshot.settled = SettledTotals(through: t, movingTime: t, distance: 2 * t)
                snapshot.credited = [MovementCredit(from: t - 1, t: t, movingTime: t, distance: 2 * t)]
                snapshot.latestFixTime = t
                recorder.checkPersonalRecords(snapshot)
            }
        }
        XCTAssertLessThan(elapsed, .milliseconds(750), "\(elapsed)")
        XCTAssertNil(recorder.personalRecordAlert)
    }

    func testBannerAndSummaryText() {
        let alert = PersonalRecordAlert(kinds: [.speed2s, .alpha500], values: [.speed2s: 10, .alpha500: 9])
        XCTAssertEqual(alert.bannerText, "New personal bests · 2 s, Alpha 500")
        XCTAssertEqual(
            PersonalRecordAlert(kinds: [.paddle1km], values: [.paddle1km: 301.4]).accessibilityText(
                display: .standard(for: .kayak)),
            "New personal best. 1 km, 5:01")
        // On by default, it reads as "Records" rather than "Off"; other alerts lead.
        XCTAssertEqual(AlertsSummary.text(.standard(for: .sup), sport: .sup), "Records")
        var off = SportSettings.standard(for: .sup)
        off.recordAlert = false
        XCTAssertEqual(AlertsSummary.text(off, sport: .sup), "Off")
        var cues = SportSettings.standard(for: .sup)
        cues.spokenCues.onLap = true
        XCTAssertEqual(AlertsSummary.text(cues, sport: .sup), "Cues")
    }

    func testRecordsPageGroupsEachSportsRecords() {
        XCTAssertEqual(RecordsView.groups(for: .kayak).flatMap(\.kinds), PersonalRecordKind.kinds(for: .kayak))
        XCTAssertEqual(
            RecordsView.groups(for: .windsurfing).flatMap(\.kinds), PersonalRecordKind.kinds(for: .windsurfing))
        XCTAssertEqual(RecordsView.groups(for: .sailing).flatMap(\.kinds), PersonalRecordKind.kinds(for: .sailing))
        XCTAssertEqual(RecordsView.groups(for: .motorboating).map(\.title), ["Sessions"])
        XCTAssertEqual(
            RecordsView.caption(sessions: 1), "Personal bests from 1 session in History on this iPhone. Not certified records.")
    }
}
