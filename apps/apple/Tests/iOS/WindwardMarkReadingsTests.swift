import Foundation
import WaterKit
import XCTest

@testable import MadeGood

/// The windward mark on the live screens (docs/metrics.md "Windward mark and laylines"):
/// readings, their words and VoiceOver, the mirror's compatibility, the iPhone card's
/// freshness, and the layline cue's sentence.
@MainActor
final class WindwardMarkReadingsTests: XCTestCase {
    private static let markPoint = (lat: 10.0, lon: -30.0)

    /// A tracker with a mark at `markPoint` and fixes `distance` m out with the mark at
    /// `bearing`, from session time `t` − 10 to `t`, with an estimated wind axis through 000°
    /// (90° tacks) and the user's wind at `userWind`, set before the first fix and held for
    /// `hold` s (the default unless given).
    private func tracker(
        bearing: Double, distance: Double = 600, t: Double = 100, course: Double = 0, wind: Double? = 0,
        userWind: Double? = 0, hold: Double? = nil
    ) -> WindwardMarkTracker {
        var config = WindwardMarkTracker.Config()
        if let hold { config.windHoldTime = hold }
        var tracker = WindwardMarkTracker(
            config: config,
            mark: WindwardMark(
                latitude: Self.markPoint.lat, longitude: Self.markPoint.lon, time: 0, fixes: 3, accuracy: 4))
        tracker.setWind(userWind)
        let point = Geo.destination(
            lat: Self.markPoint.lat, lon: Self.markPoint.lon, bearing: bearing + 180, distance: distance)
        let sailing = wind.map {
            LiveSailing(
                wind: WindEstimate(
                    fromDegrees: $0, axisConfidence: 0.9, axisUncertainty: 4, legCourses: [$0 - 45, $0 + 45],
                    legAngle: 90, side: .unresolved),
                tacks: 3)
        }
        for step in 0...10 {
            tracker.ingest(
                GPSFix(
                    t: t - 10 + Double(step), latitude: point.lat, longitude: point.lon, horizontalAccuracy: 5,
                    speed: 4, course: course, courseAccuracy: 5),
                sailing: sailing)
        }
        return tracker
    }

    private let knots = LiveDisplay(speed: .knots, distance: .nauticalMiles)

    func testReadingsCarryTheTrackerAndAgeItsFix() throws {
        let tracker = tracker(bearing: 50, course: 0)
        let readings = try XCTUnwrap(WindwardMarkReadings(tracker, at: 103))
        XCTAssertEqual(readings.distance, 600, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(readings.bearing), 50, accuracy: 0.01)
        let bearing = try XCTUnwrap(readings.bearing)
        XCTAssertEqual(try XCTUnwrap(readings.vmc), 4 * cos(bearing * .pi / 180), accuracy: 1e-6)
        guard case .reached(.port, let beyond) = readings.laylineStatus else {
            return XCTFail("expected the port layline: \(String(describing: readings.laylineStatus))")
        }
        XCTAssertEqual(beyond, bearing - 45, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(readings.fixAge), 3, accuracy: 1e-9)
        XCTAssertTrue(readings.isFresh(readingsAge: 7))
        XCTAssertFalse(readings.isFresh(readingsAge: 7.5))
        // Too old to send, and nothing without a mark.
        XCTAssertNil(WindwardMarkReadings(tracker, at: 110.5))
        XCTAssertNil(WindwardMarkReadings(WindwardMarkTracker(), at: 100))
        XCTAssertNil(WindwardMarkReadings(nil, at: 100))
    }

    func testLaylineWordsAndReasons() throws {
        func words(_ tracker: WindwardMarkTracker) throws -> (String, String?, String?) {
            let readings = try XCTUnwrap(WindwardMarkReadings(tracker, at: 100))
            return (
                WindwardMarkText.laylineTitle(readings), WindwardMarkText.laylineDetail(readings),
                WindwardMarkText.tackAngle(readings)
            )
        }
        XCTAssertEqual(
            try words(tracker(bearing: 10)).0, "Inside the laylines")
        XCTAssertEqual(try words(tracker(bearing: 10)).2, "Tacks 90°, yours")
        let port = try words(tracker(bearing: 47))
        XCTAssertEqual(port.0, "Port layline")
        XCTAssertEqual(port.1, "Lays the mark on port tack")
        let past = try words(tracker(bearing: -60))
        XCTAssertEqual(past.0, "Past the starboard layline")
        XCTAssertEqual(past.1, "Overstood by 15°")
        let none = try words(tracker(bearing: 10, wind: nil))
        XCTAssertEqual(none.0, "No layline")
        XCTAssertEqual(none.1, "The wind appears after a few tacks.")
        XCTAssertNil(none.2)
        XCTAssertEqual(try words(tracker(bearing: 100)).1, "The mark is downwind of you.")
        let unset = try words(tracker(bearing: 10, userWind: nil))
        XCTAssertEqual(unset.0, "No layline")
        XCTAssertEqual(unset.1, "Set the wind to show laylines.")
        // The estimate never ends the hold; the clock does (held 5 s from the first fix at 90 s).
        XCTAssertEqual(try words(tracker(bearing: 10, userWind: 90)).1, "Overstood by 30°")
        XCTAssertEqual(try words(tracker(bearing: 10, hold: 5)).1, "Laylines last 5 min. Set wind again.")
        XCTAssertEqual(WindwardMarkText.reason(.windShifted), "Wind has shifted. Set wind again.")
        XCTAssertEqual(try words(tracker(bearing: 0, distance: 20)).0, "At the mark")
        for gate in LaylineGate.allCases where gate != .atMark {
            XCTAssertNotNil(WindwardMarkText.reason(gate), "\(gate)")
        }
    }

