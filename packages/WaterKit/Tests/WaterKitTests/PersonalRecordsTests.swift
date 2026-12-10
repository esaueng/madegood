import Foundation
import Testing

@testable import WaterKit

@Suite struct PersonalRecordsTests {
    private static func id(_ n: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-4000-8000-%012d", n))!
    }

    private func session(
        _ n: Int, _ sport: Sport, startedAt: Double, _ values: [PersonalRecordKind: Double]
    ) -> PersonalRecordSession {
        PersonalRecordSession(sessionId: Self.id(n), sport: sport, startedAt: startedAt, values: values)
    }

    // MARK: Computing

    @Test func eachKindKeepsTheBestAndTheSessionThatSetIt() throws {
        let sessions = [
            session(1, .kayak, startedAt: 100, [.paddle500m: 150, .longestTime: 3_600, .longestDistance: 9_000]),
            session(2, .kayak, startedAt: 200, [.paddle500m: 140, .paddle1km: 300, .longestTime: 1_800]),
            session(3, .windsurfing, startedAt: 300, [.speed2s: 15, .alpha500: 12]),
            session(4, .windsurfing, startedAt: 400, [.speed2s: 14, .alpha500: 13]),
        ]
        let records = PersonalRecords(sessions)
        // A time: the lowest wins.
        #expect(records.record(.paddle500m, sport: .kayak)?.value == 140)
        #expect(records.record(.paddle500m, sport: .kayak)?.sessionId == Self.id(2))
        #expect(records.record(.paddle1km, sport: .kayak)?.sessionId == Self.id(2))
        #expect(records.record(.paddle5km, sport: .kayak) == nil)
        // Distance and time: the highest wins.
        #expect(records.record(.longestTime, sport: .kayak)?.sessionId == Self.id(1))
        #expect(records.record(.longestDistance, sport: .kayak)?.value == 9_000)
        #expect(records.record(.speed2s, sport: .windsurfing)?.sessionId == Self.id(3))
        #expect(records.record(.alpha500, sport: .windsurfing)?.sessionId == Self.id(4))
        // Sports are kept apart.
        #expect(records.record(.longestTime, sport: .canoe) == nil)
        #expect(records.values(for: .windsurfing) == [.speed2s: 15, .alpha500: 13])
    }

    @Test func aTieKeepsTheSessionThatSetItFirst() {
        let later = session(1, .sup, startedAt: 500, [.paddle1km: 300])
        let earlier = session(2, .sup, startedAt: 100, [.paddle1km: 300])
        // Order of the input does not matter.
        #expect(PersonalRecords([later, earlier]).record(.paddle1km, sport: .sup)?.sessionId == Self.id(2))
        #expect(PersonalRecords([earlier, later]).record(.paddle1km, sport: .sup)?.sessionId == Self.id(2))
        // The same value summed differently (within rounding) is still a tie.
        let rounded = session(3, .sup, startedAt: 600, [.paddle1km: 300 * (1 - 1e-12)])
        #expect(PersonalRecords([earlier, rounded]).record(.paddle1km, sport: .sup)?.sessionId == Self.id(2))
        // Same start: the lower ID.
        let twin = session(0, .sup, startedAt: 100, [.paddle1km: 300])
        #expect(PersonalRecords([earlier, twin]).record(.paddle1km, sport: .sup)?.sessionId == Self.id(0))
    }

    @Test func deletingTheRecordSessionRevertsToTheNextBestAndRestoringBringsItBack() {
        let a = session(1, .sailing, startedAt: 100, [.upwindVMG: 2.5, .longestDistance: 10_000])
        let b = session(2, .sailing, startedAt: 200, [.upwindVMG: 3.1, .longestDistance: 8_000])
        let c = session(3, .sailing, startedAt: 300, [.upwindVMG: 2.9])
        let all = PersonalRecords([a, b, c])
        #expect(all.record(.upwindVMG, sport: .sailing)?.sessionId == Self.id(2))
        // b moves to Recently Deleted: the library no longer lists it.
        let deleted = PersonalRecords([a, c])
        #expect(deleted.record(.upwindVMG, sport: .sailing)?.sessionId == Self.id(3))
        #expect(deleted.record(.upwindVMG, sport: .sailing)?.value == 2.9)
        #expect(deleted.record(.longestDistance, sport: .sailing)?.sessionId == Self.id(1))
        // Restored, it is the record again.
        #expect(PersonalRecords([a, c, b]) == all)
        // A re-analysis that lowers its value hands the record back.
        let reanalyzed = session(2, .sailing, startedAt: 200, [.upwindVMG: 2.0])
        #expect(PersonalRecords([a, reanalyzed, c]).record(.upwindVMG, sport: .sailing)?.sessionId == Self.id(3))
        // Nothing left: no record.
        #expect(PersonalRecords([]).records.isEmpty)
    }

