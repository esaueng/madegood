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
        func stopNow() {
            stops += 1
            speaking = false
        }
        var stops = 0
    }

    private final class FakeSession: CueAudioSession {
        var deactivations = 0
        var onDeactivate: (() -> Void)?
        func activate() -> Bool { true }
        func deactivate() {
            deactivations += 1
            onDeactivate?()
        }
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
                sport: .sailing, settings: settings, records: { [.longestTime: 3_600] },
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
                sport: .sailing, settings: settings, records: { [.longestTime: 60] },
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
                sport: .kayak, settings: settings, records: { [.longestTime: 60] },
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
        XCTAssertFalse(banner.announces, "VoiceOver never announces a record (LiveBannerTests)")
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

    // MARK: Safety latch

    /// A recorder with the record alert on against `records`, its latch clear, as a new
    /// recording starts; `log` gets the alert's haptics.
    private func makeRecorder(
        _ sport: Sport, records: @escaping @MainActor () -> [PersonalRecordKind: Double], log: Log = Log()
    ) throws -> SessionRecorder {
        let recorder = SessionRecorder()
        recorder.recordAlerts = try XCTUnwrap(
            SessionRecordAlerts(
                sport: sport, settings: .standard(for: sport), records: records, haptic: { log.haptics.append($0) }))
        recorder.resetSafetyLatch()
        return recorder
    }

    /// A live sailing recording through the recorder's own paths (`startForTesting`) with a
    /// `turnaroundMinutes` budget, the record alert on against `records`.
    private func liveRecorder(
        turnaroundMinutes: Int?, records: [PersonalRecordKind: Double], log: Log = Log(), speaker: CueSpeaker? = nil
    ) -> SessionRecorder {
        var settings = SportSettings.standard(for: .sailing)
        settings.turnaroundMinutes = turnaroundMinutes
        // Spoken cues on (laps) when a speaker is given, so the record is spoken through it.
        settings.spokenCues.onLap = speaker != nil
        let recorder = SessionRecorder()
        recorder.startForTesting(
            sport: .sailing, settings: settings, records: { records }, haptic: { log.haptics.append($0) },
            speaker: speaker)
        return recorder
    }

    /// 1 Hz fixes at 3 m/s clockwise round a 30 m circle about launch's north side, so the
    /// boat stays within 60 m of launch and "Turn back" comes due at half the budget. The
    /// fixes at `rejecting` are 100 m accurate, which the engine rejects.
    private func circle(_ seconds: ClosedRange<Int>, rejecting: Set<Int> = []) -> [GPSFix] {
        let speed = 3.0
        let radius = 30.0
        let centre = Geo.destination(lat: 0, lon: 0, bearing: 180, distance: radius)
        return seconds.map { second in
            let t = Double(second)
            let bearing = (speed * t / radius) * 180 / .pi
            let point = Geo.destination(lat: centre.lat, lon: centre.lon, bearing: bearing, distance: radius)
            let course = (bearing + 90).truncatingRemainder(dividingBy: 360)
            return GPSFix(
                t: t, latitude: point.lat, longitude: point.lon,
                horizontalAccuracy: rejecting.contains(second) ? 100 : 5, speed: speed, speedAccuracy: 0.3,
                course: course)
        }
    }

    /// The alerts a recorder shows, by the time of the update that showed each.
    @MainActor
    private final class Alerts {
        var shown: [(t: Double, alert: PersonalRecordAlert)] = []
        private var lastID: Int?

        func note(_ recorder: SessionRecorder, at t: Double) {
            guard let event = recorder.personalRecordAlert, event.id != lastID else { return }
            lastID = event.id
            shown.append((t, event.alert))
        }
    }

    /// 1 Hz fixes heading east, each position agreeing with the speed over the second after it.
    private func route(_ seconds: ClosedRange<Int>, speed: (Double) -> Double) -> [GPSFix] {
        var along = 0.0
        return seconds.map { second in
            let t = Double(second)
            if second > seconds.lowerBound { along += speed(t - 1) }
            let point = Geo.destination(lat: 0, lon: 0, bearing: 90, distance: along)
            return GPSFix(
                t: t, latitude: point.lat, longitude: point.lon, horizontalAccuracy: 5, speed: speed(t),
                speedAccuracy: 0.3, course: 90)
        }
    }

    /// A real man-overboard press (`SessionController.pressManOverboard`) at a known position,
    /// with `releaseHeldFixes` run inside it as the recorder's would be. Cleared after.
    private func pressManOverboard(releaseHeldFixes: (() -> Void)? = nil) throws -> ManOverboard.MarkResult {
        let manOverboard = ManOverboard(defaults: try defaults())
        manOverboard.lastKnownPosition = { nil }
        manOverboard.update(ManOverboard.Position(latitude: 10, longitude: -30, at: Date()))
        let speaker = CueSpeaker(synthesizer: FakeSynthesizer(), session: FakeSession(), blockers: { _ in .none })
        let gate = HapticGate(clock: { 0 }, isSafetyActive: { manOverboard.isActive }, player: { _ in })
        let result = SessionController.pressManOverboard(
            manOverboard, cues: speaker, haptics: gate, releaseHeldFixes: releaseHeldFixes, record: { _ in })
        manOverboard.clear()
        return result
    }

    func testSafetyIsJudgedBeforeRecordsOnTheSameFix() {
        // Review of #304 at 4029fa7 (finding 3, SessionRecorder.swift:796): records were
        // judged before the same fix's turnaround check, so a record and "Turn back" on one
        // fix both played. On a live recording, the fix at 60 s settles the longest time past
        // its 59.5 s record and makes "Turn back" due (half a 2 min budget): only "Turn back".
        let records: [PersonalRecordKind: Double] = [.longestTime: 59.5]
        let fixes = circle(0...60)
        let log = Log()
        let recorder = liveRecorder(turnaroundMinutes: 2, records: records, log: log)
        for fix in fixes { recorder.ingestForTesting(fix) }
        XCTAssertEqual(recorder.turnaroundAlerts, 1)
        XCTAssertTrue(recorder.safetyLatched)
        XCTAssertNil(recorder.personalRecordAlert)
        XCTAssertTrue(log.haptics.isEmpty)
        // Without the budget, the same fix announces it.
        let control = liveRecorder(turnaroundMinutes: nil, records: records)
        let alerts = Alerts()
        for fix in fixes {
            control.ingestForTesting(fix)
            alerts.note(control, at: fix.t)
        }
        XCTAssertEqual(alerts.shown.map(\.t), [60])
    }

    func testARejectedFixChecksTheTurnaroundBeforeItReleasesARecord() {
        // Review of #304 at 601c1db (SessionRecorder.swift:813): a fix the filter rejected
        // judged records without the turnaround check, which only an accepted fix or a tick
        // ran. With a 2 min budget, a distance record waiting on the 30 s gap after the
        // first alert (30 s) was released by a rejected fix at 60 s, ahead of the "Turn back"
        // due then (half the budget).
        let records: [PersonalRecordKind: Double] = [.longestTime: 29.5, .longestDistance: 120]
        let fixes = circle(0...60, rejecting: [60])
        // Without the budget: the rejected fix at 60 s does release the distance record.
        let control = liveRecorder(turnaroundMinutes: nil, records: records)
        let released = Alerts()
        for fix in fixes {
            control.ingestForTesting(fix)
            released.note(control, at: fix.t)
        }
        XCTAssertEqual(released.shown.map(\.t), [30, 60])
        XCTAssertEqual(released.shown.last?.alert.kinds, [.longestDistance])
        XCTAssertEqual(control.metrics?.acceptedFixes, 60, "the fix at 60 s is rejected")

        let recorder = liveRecorder(turnaroundMinutes: 2, records: records)
        let alerts = Alerts()
        for fix in fixes {
            recorder.ingestForTesting(fix)
            alerts.note(recorder, at: fix.t)
            if fix.t < 60 { XCTAssertEqual(recorder.turnaroundAlerts, 0, "\(fix.t) s") }
        }
        XCTAssertEqual(recorder.turnaroundAlerts, 1, "\"Turn back\" on the rejected fix")
        XCTAssertTrue(recorder.safetyLatched)
        XCTAssertEqual(alerts.shown.map(\.t), [30])
    }

    func testALiveRecordingFallsSilentAtTurnBackAndStaysSilent() {
        // Sol's untested item at 601c1db: the latch through a whole live recording, fixes and
        // the once-a-second tick through the recorder's own paths. Records beaten before
        // "Turn back" (60 s) are announced; one beaten after it, never.
        let records: [PersonalRecordKind: Double] = [.longestTime: 9.5, .longestDistance: 400]
        func run(_ minutes: Int?) -> (SessionRecorder, [(t: Double, alert: PersonalRecordAlert)]) {
            let recorder = liveRecorder(turnaroundMinutes: minutes, records: records)
            let alerts = Alerts()
            for fix in circle(0...300) {
                recorder.ingestForTesting(fix)
                alerts.note(recorder, at: fix.t)
                recorder.tickForTesting(at: fix.t + 0.5)
                alerts.note(recorder, at: fix.t + 0.5)
                if fix.t == 59 { XCTAssertEqual(recorder.turnaroundAlerts ?? 0, 0) }
            }
            return (recorder, alerts.shown)
        }
        let (control, clear) = run(nil)
        XCTAssertEqual(clear.map(\.alert.kinds), [[.longestTime], [.longestDistance]])
        XCTAssertGreaterThan(clear.last?.t ?? 0, 60, "the distance record falls after 60 s")
        XCTAssertFalse(control.safetyLatched)

        let (recorder, shown) = run(2)
        XCTAssertGreaterThanOrEqual(recorder.turnaroundAlerts ?? 0, 1)
        XCTAssertTrue(recorder.safetyLatched)
        XCTAssertEqual(shown.map(\.alert.kinds), [[.longestTime]])
        XCTAssertEqual(shown.map(\.t), clear.prefix(1).map(\.t))
    }

    // MARK: Record alerts in flight when the latch sets

    // Review of #304 at 4e19165 (SessionRecorder.swift:905, CueSpeaker.swift:150): the latch
    // only kept new record alerts away, so a record sentence already handed to the speaker
    // went on after a safety event. Setting the latch now stops it at once.

    /// A recorder whose 10 s longest-time record has just been announced and spoken through
    /// `synthesizer`, still speaking.
    private func speakingARecord(
        _ synthesizer: FakeSynthesizer, session: FakeSession = FakeSession(), turnaroundMinutes: Int? = nil
    ) throws -> (SessionRecorder, CueSpeaker) {
        let speaker = CueSpeaker(synthesizer: synthesizer, session: session, blockers: { _ in .none })
        let recorder = liveRecorder(
            turnaroundMinutes: turnaroundMinutes, records: [.longestTime: 9.5], speaker: speaker)
        for fix in circle(0...10) { recorder.ingestForTesting(fix) }
        XCTAssertEqual(recorder.personalRecordAlert?.cue, .spoken)
        XCTAssertEqual(synthesizer.spoken.count, 1)
        XCTAssertTrue(synthesizer.spoken.first?.hasPrefix("New personal best. Longest session") == true)
        XCTAssertTrue(synthesizer.speaking)
        return (recorder, speaker)
    }

    func testARecordSentenceStillQueuedWhenTheLatchSetsIsDropped() throws {
        let synthesizer = FakeSynthesizer()
        let (recorder, speaker) = try speakingARecord(synthesizer)
        // Handed over, no word spoken yet: a man-overboard press fires now.
        let stops = synthesizer.stops
        SafetyEvents.fire()
        XCTAssertTrue(recorder.safetyLatched, "at once, not at the next update")
        XCTAssertEqual(synthesizer.stops, stops + 1)
        XCTAssertFalse(synthesizer.speaking)
        // Nothing more: the next record is never announced, and a record sentence is refused.
        for fix in circle(11...200) { recorder.ingestForTesting(fix) }
        XCTAssertFalse(speaker.speak("New personal best.", isRecord: true))
        XCTAssertEqual(synthesizer.spoken.count, 1)
    }

    /// Review of #304 at f0b0959 (CueSpeaker.swift:116): the latch stopped a record sentence
    /// mid-speech with `stop()`, which gives the audio session back synchronously, slowly,
    /// before the safety cue that set it. Now it stops at the record's next word and leaves
    /// the session to the usual idle path (its end).
    func testARecordSentenceMidSpeechWhenTheLatchSetsStopsAtItsNextWord() throws {
        let synthesizer = FakeSynthesizer()
        let session = FakeSession()
        let (recorder, _) = try speakingARecord(synthesizer, session: session)
        synthesizer.onEvent?(.word)
        XCTAssertTrue(synthesizer.speaking, "a word on: nothing blocks it yet")
        let stops = synthesizer.stops
        SafetyEvents.fire()  // As arming the anchor watch: no safety speech replaces it.
        XCTAssertTrue(recorder.safetyLatched)
        XCTAssertEqual(session.deactivations, 0, "the latch never touches the audio session")
        synthesizer.onEvent?(.word)
        XCTAssertEqual(synthesizer.stops, stops + 1, "stopped at its next word")
        XCTAssertFalse(synthesizer.speaking)
        XCTAssertEqual(session.deactivations, 0)
        synthesizer.onEvent?(.ended)
        XCTAssertEqual(session.deactivations, 1, "given back once nothing speaks")
    }

    /// Review of #304 at f0b0959 (CueSpeaker.swift:116): "Turn back" while a record sentence
    /// spoke latched first, and the latch's stop gave the audio session back before "Turn
    /// back" was handed over, which then had to take it again (dropped if that failed). The
    /// safety cue now goes first, displacing the record's sentence, and keeps the session.
    func testTurnBackWhileARecordSpeaksKeepsTheSessionAndSpeaks() throws {
        let synthesizer = FakeSynthesizer()
        let session = FakeSession()
        let (recorder, _) = try speakingARecord(synthesizer, session: session, turnaroundMinutes: 2)
        synthesizer.onEvent?(.word)
        XCTAssertTrue(synthesizer.speaking)
        // "Turn back" comes due at half the 2 min budget, the record's sentence still speaking.
        for fix in circle(11...60) {
            recorder.ingestForTesting(fix)
            XCTAssertEqual(session.deactivations, 0, "at \(fix.t) s")
        }
        XCTAssertEqual(recorder.turnaroundAlerts, 1)
        XCTAssertTrue(recorder.safetyLatched)
        XCTAssertEqual(synthesizer.spoken.last, BackToLaunchText.turnBack)
        XCTAssertTrue(synthesizer.speaking, "Turn back is speaking")
        synthesizer.onEvent?(.word)
        XCTAssertTrue(synthesizer.speaking, "the latch leaves Turn back alone")
        XCTAssertEqual(session.deactivations, 0)
    }

    /// Review of #304 at f0b0959 (CueSpeaker.swift:116): a man-overboard press while a record
    /// sentence spoke latched first, and the latch gave the audio session back, slowly,
    /// before the mark and its haptic. Now the press marks and buzzes first; the session is
    /// given back after, on the usual idle path.
    func testAManOverboardPressWhileARecordSpeaksMarksAndBuzzesBeforeTheSessionGoes() async throws {
        let synthesizer = FakeSynthesizer()
        let session = FakeSession()
        let (recorder, speaker) = try speakingARecord(synthesizer, session: session)
        synthesizer.onEvent?(.word)
        var log: [String] = []
        session.onDeactivate = { log.append("deactivate") }
        let manOverboard = ManOverboard(defaults: try defaults())
        manOverboard.lastKnownPosition = { nil }
        manOverboard.update(ManOverboard.Position(latitude: 10, longitude: -30, at: Date()))
        let gate = HapticGate(
            clock: { 0 }, isSafetyActive: { manOverboard.isActive }, player: { log.append("haptic.\($0)") })
        let result = SessionController.pressManOverboard(
            manOverboard, cues: speaker, haptics: gate, releaseHeldFixes: nil, record: { _ in log.append("mark") })
        defer { manOverboard.clear() }
        guard case .marked = result else { return XCTFail("the press should mark: \(result)") }
        XCTAssertTrue(recorder.safetyLatched)
        XCTAssertFalse(synthesizer.speaking, "speech stops at once")
        // The session goes only after, on the main actor's next turn.
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(log, ["mark", "haptic.manOverboard", "deactivate"])
    }

    func testTheLatchLeavesOtherCuesAndAllowsRecordsAgainNextRecording() {
        let synthesizer = FakeSynthesizer()
        let speaker = CueSpeaker(synthesizer: synthesizer, session: FakeSession(), blockers: { _ in .none })
        XCTAssertTrue(speaker.speak("Lap 2."))
        speaker.silenceRecordCues()
        XCTAssertTrue(synthesizer.speaking, "only a record's sentence stops")
        synthesizer.onEvent?(.word)
        XCTAssertTrue(synthesizer.speaking)
        XCTAssertFalse(speaker.speak("New personal best.", isRecord: true))
        XCTAssertTrue(speaker.speak("Lap 3."))
        speaker.allowRecordCues()
        XCTAssertTrue(speaker.speak("New personal best.", isRecord: true))
        XCTAssertEqual(synthesizer.spoken, ["Lap 2.", "Lap 3.", "New personal best."])
    }

    /// The app's sources, from this file's path: Tests/iOS/ → apps/apple.
    private static let appleRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    func testOnlyJudgeAlertsDeliversARecordAlertAndOnlyAfterSafety() throws {
        // Review of #304 at 601c1db: a path that judged records without the turnaround check.
        // Only `deliverRecordAlert` updates the record alerts or shows one, it is private,
        // and only `judgeAlerts` calls it, after this update's safety checks and the latch.
        var sources: [String: String] = [:]
        for folder in ["App", "Shared", "Watch", "Widgets", "WatchWidgets", "Integrations"] {
            let url = Self.appleRoot.appendingPathComponent(folder)
            let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil)
            guard let walker else { continue }
            for case let file as URL in walker where file.pathExtension == "swift" {
                sources[file.path] = try String(contentsOf: file, encoding: .utf8)
            }
        }
        let path = Self.appleRoot.appendingPathComponent("Shared/Sources/Recorder/SessionRecorder.swift").path
        let recorder = try XCTUnwrap(sources[path], "sources not found")
        func count(_ pattern: String, in text: String) -> Int { text.matches(of: try! Regex(pattern)).count }
        for (file, text) in sources where file != path {
            XCTAssertEqual(count(#"recordAlerts\??\.update\(|personalRecordAlert\s*=[^=]"#, in: text), 0, file)
        }
        XCTAssertEqual(count(#"recordAlerts\??\.update\("#, in: recorder), 1)
        XCTAssertEqual(count(#"deliverRecordAlert\("#, in: recorder), 2, "its declaration and one call")
        XCTAssertEqual(count(#"private func deliverRecordAlert\("#, in: recorder), 1)

        func body(of function: String) throws -> Substring {
            let start = try XCTUnwrap(recorder.range(of: "func \(function)("), function)
            let end = try XCTUnwrap(recorder.range(of: "\n    }\n", range: start.upperBound..<recorder.endIndex))
            return recorder[start.lowerBound..<end.upperBound]
        }
        let deliver = try body(of: "deliverRecordAlert")
        XCTAssertEqual(count(#"recordAlerts\??\.update\("#, in: String(deliver)), 1)
        let shows = #"personalRecordAlert\s*=\s*PersonalRecordAlertEvent\("#
        XCTAssertEqual(count(shows, in: recorder), 1)
        XCTAssertEqual(count(shows, in: String(deliver)), 1)
        let judge = String(try body(of: "judgeAlerts"))
        let order = ["updateReturnToLaunch(accepted:", "checkTurnaround(at:", "latchSafety()",
            "guard !safetyLatched", "deliverRecordAlert("].map { judge.range(of: $0)?.lowerBound }
        XCTAssertFalse(order.contains(nil), judge)
        XCTAssertEqual(order.compactMap { $0 }, order.compactMap { $0 }.sorted(), "safety, latch, then records")
        // Every update reaches it: each sample (`ingestNow`) and each tick.
        XCTAssertEqual(count(#"judgeAlerts\(snapshot"#, in: recorder), 2)
        XCTAssertEqual(count(#"judgeAlerts\(snapshot, accepted: accepted\)"#, in: recorder), 1)
    }

    func testATurnBackOnATickBetweenFixesSilencesTheRestOfTheSession() throws {
        // Review of #304 at 4029fa7 (finding 2, SessionRecorder.swift:892): "Turn back" fired
        // on a tick and finished speaking before the next fix, where records were judged, so
        // a record on that fix played.
        let log = Log()
        let recorder = try makeRecorder(.sailing, records: { [.longestTime: 100, .longestDistance: 1_000] }, log: log)
        recorder.judgeAlerts(metrics(elapsed: 99, movingTime: 99, distance: 900))
        // The tick at 99.5 s: its turnaround check fires "Turn back".
        SafetyEvents.fire()
        recorder.judgeAlerts(metrics(elapsed: 99.5, movingTime: 99, distance: 900))
        for t in stride(from: 100.0, through: 600, by: 0.5) {
            recorder.judgeAlerts(metrics(elapsed: t, movingTime: t, distance: 10 * t))
        }
        XCTAssertNil(recorder.personalRecordAlert)
        XCTAssertTrue(log.haptics.isEmpty)
    }

    /// Windsurfing east at 10 m/s, speeding up to 14 m/s from 99 s to 102 s and holding it to
    /// 110 s; no fix at 100 s, and the one at 101 s has no Doppler speed.
    private func noDopplerFixes() -> [GPSFix] {
        func speed(_ t: Double) -> Double { t <= 99 ? 10 : min(14, 10 + 4 * (t - 99) / 3) }
        var along = 0.0
        var fixes: [GPSFix] = []
        for second in 0...110 {
            let t = Double(second)
            if second > 0 { along += (speed(t - 1) + speed(t)) / 2 }
            guard second != 100 else { continue }
            let point = Geo.destination(lat: 0, lon: 0, bearing: 90, distance: along)
            fixes.append(
                GPSFix(
                    t: t, latitude: point.lat, longitude: point.lon, horizontalAccuracy: 5,
                    speed: second == 101 ? nil : speed(t), speedAccuracy: 0.3, course: 90))
        }
        return fixes
    }

    /// Five 30 s legs back and forth at 10, 10, 10, 10 and 12 m/s, slowing by half through
    /// each turn; the last turn (120 s) has no course from 121 s to 136 s, so it is confirmed
    /// at 137 s.
    private func lateTurnFixes() -> [GPSFix] {
        let legs = [10.0, 10, 10, 10, 12]
        func speed(_ t: Double) -> Double {
            let leg = min(legs.count - 1, Int(t / 30))
            let turn = (t / 30).rounded() * 30
            let slowdown = turn > 0 && turn < Double(legs.count) * 30 ? 0.5 * max(0, 1 - abs(t - turn) / 3) : 0
            return legs[leg] * (1 - slowdown)
        }
        var x = 0.0
        var previous: (t: Double, v: Double)?
        return (0...150).map { second in
            let t = Double(second)
            let direction = min(legs.count - 1, second / 30).isMultiple(of: 2) ? 1.0 : -1.0
            let v = speed(t)
            if let previous { x += direction * (previous.v + v) / 2 * (t - previous.t) }
            previous = (t, v)
            let point = Geo.destination(lat: 0, lon: 0, bearing: x >= 0 ? 90 : 270, distance: abs(x))
            return GPSFix(
                t: t, latitude: point.lat, longitude: point.lon, horizontalAccuracy: 5, speed: v,
                course: (121...136).contains(second) ? nil : direction > 0 ? 90 : 270)
        }
    }

    /// `fixes` through a windsurfing engine and the recorder, with a man-overboard press
    /// between the fix at `pressAt` and the next.
    private func windsurf(_ fixes: [GPSFix], records: [PersonalRecordKind: Double], pressAt: Double?) throws
        -> [(t: Double, alert: PersonalRecordAlert)]
    {
        let recorder = try makeRecorder(.windsurfing, records: { records })
        var engine = SessionEngine(sport: .windsurfing)
        let alerts = Alerts()
        for fix in fixes {
            engine.ingest(.gps(fix))
            recorder.judgeAlerts(engine.snapshot)
            alerts.note(recorder, at: fix.t)
            if fix.t == pressAt { _ = try pressManOverboard() }
        }
        return alerts.shown
    }

    func testAFixWithNoDopplerSpeedAfterADrillAnnouncesNothing() throws {
        // Review of #304 at 4029fa7 (finding 1, PersonalRecords.swift:506): a mark from 50 s
        // to 70 s, quiet to 100 s. The 10 s best first beats 10.01 m/s in the window ending
        // about 99.4 s, but the fix at 101 s had no Doppler speed, so the crossing was placed
        // after it and announced at 102 s.
        let fixes = noDopplerFixes()
        XCTAssertEqual(try windsurf(fixes, records: [.speed10s: 10.01], pressAt: nil).map(\.t), [102])
        XCTAssertTrue(try windsurf(fixes, records: [.speed10s: 10.01], pressAt: 50).isEmpty)
    }

    func testALateTurnConfirmationAfterADrillAnnouncesNothing() throws {
        // Review of #304 at 4029fa7 (finding 4, PersonalRecords.swift:542): a mark from 100 s
        // to 105 s, quiet to 135 s. The fifth run's first 10 s ends by 130 s, but its turn is
        // confirmed at 137 s, so the crossing was placed after 136 s and announced.
        let fixes = lateTurnFixes()
        let clear = try windsurf(fixes, records: [.speed5x10s: 10.1], pressAt: nil)
        XCTAssertEqual(clear.map(\.t), [137])
        XCTAssertEqual(clear.first?.alert.kinds, [.speed5x10s])
        XCTAssertTrue(try windsurf(fixes, records: [.speed5x10s: 10.1], pressAt: 100).isEmpty)
    }

    func testEverySafetyEventLatchesTheRecording() throws {
        // A man-overboard press, marked or refused at the mark limit; a watch mark the iPhone
        // adopts (`WatchWorkoutMirror`) and "Turn back" (`checkTurnaround`) call
        // `SafetyEvents.fire()` the same way; an anchor alarm due or sounding latches too.
        let beaten = metrics(elapsed: 200, movingTime: 200)

        let pressed = try makeRecorder(.sailing, records: { [.longestTime: 100] })
        guard case .marked = try pressManOverboard() else { return XCTFail("the press should mark") }
        pressed.judgeAlerts(beaten)
        XCTAssertTrue(pressed.safetyLatched)
        XCTAssertNil(pressed.personalRecordAlert)

        let refused = try makeRecorder(.sailing, records: { [.longestTime: 100] })
        let full = ManOverboard(defaults: try defaults())
        full.lastKnownPosition = { nil }
        for n in 0..<ManOverboard.markLimit {
            full.update(ManOverboard.Position(latitude: 10, longitude: -30 + Double(n), at: Date()))
            _ = full.press()
        }
        refused.resetSafetyLatch()
        XCTAssertEqual(full.press(), .full)
        refused.judgeAlerts(beaten)
        XCTAssertTrue(refused.safetyLatched, "a refused press reached the alert stage")
        while full.isActive { full.clear() }

        var alarming = true
        let saved = SafetyEvents.isAnchorActive
        SafetyEvents.isAnchorActive = { alarming }
        defer { SafetyEvents.isAnchorActive = saved }
        let anchored = try makeRecorder(.sailing, records: { [.longestTime: 100] })
        anchored.judgeAlerts(metrics(elapsed: 150, movingTime: 90))
        alarming = false
        anchored.judgeAlerts(beaten)
        XCTAssertTrue(anchored.safetyLatched, "never cleared within the recording")
        XCTAssertNil(anchored.personalRecordAlert)
    }

    func testAManOverboardPressSilencesARecordOnTheFixesItReleases() throws {
        // A press releases the fixes held for the motion analysis before it marks; a record
        // settled on one of them is not announced.
        let recorder = try makeRecorder(.sailing, records: { [.longestTime: 100] })
        recorder.judgeAlerts(metrics(elapsed: 99, movingTime: 99))
        _ = try pressManOverboard {
            recorder.judgeAlerts(self.metrics(elapsed: 101, movingTime: 101))
        }
        XCTAssertTrue(recorder.safetyLatched)
        XCTAssertNil(recorder.personalRecordAlert)
    }

    func testANewRecordingStartsWithItsLatchClear() throws {
        let recorder = try makeRecorder(.sailing, records: { [.longestTime: 100] })
        SafetyEvents.fire()
        recorder.judgeAlerts(metrics(elapsed: 50, movingTime: 50))
        XCTAssertTrue(recorder.safetyLatched)
        // The next recording (`startRecording`, a new session UUID) counts from its own start.
        recorder.resetSafetyLatch()
        recorder.judgeAlerts(metrics(elapsed: 101, movingTime: 101))
        XCTAssertFalse(recorder.safetyLatched)
        XCTAssertEqual(recorder.personalRecordAlert?.alert.kinds, [.longestTime])
    }

    func testARecordBeatenAfterADrillStillAppearsInTheSessionSummary() throws {
        // A man-overboard drill at 30 s, then 500 m at 2.5 m/s in 200 s against a 260 s
        // record: no live alert, but the session keeps its 500 m, shows it in session detail
        // and sets the record.
        let store = PersonalRecordsStore(defaults: try defaults(), persists: true)
        store.receive(
            PersonalRecordsSnapshot(values: [.kayak: [.paddle500m: 260]], recentSessions: [], computedAt: 1)
                .propertyList)
        let log = Log()
        let recorder = try makeRecorder(.kayak, records: { store.records(for: .kayak) }, log: log)
        var engine = SessionEngine(sport: .kayak)
        for fix in route(0...400, speed: { _ in 2.5 }) {
            engine.ingest(.gps(fix))
            recorder.judgeAlerts(engine.snapshot)
            if fix.t == 30 { _ = try pressManOverboard() }
        }
        XCTAssertNil(recorder.personalRecordAlert)
        XCTAssertTrue(log.haptics.isEmpty)
        engine.ingest(.event(SessionEvent(t: 401, type: .stop)))
        let final = engine.snapshot
        // Session detail's "Fastest distances".
        XCTAssertEqual(try XCTUnwrap(final.paddlingBests?.best500m?.time), 200, accuracy: 1e-6)
        // As `SessionRecorder.stop` saves it: the records count it at once.
        let summary = PersonalRecordSession(
            sessionId: Self.id(7), sport: .kayak, startedAt: Date().timeIntervalSince1970, metrics: final)
        XCTAssertEqual(try XCTUnwrap(summary.values[.paddle500m]), 200, accuracy: 1e-6)
        store.remember(summary)
        XCTAssertEqual(try XCTUnwrap(store.records(for: .kayak)[.paddle500m]), 200, accuracy: 1e-6)
    }

    private struct Seeded: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// A kayak snapshot's settled record values: what may be announced.
    private func settledValues(_ metrics: LiveMetrics) -> [PersonalRecordKind: Double] {
        guard let settled = metrics.settled else { return [:] }
        var values: [PersonalRecordKind: Double] = [
            .longestTime: settled.movingTime, .longestDistance: settled.distance,
        ]
        values[.paddle500m] = settled.paddlingBests?.best500m?.time
        values[.paddle1km] = settled.paddlingBests?.best1km?.time
        return values.filter { $0.value.isFinite && $0.value > 0 }
    }

    func testNoRecordAlertFromTheFirstSafetyEventAndEachBeforeItExactlyOnce() throws {
        // Property over random kayak sessions (paddling, stops, tows that are rolled back)
        // with random safety events, fired between updates (a fix each second and a tick half a
        // second after it):
        // - no record alert at or after the first safety event;
        // - each kind at most once, and only with a settled value that beats its record;
        // - before it, every kind whose settled value beat its record at least `minimumGap`
        //   (plus an update) before it is announced, exactly once.
        var random = Seeded(state: 0x5EED_0008)
        var counts = (sessions: 0, latched: 0, announcedBefore: 0, silenced: 0)
        for _ in 0..<80 {
            let seconds = Int.random(in: 240...720, using: &random)
            var segments: [(end: Double, speed: Double)] = []
            var end = 0.0
            while end < Double(seconds) {
                end += Double.random(in: 10...120, using: &random)
                let speed: Double =
                    switch Int.random(in: 0..<10, using: &random) {
                    case 0: 0
                    case 1: Double.random(in: 6...12, using: &random)
                    default: Double.random(in: 1.5...3.5, using: &random)
                    }
                segments.append((end, speed))
            }
            let fixes = route(0...seconds) { t in segments.first { t < $0.end }?.speed ?? 2 }
            let records: [PersonalRecordKind: Double] = [
                .longestTime: Double.random(in: 60...Double(seconds), using: &random),
                .longestDistance: Double.random(in: 200...1_500, using: &random),
                .paddle500m: Double.random(in: 150...260, using: &random),
                .paddle1km: Double.random(in: 330...520, using: &random),
            ]
            var safety: [Double] = []
            for _ in 0..<Int.random(in: 0...3, using: &random) {
                safety.append(Double.random(in: 0...Double(seconds), using: &random))
            }
            safety.sort()
            let firstSafety = safety.first ?? .infinity
            // Kept so the seeded sessions stay as they were: a safety event on an update's
            // own check fires inside `judgeAlerts` ahead of records, as one just before it does.
            _ = Bool.random(using: &random)

            let recorder = try makeRecorder(.kayak, records: { records })
            var engine = SessionEngine(sport: .kayak)
            let alerts = Alerts()
            var firstBeaten: [PersonalRecordKind: Double] = [:]
            var pending = safety[...]
            func judge(at t: Double) {
                let snapshot = engine.snapshot
                for (kind, value) in settledValues(snapshot) where firstBeaten[kind] == nil {
                    if let record = records[kind], kind.isBetter(value, than: record) { firstBeaten[kind] = t }
                }
                func fireDue() {
                    while let next = pending.first, next <= t {
                        SafetyEvents.fire()
                        pending.removeFirst()
                    }
                }
                fireDue()
                recorder.judgeAlerts(snapshot)
                alerts.note(recorder, at: t)
                if let shown = alerts.shown.last, shown.t == t {
                    for kind in shown.alert.kinds {
                        let value = shown.alert.values[kind]
                        XCTAssertTrue(
                            value.map { kind.isBetter($0, than: records[kind] ?? .nan) } ?? false, "\(kind) at \(t) s")
                        XCTAssertEqual(value, settledValues(snapshot)[kind], "\(kind) at \(t) s")
                    }
                }
            }
            for fix in fixes {
                engine.ingest(.gps(fix))
                judge(at: fix.t)
                engine.advance(to: fix.t + 0.5)
                judge(at: fix.t + 0.5)
            }

            counts.sessions += 1
            if firstSafety.isFinite { counts.latched += 1 }
            for shown in alerts.shown {
                XCTAssertLessThan(shown.t, firstSafety, "an alert at or after the first safety event")
            }
            let announced = alerts.shown.flatMap(\.alert.kinds)
            XCTAssertEqual(announced.count, Set(announced).count, "a kind announced twice: \(announced)")
            let limit = min(firstSafety, Double(seconds) + 0.5)
            for (kind, beaten) in firstBeaten {
                let times = alerts.shown.filter { $0.alert.kinds.contains(kind) }.map(\.t)
                if beaten + PersonalRecordWatch.minimumGap + 1 < limit {
                    XCTAssertEqual(times.count, 1, "\(kind) beaten at \(beaten) s, safety at \(firstSafety) s")
                    counts.announcedBefore += times.count
                } else if beaten >= firstSafety {
                    XCTAssertTrue(times.isEmpty)
                    counts.silenced += 1
                }
                if let time = times.first { XCTAssertGreaterThanOrEqual(time, beaten) }
            }
        }
        // The draw exercises both sides of the rule.
        XCTAssertTrue(
            counts.latched >= 30 && counts.announcedBefore >= 30 && counts.silenced >= 20, "\(counts)")
    }

    // MARK: Text

    func testTwelveHoursThroughTheRecorderStayCheap() throws {
        // Review of #304 at 533487f: the recorder copied its record alerts out and back at
        // every fix, so the watch's history (which grew at every fix) was copied each time:
        // quadratic over a session (1.9 s for 12 h at 1 Hz in a debug simulator build, against
        // 0.09 s in place). Through the recorder's own judge, 12 h must stay well under that.
        let recorder = SessionRecorder()
        let settings = SportSettings.standard(for: .kayak)
        recorder.recordAlerts = try XCTUnwrap(
            SessionRecordAlerts(
                sport: .kayak, settings: settings, records: { [.longestTime: 100_000, .longestDistance: 1e9] },
                haptic: { _ in }))
        recorder.resetSafetyLatch()
        var snapshot = metrics(elapsed: 0, movingTime: 0)
        let clock = ContinuousClock()
        let elapsed = clock.measure {
            for second in 0...43_200 {
                let t = Double(second)
                snapshot.elapsed = t
                snapshot.movingTime = t
                snapshot.distance = 2 * t
                snapshot.settled = SettledTotals(through: t, movingTime: t, distance: 2 * t)
                recorder.judgeAlerts(snapshot)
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