    /// The wind picker's 16 points: the nearest one to a direction, its words, and the Mark
    /// page's button.
    func testWindDirections() {
        XCTAssertEqual(WindDirection.names.count, 16)
        XCTAssertEqual(WindDirection.name(of: 0), "N")
        XCTAssertEqual(WindDirection.name(of: 11), "N")
        XCTAssertEqual(WindDirection.name(of: 12), "NNE")
        XCTAssertEqual(WindDirection.name(of: 359), "N")
        XCTAssertEqual(WindDirection.name(of: -45), "NW")
        XCTAssertEqual(WindDirection.name(of: 225), "SW")
        XCTAssertEqual(WindDirection.degrees(at: 2), 45)
        XCTAssertEqual(WindDirection.degrees(at: -1), 337.5)
        XCTAssertEqual(WindDirection.spoken(at: 1), "north-northeast, 23 degrees true")
        XCTAssertEqual(WindDirection.label(of: nil), "Set Wind")
        XCTAssertEqual(WindDirection.label(of: 50), "Wind NE")
        // The tracker suggests the end of the estimate's axis nearer the last choice.
        var tracker = tracker(bearing: 10, userWind: nil)
        let sailing = LiveSailing(
            wind: WindEstimate(
                fromDegrees: 190, axisConfidence: 0.9, axisUncertainty: 4, legCourses: [145, 235], legAngle: 90,
                side: .unresolved))
        XCTAssertNil(tracker.suggestedWind(sailing: sailing))
        tracker.setWind(337.5)
        XCTAssertEqual(tracker.suggestedWind(sailing: sailing), 10)
        XCTAssertEqual(tracker.suggestedWind(sailing: nil), 337.5)
    }

    func testDistanceBearingTimeAndVMGWords() throws {
        // Heading 000°, the mark at 040°: 40° right of the course.
        let readings = try XCTUnwrap(WindwardMarkReadings(tracker(bearing: 40, distance: 1852, course: 0), at: 100))
        XCTAssertEqual(WindwardMarkText.bearing(readings), "Mark · 40°\u{00A0}true")
        XCTAssertEqual(
            WindwardMarkText.spokenDistance(readings, display: knots, showsDirection: true),
            "1.00 nautical miles, mark 40 degrees right of your course")
        // Always On: no direction spoken, as none is shown.
        XCTAssertEqual(
            WindwardMarkText.spokenDistance(readings, display: knots, showsDirection: false), "1.00 nautical miles")
        XCTAssertFalse(WindwardMarkText.showsDirection(readings, isLuminanceReduced: true))
        XCTAssertEqual(
            WindwardMarkText.spokenBearing(readings), "40 degrees true, arrow relative to your course")
        // 1852 m at 4 cos 40° m/s.
        XCTAssertEqual(WindwardMarkText.timeValue(readings), "10\u{00A0}min")
        XCTAssertEqual(WindwardMarkText.spokenTime(readings), "10 minutes")
        XCTAssertEqual(WindwardMarkText.vmcValue(readings, display: knots), knots.speed(4 * cos(40 * Double.pi / 180)))

        // Sailing away: a minus sign, and no time.
        let away = try XCTUnwrap(WindwardMarkReadings(tracker(bearing: 40, course: 200), at: 100))
        XCTAssertEqual(WindwardMarkText.vmcValue(away, display: knots)?.first, "−")
        XCTAssertNil(WindwardMarkText.timeValue(away))
        XCTAssertEqual(WindwardMarkText.spokenTime(away), "not closing on the mark")
    }

    /// The mirror carries the mark; a snapshot from an older watch (no field) still decodes,
    /// a newer watch's unknown layline state or extra fields decode as "no layline", and a
    /// snapshot without a mark encodes no field, so an older phone sees nothing new.
    func testMirrorCompatibilityBothWays() throws {
        var readings = LiveReadings(nil)
        readings.windwardMark = try XCTUnwrap(WindwardMarkReadings(tracker(bearing: 47), at: 100))
        let snapshot = WorkoutMirrorSnapshot(
            sessionID: UUID(), sequence: 1, sport: .sailing, sentAt: Date(timeIntervalSince1970: 0), readings: readings)
        let data = try JSONEncoder().encode(snapshot)
        XCTAssertEqual(try JSONDecoder().decode(WorkoutMirrorSnapshot.self, from: data).readings, readings)

        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var fields = try XCTUnwrap(object["readings"] as? [String: Any])
        fields["windwardMark"] = nil
        object["readings"] = fields
        let older = try JSONDecoder().decode(
            WorkoutMirrorSnapshot.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(older.readings.windwardMark)

        var newer = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(readings.windwardMark)) as? [String: Any])
        newer["layline"] = "fetching"
        newer["currentSet"] = 0.4
        let future = try JSONDecoder().decode(
            WindwardMarkReadings.self, from: JSONSerialization.data(withJSONObject: newer))
        XCTAssertNil(future.laylineStatus)
        XCTAssertEqual(WindwardMarkText.laylineTitle(future), "No layline")
        // A side this build does not know is no layline either, never the other side.
        newer["layline"] = "reached"
        newer["laylineSide"] = "leeward"
        let unknownSide = try JSONDecoder().decode(
            WindwardMarkReadings.self, from: JSONSerialization.data(withJSONObject: newer))
        XCTAssertNil(unknownSide.laylineStatus)
        // Only the distance is required.
        let minimal = try JSONDecoder().decode(WindwardMarkReadings.self, from: Data(#"{"distance":120}"#.utf8))
        XCTAssertEqual(minimal.distance, 120)
        XCTAssertNil(minimal.bearing)
        // An older watch's hold field decodes and is ignored.
        var held = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(readings.windwardMark)) as? [String: Any])
        held["windHeldFor"] = 2.0
        XCTAssertEqual(
            try JSONDecoder().decode(WindwardMarkReadings.self, from: JSONSerialization.data(withJSONObject: held)),
            readings.windwardMark)