    @Test func invalidValuesAndOtherSportsKindsAreLeftOut() {
        let values: [PersonalRecordKind: Double] = [
            .paddle500m: 0, .paddle1km: -5, .paddle5km: .nan, .longestTime: .infinity, .longestDistance: 1_000,
            .speed2s: 20, .upwindVMG: 3,
        ]
        let kept = PersonalRecordSession(sessionId: Self.id(1), sport: .canoe, startedAt: 0, values: values)
        #expect(kept.values == [.longestDistance: 1_000])
        // A negative upwind VMG (more time pinching than gaining) is no record.
        #expect(session(2, .sailing, startedAt: 0, [.upwindVMG: -0.4]).values.isEmpty)
    }

    @Test func valuesComeFromWhatSessionDetailShows() {
        var metrics = LiveMetrics.empty
        metrics.movingTime = 1_200
        metrics.distance = 3_000
        metrics.maxSpeed2s = 9
        metrics.maxSpeed10s = 8
        metrics.paddlingBests = PaddlingDistanceBests(
            best500m: PaddlingDistanceBest(distance: 500, time: 160, range: 10...170),
            best1km: PaddlingDistanceBest(distance: 1_000, time: 340, range: 10...350))
        metrics.speedCategories = SpeedCategories(
            best5x10s: 7, best100m: SpeedBest(speed: 8.5, range: 0...12), alpha500: SpeedBest(speed: 6, range: 0...80))
        let kayak = PersonalRecordSession(sessionId: Self.id(1), sport: .kayak, startedAt: 0, metrics: metrics)
        #expect(kayak.values == [.longestTime: 1_200, .longestDistance: 3_000, .paddle500m: 160, .paddle1km: 340])
        let windsurf = PersonalRecordSession(sessionId: Self.id(2), sport: .windsurfing, startedAt: 0, metrics: metrics)
        #expect(
            windsurf.values == [
                .longestTime: 1_200, .longestDistance: 3_000, .speed2s: 9, .speed10s: 8, .speed5x10s: 7,
                .speed100m: 8.5, .alpha500: 6,
            ])
        let sailing = PersonalRecordSession(
            sessionId: Self.id(3), sport: .sailing, startedAt: 0, metrics: metrics, upwindVMG: 2.2)
        #expect(sailing.values[.upwindVMG] == 2.2)
        #expect(sailing.values[.speed2s] == nil)
    }

    @Test func olderSummariesWithoutAMetricOnlyMissThatRecord() {
        // A summary from before distance bests (or a sailing session without the user's wind)
        // still counts for the records it has.
        var metrics = LiveMetrics.empty
        metrics.movingTime = 600
        metrics.distance = 1_500
        let old = PersonalRecordSession(sessionId: Self.id(1), sport: .sup, startedAt: 0, metrics: metrics)
        #expect(old.values == [.longestTime: 600, .longestDistance: 1_500])
        let newer = session(2, .sup, startedAt: 10, [.paddle500m: 200, .longestTime: 300])
        let records = PersonalRecords([old, newer])
        #expect(records.record(.paddle500m, sport: .sup)?.sessionId == Self.id(2))
        #expect(records.record(.longestTime, sport: .sup)?.sessionId == Self.id(1))
    }

    @Test func replayedSessionsGiveTheirDistanceBestsAsRecords() throws {
        let fixes = (0...700).map { second -> GPSFix in
            let t = Double(second)
            let point = Geo.destination(lat: 0, lon: 0, bearing: 90, distance: t * 2.5)
            return GPSFix(t: t, latitude: point.lat, longitude: point.lon, horizontalAccuracy: 5, speed: 2.5)
        }
        let track = Track(
            sessionId: Self.id(9), sport: .kayak, startedAt: Date(timeIntervalSince1970: 1_000), gps: fixes)
        let replay = SessionReplay(track: track)
        let session = PersonalRecordSession(
            sessionId: track.sessionId, sport: .kayak, startedAt: 1_000, metrics: replay.metrics)
        let time = try #require(session.values[.paddle500m])
        #expect(abs(time - 200) < 1e-3)
        #expect(session.values[.paddle500m] == replay.metrics.paddlingBests?.best500m?.time)
    }

    // MARK: The watch's copy

    @Test func snapshotRoundTripsAsAPropertyList() throws {
        let sessions = [
            session(1, .kayak, startedAt: 4_999_000, [.paddle500m: 150]),
            session(2, .windsurfing, startedAt: 10, [.speed10s: 12.5]),
        ]
        let snapshot = PersonalRecordsSnapshot(
            records: PersonalRecords(sessions), sessions: sessions, now: 5_000_000)
        // Only recent sessions are listed.
        #expect(snapshot.recentSessions == [Self.id(1)])
        let plist = snapshot.propertyList
        #expect(PropertyListSerialization.propertyList(plist, isValidFor: .binary))
        let read = try #require(PersonalRecordsSnapshot(propertyList: plist))
        #expect(read == snapshot)
    }

    @Test func snapshotReadsWhatItKnowsAndRejectsNewerVersions() throws {
        var plist = PersonalRecordsSnapshot(
            values: [.kayak: [.paddle500m: 150]], recentSessions: [], computedAt: 5
        ).propertyList
        // A newer iPhone's sports and kinds are skipped; invalid values too.
        plist["records"] = [
            "kayak": ["paddle500m": 150, "paddle10km": 3_000, "movingTime": -1, "speed2s": 9],
            "kitefoil": ["movingTime": 100], "sup": "garbage",
        ]
        plist["extra"] = true
        let read = try #require(PersonalRecordsSnapshot(propertyList: plist))
        #expect(read.values == [.kayak: [.paddle500m: 150]])
        plist["version"] = 2
        #expect(PersonalRecordsSnapshot(propertyList: plist) == nil)
        #expect(PersonalRecordsSnapshot(propertyList: nil) == nil)
        #expect(PersonalRecordsSnapshot(propertyList: ["version": 1]) == nil)
        #expect(PersonalRecordsSnapshot(propertyList: "records") == nil)
    }

    @Test func localSessionsOnlyRaiseRecordsTheIPhoneHasNotCounted() {
        let snapshot = PersonalRecordsSnapshot(
            values: [.kayak: [.paddle500m: 150, .longestTime: 3_000]], recentSessions: [Self.id(1)], computedAt: 0)
        let counted = session(1, .kayak, startedAt: 0, [.paddle500m: 120])
        let pending = session(2, .kayak, startedAt: 0, [.paddle500m: 140, .longestTime: 1_000, .paddle1km: 330])
        let other = session(3, .canoe, startedAt: 0, [.paddle500m: 100])
        let effective = PersonalRecordsSnapshot.effective(snapshot, local: [counted, pending, other], sport: .kayak)
        // The pending session's better 500 m and new 1 km count; its shorter time does not
        // lower the record; the counted one is the iPhone's business (it may have been trimmed
        // or deleted since).
        #expect(effective == [.paddle500m: 140, .longestTime: 3_000, .paddle1km: 330])
        // No snapshot: no records, whatever this device recorded.
        #expect(PersonalRecordsSnapshot.effective(nil, local: [pending], sport: .kayak).isEmpty)
        // A sport the iPhone has no records for yet.
        #expect(PersonalRecordsSnapshot.effective(snapshot, local: [], sport: .sailing).isEmpty)
    }

    @Test func localSessionsArePrunedOnceCountedOrOld() {
        let snapshot = PersonalRecordsSnapshot(values: [:], recentSessions: [Self.id(1)], computedAt: 0)
        let local = [
            session(1, .kayak, startedAt: 1_000, [.longestTime: 10]),
            session(2, .kayak, startedAt: 1_000, [.longestTime: 10]),
            session(3, .kayak, startedAt: 0, [.longestTime: 10]),
        ]
        let now = PersonalRecordsSnapshot.recentWindow + 500
        #expect(PersonalRecordsSnapshot.pruned(local, snapshot: snapshot, now: now).map(\.sessionId) == [Self.id(2)])
        #expect(PersonalRecordsSnapshot.pruned(local, snapshot: nil, now: now).count == 2)
    }

    @Test func localSessionRoundTripsAsAPropertyList() throws {
        let local = session(4, .windsurfing, startedAt: 12.5, [.alpha500: 11, .longestDistance: 20_000])
        let plist = local.propertyList
        #expect(PropertyListSerialization.propertyList(plist, isValidFor: .binary))
        #expect(PersonalRecordSession(propertyList: plist) == local)
        #expect(PersonalRecordSession(propertyList: ["id": "nope"]) == nil)
    }

    // MARK: Live alert

    private func metrics(
        elapsed: Double, movingTime: Double = 0, distance: Double = 0, speed: Double? = 2,
        best500: Double? = nil, max2s: Double? = nil, finished: Bool = false
    ) -> LiveMetrics {
        var metrics = LiveMetrics.empty
        metrics.elapsed = elapsed
        metrics.movingTime = movingTime
        metrics.distance = distance
        metrics.speed = speed
        metrics.maxSpeed2s = max2s
        metrics.isFinished = finished
        if let best500 {
            metrics.paddlingBests = PaddlingDistanceBests(
                best500m: PaddlingDistanceBest(distance: 500, time: best500, range: 0...best500))
        }
        return metrics
    }

    @Test func withoutRecordsNothingIsAnnounced() {
        var watch = PersonalRecordWatch(sport: .kayak, records: [:])
        #expect(watch.isEmpty)
        let result1 = watch.update(metrics(elapsed: 900, movingTime: 900, distance: 2_000, best500: 100))
        #expect(result1 == nil)
    }

    @Test func eachRecordIsAnnouncedOnceWhenBeaten() throws {
        var watch = PersonalRecordWatch(sport: .kayak, records: [.paddle500m: 150, .longestTime: 3_600])
        // Equal is not beaten.
        let result2 = watch.update(metrics(elapsed: 200, best500: 150))
        #expect(result2 == nil)
        let result3 = watch.update(metrics(elapsed: 210, best500: 149))
        let alert = try #require(result3)
        #expect(alert.kinds == [.paddle500m])
        #expect(alert.values[.paddle500m] == 149)
        // A faster one later in the session is not announced again.
        let result4 = watch.update(metrics(elapsed: 600, best500: 120))
        #expect(result4 == nil)
        let result5 = watch.update(metrics(elapsed: 3_700, movingTime: 3_601, best500: 120))
        let longest = try #require(result5)
        #expect(longest.kinds == [.longestTime])
        #expect(watch.announced == [.paddle500m, .longestTime])
    }

    @Test func alertsAreSpacedAndRecordsBeatenMeanwhileAreSaidTogether() throws {
        var watch = PersonalRecordWatch(sport: .windsurfing, records: [.speed2s: 10, .longestDistance: 5_000])
        let result6 = watch.update(metrics(elapsed: 100, max2s: 11))
        #expect(try #require(result6).kinds == [.speed2s])
        // The distance record falls 10 s later: it waits for the gap.
        let result7 = watch.update(metrics(elapsed: 110, distance: 5_001, max2s: 11))
        #expect(result7 == nil)
        let updated = watch.update(metrics(elapsed: 100 + PersonalRecordWatch.minimumGap, distance: 5_002, max2s: 11))
        let next = try #require(updated)
        #expect(next.kinds == [.longestDistance])
        #expect(next.values[.longestDistance] == 5_002)
    }

    @Test func distanceBestsWaitWhileMovingAtVehicleSpeed() throws {
        var watch = PersonalRecordWatch(sport: .canoe, records: [.paddle500m: 150])
        let result8 = watch.update(metrics(elapsed: 100, speed: 12, best500: 90))
        #expect(result8 == nil)
        // Back at paddling speed (a vehicle leg would have been rolled back by now).
        let result9 = watch.update(metrics(elapsed: 140, speed: 3, best500: 140))
        #expect(try #require(result9).kinds == [.paddle500m])
    }

    @Test func nothingIsAnnouncedAfterTheSessionEnds() {
        var watch = PersonalRecordWatch(sport: .motorboating, records: [.longestTime: 60])
        let result10 = watch.update(metrics(elapsed: 100, movingTime: 90, finished: true))
        #expect(result10 == nil)
    }

    @Test func recordsOfOtherSportsAndInvalidValuesAreIgnored() {
        let watch = PersonalRecordWatch(sport: .sailing, records: [.paddle500m: 100, .upwindVMG: .nan, .longestTime: 10])
        #expect(watch.records == [.longestTime: 10])
    }

    @Test func sailingUpwindVMGIsNeverAnnouncedLive() {
        // Live sailing has no wind side, so no upwind VMG to compare.
        var watch = PersonalRecordWatch(sport: .sailing, records: [.upwindVMG: 0.1])
        var live = metrics(elapsed: 500)
        live.sailing = LiveSailing(wind: nil, tacks: 0, gybes: 0)
        let result11 = watch.update(live)
        #expect(result11 == nil)
    }

    // MARK: Words

    @Test func theCueSaysNewPersonalBestNeverASessionBestsWords() {
        let one = PersonalRecordAlert(kinds: [.paddle500m], values: [.paddle500m: 125.4])
        #expect(
            SpokenCue.personalRecord(one, sport: .kayak, speedUnit: .kilometresPerHour, distanceUnit: .metric)
                == "New personal best. 500 meters in 2 minutes 5 seconds.")
        let knot = 1852.0 / 3600
        let two = PersonalRecordAlert(
            kinds: [.speed2s, .speed10s], values: [.speed2s: 27.2 * knot, .speed10s: 24.4 * knot])
        let text = SpokenCue.personalRecord(two, sport: .windsurfing, speedUnit: .knots, distanceUnit: .nauticalMiles)
        #expect(text == "New personal bests. Two second speed, 27.2 knots. Ten second speed, 24.4 knots.")
        #expect(!text.contains("New top speed") && !text.contains("New ten second best"))
        let many = PersonalRecordAlert(
            kinds: [.speed2s, .speed10s, .speed100m, .speed500m, .alpha500],
            values: [.speed2s: 10, .speed10s: 9, .speed100m: 9, .speed500m: 8, .alpha500: 7])
        #expect(
            SpokenCue.personalRecord(many, sport: .windsurfing, speedUnit: .knots, distanceUnit: .nauticalMiles)
                .hasSuffix("And 2 more."))
        let longest = PersonalRecordAlert(kinds: [.longestTime], values: [.longestTime: 3_900])
        #expect(
            SpokenCue.personalRecord(longest, sport: .sailing, speedUnit: .knots, distanceUnit: .nauticalMiles)
                == "New personal best. Longest session, 1 hour 5 minutes.")
        #expect(
            SpokenCue.text(
                for: .personalRecord(one), sport: .kayak, values: SpokenCueValues(distance: 0),
                speedUnit: .kilometresPerHour, distanceUnit: .metric)
                == "New personal best. 500 meters in 2 minutes 5 seconds.")
    }

    @Test func clockWords() {
        #expect(SpokenCue.clock(58) == "58 seconds")
        #expect(SpokenCue.clock(60) == "1 minute")
        #expect(SpokenCue.clock(121) == "2 minutes 1 second")
        #expect(SpokenCue.clock(3_600) == "1 hour")
        #expect(SpokenCue.clock(3_725) == "1 hour 2 minutes 5 seconds")
        #expect(SpokenCue.clock(.nan) == "0 seconds")
    }

    @Test func theRecordCueSpeaksWhenAnyCueIsOnAndRespectsTheGate() {
        let alert = PersonalRecordAlert(kinds: [.longestTime], values: [.longestTime: 100])
        var off = SpokenCueGate(settings: .off)
        let silent = off.shouldSpeak(.personalRecord(alert), at: 0)
        #expect(!silent)
        var on = SpokenCueGate(settings: SpokenCueSettings(onLap: true))
        let first = on.shouldSpeak(.personalRecord(alert), at: 0, paused: true)
        #expect(first)
        // Within the gap of another cue: dropped.
        let soon = on.shouldSpeak(.personalRecord(alert), at: 5)
        #expect(!soon)
        let blocked = on.shouldSpeak(.personalRecord(alert), at: 20, blockers: SpokenCueBlockers(manOverboard: true))
        #expect(!blocked)
    }
}

extension LiveMetrics {
    /// A blank snapshot for tests.
    static var empty: LiveMetrics {
        SessionEngine(sport: .kayak).snapshot
    }
}