        let without = try JSONEncoder().encode(LiveReadings(nil))
        XCTAssertFalse(String(decoding: without, as: UTF8.self).contains("windwardMark"))
    }

    func testTheMirrorAgesTheMarkWhenItSends() throws {
        let tracker = tracker(bearing: 20)
        var engine = SessionEngine(sport: .sailing)
        engine.advance(to: 100)
        func sent(at time: Double) -> WindwardMarkReadings? {
            LiveReadings.mirrored(
                engine.snapshot, strokes: nil, targets: nil, returnToLaunch: nil, windwardMark: tracker,
                sessionTime: time
            ).windwardMark
        }
        XCTAssertEqual(try XCTUnwrap(sent(at: 104)?.fixAge), 4, accuracy: 1e-9)
        XCTAssertNil(sent(at: 110.5))
    }

    /// Sol re-check of #306 (3ad5eef), 3: the user's wind holds until a time, and the watch
    /// hides the layline by the clock once it passes, not at the next fix. The mirror never
    /// carries it (cd49748, 3). Held here from the first fix (90 s) for 12 s.
    func testTheLaylineEndsWithTheHoldByTheClock() throws {
        let tracker = tracker(bearing: 20, hold: 12)
        // The watch's own readings, made every tick from the tracker at the engine's clock.
        let held = try XCTUnwrap(WindwardMarkReadings(tracker, at: 101))
        XCTAssertEqual(held.laylineStatus, .inside)
        let ended = try XCTUnwrap(WindwardMarkReadings(tracker, at: 103))
        XCTAssertEqual(ended.laylineStatus, .unavailable(.windExpired))
        XCTAssertNil(ended.windFrom)
        XCTAssertEqual(WindwardMarkText.laylineDetail(ended), "Laylines last 5 min. Set wind again.")
        XCTAssertEqual(ended.distance, held.distance)
        // What the mirror sends: the mark, never its laylines.
        var engine = SessionEngine(sport: .sailing)
        engine.advance(to: 100)
        let sent = try XCTUnwrap(
            LiveReadings.mirrored(
                engine.snapshot, strokes: nil, targets: nil, returnToLaunch: nil, windwardMark: tracker,
                sessionTime: 101
            ).windwardMark)
        XCTAssertEqual(sent, held.withoutLaylines())
        XCTAssertNil(sent.layline)
        XCTAssertNil(sent.laylineStatus)
        XCTAssertNil(sent.windFrom)
        XCTAssertNil(sent.tackAngle)
        XCTAssertEqual(sent.distance, held.distance)
        XCTAssertEqual(sent.bearing, held.bearing)
        XCTAssertEqual(sent.vmc, held.vmc)
    }

    /// The iPhone card shows a mirrored mark while it is current, then says it is stale.
    func testPhoneCardAgesTheMarkWithTheSnapshot() throws {
        var clock = ContinuousClock.now
        let model = BackToLaunchCardModel(
            now: { Date(timeIntervalSince1970: 1000) }, uptime: { clock }, sleep: { _ in })
        let mark = try XCTUnwrap(WindwardMarkReadings(tracker(bearing: 20), at: 102))
        model.update(
            .init(
                session: UUID(), readings: nil, mirrorSequence: 1, sentAt: Date(timeIntervalSince1970: 1000),
                mark: mark))
        XCTAssertEqual(model.card.mark, mark.withoutLaylines())
        XCTAssertFalse(model.card.markIsStale)
        clock = clock.advanced(by: .seconds(9))
        model.tick()
        XCTAssertNil(model.card.mark)
        XCTAssertTrue(model.card.markIsStale)
        model.stop()
    }

    /// Sol re-check of #306 (cd49748), 3: a snapshot's age on the iPhone rests on both
    /// devices' clocks. With the watch's clock 30 s ahead, transit reads as 0, so a layline
    /// mirrored with 2 s of hold left still showed "Inside the laylines" 3 s later, after the
    /// watch had hidden it. The iPhone shows no laylines at all, even from an older watch that
    /// mirrors them; the rest of the mark stays while the fix is fresh.
    func testPhoneCardNeverShowsLaylines() throws {
        var clock = ContinuousClock.now
        let model = BackToLaunchCardModel(
            now: { Date(timeIntervalSince1970: 1000) }, uptime: { clock }, sleep: { _ in })
        // Held from 90 s for 12 s: 2 s left when made at 100 s.
        let mark = try XCTUnwrap(WindwardMarkReadings(tracker(bearing: 20, hold: 12), at: 100))
        XCTAssertEqual(mark.laylineStatus, .inside)
        model.update(
            .init(
                session: UUID(), readings: nil, mirrorSequence: 1, sentAt: Date(timeIntervalSince1970: 1030),
                mark: mark))
        for _ in 0..<2 {
            let shown = try XCTUnwrap(model.card.mark)
            XCTAssertNil(shown.laylineStatus)
            XCTAssertNil(shown.windFrom)
            XCTAssertNil(shown.tackAngle)
            XCTAssertEqual(shown.distance, mark.distance)
            XCTAssertEqual(shown.bearing, mark.bearing)
            XCTAssertFalse(model.card.markIsStale)
            clock = clock.advanced(by: .seconds(3))
            model.tick()
        }
        model.stop()
    }

    /// The layline sentence goes through the spoken-cue gate: said with any cue on, dropped
    /// while man overboard owns the audio, and never made with cues off.
    func testLaylineSentenceFollowsTheCueGate() throws {
        final class Synth: CueSynthesizer {
            var spoken: [String] = []
            var onEvent: ((CueSynthesizerEvent) -> Void)?
            var isSpeaking = false
            func speak(_ text: String) { spoken.append(text) }
            func stopNow() {}
        }
        final class Session: CueAudioSession {
            func activate() -> Bool { true }
            func deactivate() {}
        }
        let synth = Synth()
        var blockers = SpokenCueBlockers()
        let speaker = CueSpeaker(synthesizer: synth, session: Session(), blockers: { _ in blockers })
        var settings = SportSettings.standard(for: .sailing)
        XCTAssertNil(SessionCues(sport: .sailing, settings: settings, speaker: speaker))
        settings.spokenCues.onLap = true
        settings.distanceUnit = .metric
        var cues = try XCTUnwrap(SessionCues(sport: .sailing, settings: settings, speaker: speaker))
        var engine = SessionEngine(sport: .sailing)
        engine.advance(to: 100)
        XCTAssertEqual(cues.layline(LaylineCue(side: .port, t: 100, distance: 420), metrics: engine.snapshot), .spoken)
        XCTAssertEqual(synth.spoken, ["Port layline, mark 420 meters."])
        blockers.manOverboard = true
        engine.advance(to: 200)
        XCTAssertEqual(
            cues.layline(LaylineCue(side: .starboard, t: 200, distance: 300), metrics: engine.snapshot),
            .muted(.manOverboard))
        XCTAssertEqual(synth.spoken.count, 1)
    }

    /// Sol review of #306: a ping pressed just before a man-overboard press finished on its
    /// timer and buzzed `.sync`/`.failure` over the MOB confirmation, and a layline from a
    /// fix the MOB press released passed the gate. Both are routine haptics through
    /// `HapticGate` (#308), which drops them during a press, while the mark is active and
    /// just after its haptic; the countdown and the anchor alarm, which the gate does not
    /// know, hold them back too.
    func testMarkHapticsGiveWayToManOverboardAndOtherSafetyStates() {
        var played: [Haptics.Event] = []
        var safetyActive = false
        var now = 100.0
        let gate = HapticGate(clock: { now }, isSafetyActive: { safetyActive }, player: { played.append($0) })
        let mark = WindwardMark(latitude: 10, longitude: -30, time: 0, fixes: 3, accuracy: 4)
        XCTAssertEqual(Haptics.Event.layline.priority, .routine)

        XCTAssertTrue(SessionRecorder.playPingResult(.marked(mark), blockers: .none, haptics: gate))
        XCTAssertTrue(SessionRecorder.playPingResult(.failed, blockers: .none, haptics: gate))
        XCTAssertEqual(played, [.sync, .failure])

        // A MOB press releasing held fixes: the ping finishes or a layline is reached
        // before the mark is active.
        played = []
        gate.holdingRoutine {
            XCTAssertFalse(SessionRecorder.playPingResult(.marked(mark), blockers: .none, haptics: gate))
            XCTAssertFalse(SessionRecorder.playPingResult(.failed, blockers: .none, haptics: gate))
            XCTAssertFalse(gate.play(.layline))
            gate.play(.manOverboard)
        }
        // The mark active, then cleared: still none within the guard after its haptic.
        safetyActive = true
        now += 10
        XCTAssertFalse(SessionRecorder.playPingResult(.failed, blockers: .none, haptics: gate))
        XCTAssertFalse(gate.play(.layline))
        safetyActive = false
        gate.play(.manOverboard)
        XCTAssertFalse(SessionRecorder.playPingResult(.marked(mark), blockers: .none, haptics: gate))
        XCTAssertEqual(played, [.manOverboard, .manOverboard])

        // An anchor alarm or a countdown, which the gate does not know.
        now += HapticGate.guardWindow
        played = []
        for blockers in [SpokenCueBlockers(anchorAlarm: true), SpokenCueBlockers(countdown: true)] {
            XCTAssertFalse(SessionRecorder.markFeedbackAllowed(blockers), "\(blockers)")
            XCTAssertFalse(SessionRecorder.playPingResult(.failed, blockers: blockers, haptics: gate), "\(blockers)")
        }
        XCTAssertEqual(played, [])
        // Water lock silences speech only; the wrist still gets the result.
        XCTAssertTrue(SessionRecorder.markFeedbackAllowed(SpokenCueBlockers(speakerUnavailable: true)))
        XCTAssertTrue(
            SessionRecorder.playPingResult(
                .failed, blockers: SpokenCueBlockers(speakerUnavailable: true), haptics: gate))
        XCTAssertEqual(played, [.failure])
    }

    /// The layline's banner, the cue's visible counterpart: the layline and the distance
    /// left, the sentence for VoiceOver, and a muted note (announced) when it was held back.
    func testLaylineBanner() {
        let knots = LiveDisplay(speed: .knots, distance: .nauticalMiles)
        let spoken = LiveBanner.layline(
            .init(id: 1, side: .port, distance: 420, cue: .spoken, windFrom: 0), display: knots)
        XCTAssertEqual(spoken.text, "Port layline · \(knots.distance(420))")
        XCTAssertEqual(spoken.kind, .layline)
        XCTAssertTrue(spoken.accessibilityLabel.hasPrefix("Port layline, mark "), spoken.accessibilityLabel)
        XCTAssertEqual(spoken.accessibilityIdentifier, "cue.laylineBanner")
        XCTAssertNil(spoken.note)
        XCTAssertFalse(spoken.announces, "the cue already said it")
        XCTAssertEqual(spoken.layline, LiveBanner.Layline(side: .port, windFrom: 0))

        let muted = LiveBanner.layline(
            .init(id: 2, side: .starboard, distance: 300, cue: .muted(.waterLock)), display: knots)
        XCTAssertTrue(muted.text.hasPrefix("Starboard layline · "))
        XCTAssertEqual(muted.note, "Cue muted: water lock")
        XCTAssertTrue(muted.accessibilityLabel.hasSuffix("Cue muted: water lock"))
        XCTAssertTrue(muted.announces)
        XCTAssertNotEqual(spoken.id, muted.id)

        // Below a distance alert or run, above a target cue or muted note.
        XCTAssertLessThan(LiveBanner.Kind.target, .layline)
        XCTAssertLessThan(LiveBanner.Kind.layline, .run)
    }

    /// Sol re-check of #306 (cd49748), 4: a port cue at 101 s with the hold ending at 102 s
    /// kept its banner up for its full 5 s, past the hold, and clearing the wind left it up
    /// too. A layline banner now shows only while the watch's readings still show its
    /// layline: it goes when the hold ends (by the clock, at the next tick), the wind is
    /// cleared or changed, the boat leaves the layline, or the readings go stale.
    func testLaylineBannerGoesWithItsLayline() throws {
        let knots = LiveDisplay(speed: .knots, distance: .nauticalMiles)
        // On the port layline, 2° past it, held from the first fix (90 s) for 12 s.
        var tracker = tracker(bearing: 47, hold: 12)
        let onLayline = try XCTUnwrap(WindwardMarkReadings(tracker, at: 101))
        guard case .reached(.port, _)? = onLayline.laylineStatus else {
            return XCTFail("expected the port layline: \(String(describing: onLayline.laylineStatus))")
        }
        let banner = LiveBanner.layline(
            .init(id: 1, side: .port, distance: 600, cue: .spoken, windFrom: onLayline.windFrom), display: knots)
        func slot() -> LiveBannerSlot {
            var slot = LiveBannerSlot()
            slot.offer(banner, at: Date(timeIntervalSince1970: 0))
            return slot
        }
        var kept = slot()
        XCTAssertFalse(kept.withdrawLayline(unlessShownBy: onLayline))
        XCTAssertEqual(kept.banner, banner)
        // The hold ends at 102 s: the next tick's readings hide the layline.
        var expired = slot()
        XCTAssertTrue(expired.withdrawLayline(unlessShownBy: WindwardMarkReadings(tracker, at: 102.5)))
        XCTAssertNil(expired.banner)
        // Stale readings, the starboard layline, or the wind set elsewhere or cleared.
        var stale = slot()
        XCTAssertTrue(stale.withdrawLayline(unlessShownBy: nil))
        var other = slot()
        let starboard = try XCTUnwrap(WindwardMarkReadings(self.tracker(bearing: -47, hold: 12), at: 101))
        XCTAssertTrue(other.withdrawLayline(unlessShownBy: starboard))
        tracker.setWind(22.5, at: 101)
        var changed = slot()
        XCTAssertTrue(changed.withdrawLayline(unlessShownBy: WindwardMarkReadings(tracker, at: 101)))
        tracker.setWind(nil, at: 101)
        var cleared = slot()
        XCTAssertTrue(cleared.withdrawLayline(unlessShownBy: WindwardMarkReadings(tracker, at: 101)))
        // Other banners are never withdrawn for the mark.
        var run = LiveBannerSlot()
        run.offer(.mutedCue(.init(id: 1, reason: .waterLock)), at: Date(timeIntervalSince1970: 0))
        XCTAssertFalse(run.withdrawLayline(unlessShownBy: nil))
        XCTAssertNotNil(run.banner)
    }

    /// Sol re-checks of #306 (bcb2d59 2, 79f817e): the recorder's clock is the boot uptime,
    /// which stops while the device sleeps, so after 170 s awake and 60 s asleep the hold saw
    /// 171 s at 231 s of real time. The hold runs on `HoldClock`, a continuous clock that
    /// counts the sleep; here it jumps across one. A layline banner goes the moment the hold
    /// ends by that clock, without waiting for new readings.
    func testTheHoldRunsOnTheContinuousClock() throws {
        let origin = ContinuousClock.now
        func at(_ seconds: Double) -> ContinuousClock.Instant { origin.advanced(by: .seconds(seconds)) }
        let clock = HoldClock(origin: origin)
        XCTAssertEqual(clock.seconds(at: at(231.25)), 231.25, accuracy: 1e-9)
        XCTAssertEqual(clock.instant(231.25), at(231.25))
        // Held from the first fix (160 s) for 12 s; at 171 s of session time the watch's tick
        // after waking, 60 s later on the continuous clock.
        var awake = tracker(bearing: 20, t: 170, hold: 12)
        let tick = clock.seconds(at: at(171))
        awake.advance(to: tick)
        XCTAssertEqual(WindwardMarkReadings(awake, at: 171, continuous: tick)?.laylineStatus, .inside)
        var woke = tracker(bearing: 20, t: 170, hold: 12)
        let wake = clock.seconds(at: at(231))
        // Hidden at once, before the tick latches it.
        let readings = try XCTUnwrap(WindwardMarkReadings(woke, at: 171, continuous: wake))
        XCTAssertEqual(readings.laylineStatus, .unavailable(.windExpired))
        XCTAssertNil(readings.windFrom)
        woke.advance(to: wake)
        XCTAssertEqual(woke.holdEnded, .expired)

        // On the port layline, held from the first fix (90 s) for 12 s: the banner stays up to
        // the hold's end and goes then, with the same readings.
        let held = tracker(bearing: 47, hold: 12)
        let onLayline = try XCTUnwrap(WindwardMarkReadings(held, at: 101, continuous: clock.seconds(at: at(101))))
        guard case .reached(.port, _)? = onLayline.laylineStatus else {
            return XCTFail("expected the port layline: \(String(describing: onLayline.laylineStatus))")
        }
        let until = clock.instant(try XCTUnwrap(held.holdUntil))
        XCTAssertEqual(until, at(102))
        let banner = LiveBanner.layline(
            .init(id: 1, side: .port, distance: 600, cue: .spoken, windFrom: onLayline.windFrom, holdUntil: until),
            display: LiveDisplay(speed: .knots, distance: .nauticalMiles))
        var slot = LiveBannerSlot()
        slot.offer(banner, at: Date(timeIntervalSince1970: 0))
        XCTAssertFalse(slot.withdrawLayline(unlessShownBy: onLayline, at: at(101.9)))
        XCTAssertTrue(slot.withdrawLayline(unlessShownBy: onLayline, at: until))
        XCTAssertNil(slot.banner)
        // Its lifetime: 5 s, or to the hold's end if sooner.
        XCTAssertEqual(LiveBannerSlot.end(of: banner, shownAt: at(100)), until)
        XCTAssertEqual(LiveBannerSlot.end(of: banner, shownAt: at(90)), at(95))
    }

    /// Sol re-check of #306 (ccdc976), 2: set at 100 s, "Inside" cached from a fix at 399 s,
    /// then the watch slept across the 400 s deadline and the Mark page redrew at 401 s before
    /// the recorder's refresh ran: it drew the cached layline. The page asks for the readings
    /// as they stand when it draws (`SessionRecorder.windwardMark(at:)`, through `asOf`).
    func testThePageChecksTheHoldWhenItDraws() throws {
        let origin = ContinuousClock.now
        func at(_ seconds: Double) -> ContinuousClock.Instant { origin.advanced(by: .seconds(seconds)) }
        let clock = HoldClock(origin: origin)
        var tracker = tracker(bearing: 20, t: 399)
        tracker.setWind(0, at: 100)
        let cached = try XCTUnwrap(WindwardMarkReadings(tracker, at: 399.5, continuous: 399.5))
        XCTAssertEqual(cached.laylineStatus, .inside, "the premise: cached inside")
        let until = clock.instant(try XCTUnwrap(tracker.holdUntil))
        XCTAssertEqual(until, at(400))
        // Before the deadline it stands; from it on, whatever was cached, no layline.
        XCTAssertEqual(cached.asOf(at(399.9), holdUntil: until), cached)
        for now in [at(400), at(401)] {
            let drawn = cached.asOf(now, holdUntil: until)
            XCTAssertEqual(drawn.laylineStatus, .unavailable(.windExpired))
            XCTAssertNil(drawn.windFrom)
            XCTAssertNil(drawn.tackAngle)
            XCTAssertEqual(WindwardMarkText.laylineDetail(drawn), "Laylines last 5 min. Set wind again.")
            XCTAssertEqual(drawn.distance, cached.distance)
            XCTAssertEqual(drawn.bearing, cached.bearing)
            XCTAssertEqual(drawn.vmc, cached.vmc)
        }
        // On a layline, or with the mark downwind (which still carries the wind), the same.
        for bearing in [47.0, 100] {
            var other = self.tracker(bearing: bearing, t: 399)
            other.setWind(0, at: 100)
            let shown = try XCTUnwrap(WindwardMarkReadings(other, at: 399.5, continuous: 399.5))
            XCTAssertTrue(shown.showsLaylines, "bearing \(bearing)")
            XCTAssertEqual(shown.asOf(at(401), holdUntil: until).laylineStatus, .unavailable(.windExpired))
        }
        // Laylines without a deadline are never trusted; readings without laylines stand.
        XCTAssertEqual(cached.asOf(at(0), holdUntil: nil).laylineStatus, .unavailable(.windExpired))
        let unset = try XCTUnwrap(WindwardMarkReadings(self.tracker(bearing: 20, userWind: nil), at: 100))
        XCTAssertFalse(unset.showsLaylines)
        XCTAssertEqual(unset.asOf(at(1000), holdUntil: nil), unset)
    }

    /// Sol re-checks of #306, ccdc976 3 and 9d9bfd5 3: a layline banner withdrawn as its hold
    /// ended still animated out, drawn past the deadline; and one whose 5 s ran out at
    /// Set + 299.9 s began its normal animated exit then, still drawn past Set + 300 s. A
    /// layline banner never animates out, for any reason; other banners do as before.
    func testALaylineBannerNeverAnimatesOut() throws {
        let origin = ContinuousClock.now
        func at(_ seconds: Double) -> ContinuousClock.Instant { origin.advanced(by: .seconds(seconds)) }
        let held = tracker(bearing: 47, hold: 12)
        let onLayline = try XCTUnwrap(WindwardMarkReadings(held, at: 101))
        // Set at 0 s, the hold ending at 300 s; the banner shown at 294.9 s.
        let until = at(300)
        let banner = LiveBanner.layline(
            .init(id: 1, side: .port, distance: 600, cue: .spoken, windFrom: onLayline.windFrom, holdUntil: until),
            display: knots)
        XCTAssertFalse(banner.exitAnimates)
        func slot() -> LiveBannerSlot {
            var slot = LiveBannerSlot()
            slot.offer(banner, at: Date(timeIntervalSince1970: 0))
            XCTAssertTrue(slot.animates, "it animates in")
            return slot
        }
        // Its 5 s run out at 299.9 s, before the deadline: gone at once all the same.
        XCTAssertEqual(LiveBannerSlot.end(of: banner, shownAt: at(294.9)), at(299.9))
        var lifetime = slot()
        lifetime.expire(banner)
        XCTAssertNil(lifetime.banner)
        XCTAssertFalse(lifetime.animates)
        // Withdrawn at the deadline, by the readings saying the hold ended, off the layline,
        // or with stale readings.
        var expired = slot()
        XCTAssertTrue(expired.withdrawLayline(unlessShownBy: onLayline, at: until))
        XCTAssertFalse(expired.animates)
        for gate in [LaylineGate.windShifted, .windExpired] {
            var ended = onLayline
            (ended.layline, ended.laylineSide, ended.laylineBeyond) = ("unavailable", nil, nil)
            (ended.laylineGate, ended.windFrom, ended.tackAngle) = (gate.rawValue, nil, nil)
            var withdrawn = slot()
            XCTAssertTrue(withdrawn.withdrawLayline(unlessShownBy: ended, at: at(101)))
            XCTAssertFalse(withdrawn.animates, "\(gate)")
        }
        var off = slot()
        let inside = try XCTUnwrap(WindwardMarkReadings(tracker(bearing: 20, hold: 12), at: 101))
        XCTAssertTrue(off.withdrawLayline(unlessShownBy: inside, at: at(101)))
        XCTAssertFalse(off.animates)
        var stale = slot()
        XCTAssertTrue(stale.withdrawLayline(unlessShownBy: nil, at: at(101)))
        XCTAssertFalse(stale.animates)
        // Dismissed (man overboard, say), or replaced by another banner.
        var dismissed = slot()
        dismissed.dismiss(banner.id)
        XCTAssertFalse(dismissed.animates)
        let muted = LiveBanner.mutedCue(.init(id: 1, reason: .waterLock))
        var replaced = slot()
        replaced.offer(muted, at: Date(timeIntervalSince1970: 10))
        XCTAssertFalse(replaced.animates)
        // The next banner animates in, and other banners animate out.
        expired.offer(muted, at: Date(timeIntervalSince1970: 10))
        XCTAssertTrue(expired.animates)
        expired.expire(muted)
        XCTAssertTrue(expired.animates)
        var other = LiveBannerSlot()
        other.offer(muted, at: Date(timeIntervalSince1970: 0))
        other.dismiss(muted.id)
        XCTAssertTrue(other.animates)
    }

    /// Sol re-check of #306 (aefd334), 2: a layline banner shown at Set + 298 s, the watch
    /// asleep across the deadline, and the overlay redrawn at Set + 301 s before the banner's
    /// task or the recorder's refresh ran: it drew the banner from the slot. The overlay
    /// decides as it draws (`LiveBannerSlot.drawn(by:at:)`, with the readings as they stand
    /// then).
    func testTheOverlayDecidesAsItDraws() throws {
        let origin = ContinuousClock.now
        func at(_ seconds: Double) -> ContinuousClock.Instant { origin.advanced(by: .seconds(seconds)) }
        let clock = HoldClock(origin: origin)
        var tracker = tracker(bearing: 47, t: 398)
        tracker.setWind(0, at: 100)
        let cached = try XCTUnwrap(WindwardMarkReadings(tracker, at: 398.5, continuous: 398.5))
        guard case .reached(.port, _)? = cached.laylineStatus else {
            return XCTFail("the premise: on the port layline: \(String(describing: cached.laylineStatus))")
        }
        let until = clock.instant(try XCTUnwrap(tracker.holdUntil))
        XCTAssertEqual(until, at(400))
        let banner = LiveBanner.layline(
            .init(id: 1, side: .port, distance: 600, cue: .spoken, windFrom: cached.windFrom, holdUntil: until),
            display: knots)
        var slot = LiveBannerSlot()
        slot.offer(banner, at: Date(timeIntervalSince1970: 0))
        // Drawn before the deadline; not at or after it, though still in the slot.
        XCTAssertEqual(slot.drawn(by: cached.asOf(at(398), holdUntil: until), at: at(398)), banner)
        for now in [at(400), at(401)] {
            XCTAssertNil(slot.drawn(by: cached.asOf(now, holdUntil: until), at: now))
            // Even from readings cached on the layline, by the banner's own deadline.
            XCTAssertNil(slot.drawn(by: cached, at: now))
        }
        XCTAssertEqual(slot.banner, banner)
        // Not once the hold has ended (a disagreeing turn), even before the deadline.
        var ended = cached
        ended.windHoldEnded = WindHoldEnd.shifted.rawValue
        XCTAssertNil(slot.drawn(by: ended, at: at(398)))
        // Nor with no readings; other banners draw whatever the mark says.
        XCTAssertNil(slot.drawn(by: nil, at: at(398)))
        var muted = LiveBannerSlot()
        muted.offer(.mutedCue(.init(id: 1, reason: .waterLock)), at: Date(timeIntervalSince1970: 0))
        XCTAssertNotNil(muted.drawn(by: nil, at: at(401)))
    }

    /// Sol re-check of #306, 4d046f6: the port layline reached with spoken cues off (so the
    /// banner is announced to VoiceOver after `announcementDelay`) 100 ms before the hold's
    /// deadline, and the watch asleep across both. If the announcement's task ran before the
    /// banner's expiry, VoiceOver read "Port layline" after the banner was gone. The
    /// announcement checks the readings by the clock just before it posts. Here the model's
    /// clock is injected and no expiry runs at all, so the announcement always runs first.
    /// Sol re-check of #306, 7644a26: VoiceOver queues an announcement and the app cannot
    /// take it back, so one posted with 200 ms left could be read after the deadline. A
    /// layline banner is posted only with at least `laylineAnnouncementMargin` (5 s) left.
    func testALaylineAnnouncementChecksTheHoldAsItPosts() async throws {
        let origin = ContinuousClock.now
        func at(_ seconds: Double) -> ContinuousClock.Instant { origin.advanced(by: .seconds(seconds)) }
        let clock = HoldClock(origin: origin)
        var tracker = tracker(bearing: 47, t: 398)
        tracker.setWind(0, at: 100)
        let cached = try XCTUnwrap(WindwardMarkReadings(tracker, at: 398.5, continuous: 398.5))
        guard case .reached(.port, _)? = cached.laylineStatus else {
            return XCTFail("the premise: on the port layline: \(String(describing: cached.laylineStatus))")
        }
        let until = clock.instant(try XCTUnwrap(tracker.holdUntil))
        XCTAssertEqual(until, at(400))
        let banner = LiveBanner.layline(
            .init(id: 1, side: .port, distance: 600, cue: .notSpoken, windFrom: cached.windFrom, holdUntil: until),
            display: knots)
        XCTAssertTrue(banner.announces, "the premise: spoken cues off, so VoiceOver reads it")
        let ended: WindwardMarkReadings = {
            var ended = cached
            ended.windHoldEnded = WindHoldEnd.shifted.rawValue
            return ended
        }()

        /// Offers the banner at 399.9 s and runs its announcement with the clock at `postAt`
        /// and the recorder's readings from `readings`. Returns what was posted.
        func announced(
            postAt: ContinuousClock.Instant,
            readings: @escaping @MainActor (ContinuousClock.Instant) -> WindwardMarkReadings?
        ) async -> [LiveBanner.ID] {
            var posted: [LiveBanner.ID] = []
            let model = LiveBannerModel(delay: .zero, post: { posted.append($0.id) }, now: { postAt })
            model.offer(banner, readings: readings)
            XCTAssertEqual(model.banner, banner, "still in the slot: no expiry has run")
            await model.announcement?.value
            return posted
        }
        // Past the deadline, the readings cached on the layline or brought up to date: silent.
        for postAt in [until, at(401)] {
            let stale = await announced(postAt: postAt) { _ in cached }
            XCTAssertEqual(stale, [], "cached readings, at \(postAt)")
            let current = await announced(postAt: postAt) { cached.asOf($0, holdUntil: until) }
            XCTAssertEqual(current, [], "current readings, at \(postAt)")
        }
        // Inside the hold, but ended by a disagreeing turn, or with no readings: silent.
        let shifted = await announced(postAt: at(360)) { _ in ended }
        XCTAssertEqual(shifted, [])
        let none = await announced(postAt: at(360)) { _ in nil }
        XCTAssertEqual(none, [])
        // Inside the hold, still on the layline: announced with 5 s or more left, not with
        // less.
        XCTAssertEqual(LiveBanner.laylineAnnouncementMargin, .seconds(5))
        let cases: [(left: Double, expected: [LiveBanner.ID])] = [
            (0.2, []), (4.9, []), (5, [banner.id]), (5.1, [banner.id]), (60, [banner.id]),
        ]
        for (left, expected) in cases {
            let inside = await announced(postAt: at(400 - left)) { cached.asOf($0, holdUntil: until) }
            XCTAssertEqual(inside, expected, "\(left) s left")
        }
        // A layline banner with no deadline known is not announced.
        let noDeadline = LiveBanner.layline(
            .init(id: 3, side: .port, distance: 600, cue: .notSpoken, windFrom: cached.windFrom, holdUntil: nil),
            display: knots)
        XCTAssertFalse(noDeadline.mayAnnounce(by: cached, at: at(300)))
        // Other banners are announced whatever the mark says.
        var posted: [LiveBanner.ID] = []
        let model = LiveBannerModel(delay: .zero, post: { posted.append($0.id) }, now: { at(401) })
        let muted = LiveBanner.mutedCue(.init(id: 2, reason: .waterLock))
        model.offer(muted)
        await model.announcement?.value
        XCTAssertEqual(posted, [muted.id])
    }

    /// Sol re-check of #306 (aefd334), 3: a layline banner shown at 31 m, then a fix at 28 m
    /// carrying a turn that disagrees with the user's wind. The readings say "at the mark",
    /// not that the wind shifted, so the banner animated out. Whatever the readings show, a
    /// hold that has ended removes the banner at once.
    func testADisagreementAtTheMarkRemovesTheBannerAtOnce() throws {
        var tracker = tracker(bearing: 47, distance: 31)
        let onLayline = try XCTUnwrap(WindwardMarkReadings(tracker, at: 100))
        guard case .reached(.port, _)? = onLayline.laylineStatus else {
            return XCTFail("the premise: on the port layline: \(String(describing: onLayline.laylineStatus))")
        }
        let banner = LiveBanner.layline(
            .init(
                id: 1, side: .port, distance: 31, cue: .spoken, windFrom: onLayline.windFrom,
                holdUntil: ContinuousClock.now.advanced(by: .seconds(200))),
            display: knots)
        var slot = LiveBannerSlot()
        slot.offer(banner, at: Date(timeIntervalSince1970: 0))
        // The fix at 28 m, with a tack measuring 060° (60° off the setting's 000°).
        let point = Geo.destination(lat: Self.markPoint.lat, lon: Self.markPoint.lon, bearing: 47 + 180, distance: 28)
        tracker.ingest(
            GPSFix(
                t: 101, latitude: point.lat, longitude: point.lon, horizontalAccuracy: 5, speed: 4, course: 0,
                courseAccuracy: 5),
            sailing: LiveSailing(
                wind: WindEstimate(
                    fromDegrees: 0, axisConfidence: 0.9, axisUncertainty: 4, legCourses: [-45, 45], legAngle: 90,
                    side: .unresolved),
                tacks: 4, windMeasurements: [WindMeasurement(t: 100.5, axis: 60)]))
        XCTAssertEqual(tracker.holdEnded, .shifted)
        let atMark = try XCTUnwrap(WindwardMarkReadings(tracker, at: 101))
        XCTAssertEqual(atMark.laylineStatus, .unavailable(.atMark))
        XCTAssertTrue(slot.withdrawLayline(unlessShownBy: atMark))
        XCTAssertNil(slot.banner)
        XCTAssertFalse(slot.animates)
        // At the mark with the hold still running: at once too, as every layline banner goes.
        var still = self.tracker(bearing: 47, distance: 31)
        still.ingest(
            GPSFix(
                t: 101, latitude: point.lat, longitude: point.lon, horizontalAccuracy: 5, speed: 4, course: 0,
                courseAccuracy: 5),
            sailing: nil)
        var reached = LiveBannerSlot()
        reached.offer(banner, at: Date(timeIntervalSince1970: 0))
        let arrived = try XCTUnwrap(WindwardMarkReadings(still, at: 101))
        XCTAssertEqual(arrived.laylineStatus, .unavailable(.atMark))
        XCTAssertTrue(reached.withdrawLayline(unlessShownBy: arrived))
        XCTAssertFalse(reached.animates)
    }

    /// Sol re-check of #306 (aefd334), 4: cached readings with no laylines for the estimate's
    /// sake ("No wind estimate", say) kept that message on waking past the deadline, though
    /// the hold's end comes before it. Past the deadline it reads "Laylines last 5 min".
    func testTheExpiryReasonShowsAsSoonAsTheDeadlinePasses() throws {
        let origin = ContinuousClock.now
        func at(_ seconds: Double) -> ContinuousClock.Instant { origin.advanced(by: .seconds(seconds)) }
        let clock = HoldClock(origin: origin)
        var tracker = tracker(bearing: 20, t: 399, wind: nil)
        tracker.setWind(0, at: 100)
        let cached = try XCTUnwrap(WindwardMarkReadings(tracker, at: 399.5, continuous: 399.5))
        XCTAssertEqual(cached.laylineStatus, .unavailable(.noWind), "the premise: no estimate")
        let until = clock.instant(try XCTUnwrap(tracker.holdUntil))
        XCTAssertEqual(cached.asOf(at(399.9), holdUntil: until), cached)
        for now in [at(400), at(401)] {
            let drawn = cached.asOf(now, holdUntil: until)
            XCTAssertEqual(drawn.laylineStatus, .unavailable(.windExpired))
            XCTAssertEqual(WindwardMarkText.laylineDetail(drawn), "Laylines last 5 min. Set wind again.")
            XCTAssertEqual(drawn.distance, cached.distance)
        }
        // Each estimate gate gives way; at the mark, no wind set, or an ended hold stand.
        for gate in [LaylineGate.noWind, .lightAir, .lowConfidence, .markDownwind] {
            var gated = cached
            gated.laylineGate = gate.rawValue
            XCTAssertEqual(gated.asOf(at(401), holdUntil: until).laylineStatus, .unavailable(.windExpired), "\(gate)")
        }
        for gate in [LaylineGate.atMark, .windNotSet, .windShifted, .windExpired] {
            var kept = cached
            kept.laylineGate = gate.rawValue
            XCTAssertEqual(kept.asOf(at(401), holdUntil: until), kept, "\(gate)")
        }
    }
}
