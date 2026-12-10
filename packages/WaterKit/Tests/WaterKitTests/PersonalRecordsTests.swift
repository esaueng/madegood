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
        best500: Double? = nil, max2s: Double? = nil, max10s: Double? = nil, finished: Bool = false
    ) -> LiveMetrics {
        var metrics = LiveMetrics.empty
        metrics.elapsed = elapsed
        metrics.movingTime = movingTime
        metrics.distance = distance
        // Settled as it stands: nothing left to roll back.
        metrics.settled = SettledTotals(through: elapsed, movingTime: movingTime, distance: distance)
        // As the engine reports a fix at `elapsed`: the step to it, and bests ending there.
        metrics.credited = [MovementCredit(from: elapsed, t: elapsed, movingTime: movingTime, distance: distance)]
        metrics.latestFixTime = elapsed
        metrics.maxSpeed10s = max10s
        metrics.maxSpeed2s = max2s
        metrics.speed = speed
        metrics.isFinished = finished
        if let best500 {
            metrics.paddlingBests = PaddlingDistanceBests(
                best500m: PaddlingDistanceBest(distance: 500, time: best500, range: max(0, elapsed - best500)...elapsed))
        }
        metrics.settled?.paddlingBests = metrics.paddlingBests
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

    /// Positions that agree with each fix's speed over the second after it, heading east.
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

    @Test func aTowRolledBackLaterNeverSetsARecord() throws {
        // Review of #304: paddle 496 m at 2 m/s, stop for 3 s, then a tow sets off, slower
        // than a paddler's top speed for its first fixes. The live 500 m crosses a 260 s record
        // at 6 m/s; the vehicle is confirmed 10 s into the fast fixes and the session rolls back
        // to the stop, so the session keeps 496 m and no 500 m at all.
        let fixes = route(0...300) { t in
            switch t {
            case ..<248: 2
            case ..<251: 0
            case ..<252: 3
            case ..<254: 6
            default: 12
            }
        }
        var engine = SessionEngine(sport: .kayak)
        var watch = PersonalRecordWatch(sport: .kayak, records: [.paddle500m: 260])
        var liveCrossed = false
        for fix in fixes {
            engine.ingest(.gps(fix))
            let snapshot = engine.snapshot
            if let best = snapshot.paddlingBests?.best500m, best.time < 260, (snapshot.speed ?? 0) <= 8 {
                liveCrossed = true
            }
            let alert = watch.update(snapshot)
            #expect(alert == nil, "announced at \(fix.t) s")
        }
        // The old check (live value, held only above 8 m/s) would have announced it.
        #expect(liveCrossed)
        #expect(!engine.transportIntervals.isEmpty)
        #expect(engine.snapshot.paddlingBests?.best500m == nil)
    }

    @Test func aRealRecordIsAnnouncedOnceSettled() throws {
        // 2.5 m/s: 500 m in 200 s, set at 200 s. A vehicle leg can still date back 75 s, so the
        // alert comes once that is past, with the time the session keeps.
        var engine = SessionEngine(sport: .kayak)
        var watch = PersonalRecordWatch(sport: .kayak, records: [.paddle500m: 260])
        var announced: (t: Double, alert: PersonalRecordAlert)?
        for fix in route(0...400, speed: { _ in 2.5 }) {
            engine.ingest(.gps(fix))
            if let alert = watch.update(engine.snapshot), announced == nil { announced = (fix.t, alert) }
        }
        let (t, alert) = try #require(announced)
        #expect(t >= 270 && t <= 280)
        #expect(alert.kinds == [.paddle500m])
        #expect(abs((alert.values[.paddle500m] ?? 0) - 200) < 1e-6)
    }

    @Test func aPauseDatedBackNeverSetsTheLongestSession() throws {
        // Sailing with auto-pause: 100 s under way, then drifting. Moving time runs on while
        // the pause is unconfirmed (to 109 s), then the pause dates back to 100 s: a 100 s
        // record was never beaten. It is once sailing again.
        var profile = SportProfile.standard(for: .sailing)
        profile.autoPause.enabled = true
        var engine = SessionEngine(profile: profile)
        var watch = PersonalRecordWatch(sport: .sailing, records: [.longestTime: 100])
        var liveBeat = false
        var announcedAt: Double?
        for fix in route(0...200, speed: { t in t < 100 || t >= 140 ? 2 : 0.1 }) {
            engine.ingest(.gps(fix))
            let snapshot = engine.snapshot
            if snapshot.movingTime > 100, fix.t < 140 { liveBeat = true }
            if watch.update(snapshot) != nil, announcedAt == nil { announcedAt = fix.t }
        }
        #expect(liveBeat)
        let t = try #require(announcedAt)
        #expect(t > 140)
    }

    @Test func aRecordBeatenUnderASafetyAlertIsDroppedNotPlayedLater() throws {
        // Review of #304: one record at 100 s; a second falls at 110 s under a man-overboard
        // mark, which clears at 125 s. Within the gap, it must still be dropped, not played at
        // 130 s.
        var watch = PersonalRecordWatch(sport: .windsurfing, records: [.speed2s: 10, .speed10s: 9])
        let first = watch.update(metrics(elapsed: 100, max2s: 11), suppressed: { false })
        #expect(try #require(first).kinds == [.speed2s])
        var asked = false
        let underMOB = watch.update(metrics(elapsed: 110, max2s: 11, max10s: 9.5)) {
            asked = true
            return true
        }
        #expect(underMOB == nil)
        #expect(asked, "safety is checked before the gap")
        for t in stride(from: 125.0, through: 200, by: 5) {
            let later = watch.update(metrics(elapsed: t, max2s: 11, max10s: 9.6), suppressed: { false })
            #expect(later == nil, "played at \(t) s")
        }
        // Played only the first; the second was dropped.
        #expect(watch.announced == [.speed2s])
    }

    /// Runs a kayak session at `speed` against `records`, with `suppressed` at each fix's
    /// time, and returns the alerts by time.
    private func kayakSession(
        _ seconds: ClosedRange<Int>, records: [PersonalRecordKind: Double], speed: (Double) -> Double,
        suppressed: (Double) -> Bool = { _ in false }
    ) -> (alerts: [(t: Double, alert: PersonalRecordAlert)], firstProvisional: Double?, engine: SessionEngine) {
        var engine = SessionEngine(sport: .kayak)
        var watch = PersonalRecordWatch(sport: .kayak, records: records)
        var alerts: [(Double, PersonalRecordAlert)] = []
        var firstProvisional: Double?
        for fix in route(seconds, speed: speed) {
            engine.ingest(.gps(fix))
            let snapshot = engine.snapshot
            if firstProvisional == nil, let record = records[.paddle500m],
                let best = snapshot.paddlingBests?.best500m, best.time < record
            {
                firstProvisional = fix.t
            }
            if let alert = watch.update(snapshot, suppressed: { suppressed(fix.t) }) { alerts.append((fix.t, alert)) }
        }
        return (alerts, firstProvisional, engine)
    }

    @Test func aRecordCrossedUnderASafetyAlertIsDroppedEvenOnceItSettles() throws {
        // Review of #304 at 383dc7f: a 200 s record, man overboard from 195 s to 215 s. The
        // 500 m crosses the record under the mark, but the safety check only saw settled
        // values, so the record was announced at 276 s once the crossing settled.
        let speed: (Double) -> Double = { _ in 2.505 }
        let run = kayakSession(0...400, records: [.paddle500m: 200], speed: speed) { t in t >= 195 && t < 215 }
        let crossed = try #require(run.firstProvisional)
        #expect(crossed >= 195 && crossed < 215, "crossed at \(crossed) s")
        #expect(run.alerts.isEmpty, "announced at \(run.alerts.map(\.t)) s")
        // Without the mark, the same session announces it once settled.
        let clear = kayakSession(0...400, records: [.paddle500m: 200], speed: speed)
        #expect(clear.alerts.map(\.alert.kinds) == [[.paddle500m]])
    }

    @Test func aRecordCrossedJustAfterASafetyAlertIsDroppedToo() throws {
        // The mark clears at 190 s; the record falls within the gap after it.
        let run = kayakSession(0...400, records: [.paddle500m: 200], speed: { _ in 2.505 }) { t in
            t >= 170 && t < 190
        }
        let crossed = try #require(run.firstProvisional)
        #expect(crossed >= 190 && crossed < 190 + PersonalRecordWatch.minimumGap)
        #expect(run.alerts.isEmpty, "announced at \(run.alerts.map(\.t)) s")
    }

    @Test func aSettledRecordIsAnnouncedWhileAFasterSpanIsStillSettling() throws {
        // Review of #304 at 383dc7f: a 200 s record, the pace rising from 2.5 m/s by 0.002 m/s
        // a second. A sub-200 s 500 m settles by about 275 s, but each new fix brings a faster
        // span that has not, and the alert only saw that one, so it never played before the
        // stop at 401 s.
        let run = kayakSession(0...401, records: [.paddle500m: 200], speed: { t in 2.5 + 0.002 * t })
        let (t, alert) = try #require(run.alerts.first)
        #expect(run.alerts.count == 1)
        #expect(alert.kinds == [.paddle500m])
        #expect(t <= 300, "announced at \(t) s")
        let value = try #require(alert.values[.paddle500m])
        #expect(value < 200)
        // The value announced is one the session keeps: never faster than its final best.
        let final = try #require(run.engine.snapshot.paddlingBests?.best500m?.time)
        #expect(value >= final)
    }

    @Test(arguments: [0.0005, 0.001, 0.002, 0.004])
    func underAnAcceleratingPaceASettledRecordIsAlwaysAnnounced(acceleration: Double) throws {
        // Property: whatever the provisional best shows, the first fix at which a settled
        // 500 m beats the record announces it (only one kind, so no gap to wait for).
        for record in [150.0, 170, 185, 200, 215] {
            var engine = SessionEngine(sport: .kayak)
            var watch = PersonalRecordWatch(sport: .kayak, records: [.paddle500m: record])
            var announcedAt: Double?
            var settledAt: Double?
            for fix in route(0...600, speed: { t in 2.4 + acceleration * t }) {
                engine.ingest(.gps(fix))
                let snapshot = engine.snapshot
                if settledAt == nil, let best = snapshot.settled?.paddlingBests?.best500m, best.time < record {
                    settledAt = fix.t
                }
                if watch.update(snapshot) != nil, announcedAt == nil { announcedAt = fix.t }
            }
            #expect(announcedAt == settledAt, "record \(record) s at \(acceleration) m/s²")
            if record >= 200 { #expect(settledAt != nil, "record \(record) s at \(acceleration) m/s²") }
        }
    }

    /// An independent oracle for the session as it ends (review of #304 at 87f17f5): moving
    /// time, distance and the fastest 500 m from the fixes, with its own code. It takes from
    /// the engine only what time the session kept (its pause and resume events and its
    /// vehicle legs: the engine's decisions, not its sums) and from WaterKit only
    /// `Geo.distance` between two fixes. Each step counts its chord, spread evenly over the
    /// part of it that was kept. A 500 m span stays within one unbroken run of kept time (as
    /// docs/metrics.md defines the fastest distances: never across a pause or a leg).
    private struct Oracle {
        /// The kept session's corners, by data time: moving time and distance so far, and
        /// the first corner of the unbroken run each is in.
        var corners: [(t: Double, m: Double, d: Double, run: Int)] = [(0, 0, 0, 0)]

        init(_ run: Run) {
            // Time not kept: from each pause to the resume after it, and every vehicle leg.
            var removed: [Range<Double>] = run.engine.transportIntervals.map { $0.lowerBound..<$0.upperBound }
            var pausedAt: Double?
            for event in run.engine.generatedEvents.sorted(by: { $0.t < $1.t }) {
                if event.type == .pause, pausedAt == nil { pausedAt = event.t }
                if event.type == .resume, let since = pausedAt {
                    removed.append(since..<event.t)
                    pausedAt = nil
                }
            }
            if let pausedAt { removed.append(pausedAt..<Double.infinity) }
            removed.sort { $0.lowerBound < $1.lowerBound }
            for (a, b) in zip(run.fixes, run.fixes.dropFirst()) where b.t > a.t {
                let chord = Geo.distance(lat1: a.latitude, lon1: a.longitude, lat2: b.latitude, lon2: b.longitude)
                // The step less the time not kept, in order.
                var pieces: [ClosedRange<Double>] = [a.t...b.t]
                for cut in removed where cut.lowerBound < b.t && cut.upperBound > a.t {
                    pieces = pieces.flatMap { piece -> [ClosedRange<Double>] in
                        var kept: [ClosedRange<Double>] = []
                        if cut.lowerBound > piece.lowerBound {
                            kept.append(piece.lowerBound...min(piece.upperBound, cut.lowerBound))
                        }
                        if cut.upperBound < piece.upperBound {
                            kept.append(max(piece.lowerBound, cut.upperBound)...piece.upperBound)
                        }
                        return kept
                    }
                }
                for piece in pieces where piece.upperBound > piece.lowerBound {
                    let last = corners[corners.count - 1]
                    let length = piece.upperBound - piece.lowerBound
                    var run = last.run
                    if piece.lowerBound > last.t {
                        // Time left out since: a new run.
                        run = corners.count
                        corners.append((piece.lowerBound, last.m, last.d, run))
                    }
                    corners.append((piece.upperBound, last.m + length, last.d + chord * length / (b.t - a.t), run))
                }
            }
        }

        var movingTime: Double { corners[corners.count - 1].m }
        var distance: Double { corners[corners.count - 1].d }

        /// The first corner at or after data time `t`.
        func next(_ t: Double) -> Int {
            var low = 0
            var high = corners.count
            while low < high {
                let middle = (low + high) / 2
                if corners[middle].t < t { low = middle + 1 } else { high = middle }
            }
            return low
        }

        /// Moving time and distance at data time `t`.
        func at(_ t: Double) -> (m: Double, d: Double) {
            let next = next(t)
            guard next < corners.count else { return (movingTime, distance) }
            guard next > 0 else { return (0, 0) }
            let (a, b) = (corners[next - 1], corners[next])
            let f = b.t > a.t ? (t - a.t) / (b.t - a.t) : 1
            return (a.m + f * (b.m - a.m), a.d + f * (b.d - a.d))
        }

        /// The most moving time, within the run starting at corner `run`, at which the
        /// distance was still at most `d`; nil if the run started past it.
        func latestMovingTime(atDistance d: Double, inRunFrom run: Int) -> Double? {
            guard corners[run].d <= d else { return nil }
            var low = run
            var high = corners.count
            while low < high {
                let middle = (low + high) / 2
                if corners[middle].d <= d { low = middle + 1 } else { high = middle }
            }
            let index = low - 1
            guard index + 1 < corners.count, corners[index + 1].d > d else { return corners[index].m }
            let (a, b) = (corners[index], corners[index + 1])
            return a.m + (d - a.d) / (b.d - a.d) * (b.m - a.m)
        }

        /// The fastest 500 m ending at data time `t` within its run, s; nil without one.
        func fastest500(endingAt t: Double) -> Double? {
            let end = at(t)
            let index = next(t)
            let run = index < corners.count && corners[index].t == t ? corners[index].run : corners[max(0, index - 1)].run
            guard let start = latestMovingTime(atDistance: end.d - 500, inRunFrom: run) else { return nil }
            return end.m - start
        }

        /// The data times between which the fastest 500 m ending there changes linearly:
        /// every corner, and every time the distance is 500 m past one.
        var spanBreaks: [Double] {
            var times = corners.map(\.t)
            var index = 1
            for corner in corners {
                let target = corner.d + 500
                while index < corners.count, corners[index].d < target { index += 1 }
                guard index < corners.count else { break }
                let (a, b) = (corners[index - 1], corners[index])
                if b.d > a.d { times.append(a.t + (target - a.d) / (b.d - a.d) * (b.t - a.t)) }
            }
            return Array(Set(times)).sorted()
        }

        /// The fastest 500 m of the session, s.
        var best500: Double? { spanBreaks.compactMap { fastest500(endingAt: $0) }.min() }

        /// The first data time at which the session beat `record` (with the records'
        /// tolerance): moving time and distance as they accrue; the first 500 m span, at its
        /// end, to take less than the record, whichever span that is.
        func crossing(of kind: PersonalRecordKind, record: Double) -> Double? {
            let margin = 1e-9 * max(1, abs(record))
            switch kind {
            case .longestTime, .longestDistance:
                let target = record + margin
                for (a, b) in zip(corners, corners.dropFirst()) {
                    let (from, to) = kind == .longestTime ? (a.m, b.m) : (a.d, b.d)
                    if to > target { return a.t + (target - from) / (to - from) * (b.t - a.t) }
                }
                return nil
            case .paddle500m:
                let target = record - margin
                let breaks = spanBreaks
                for (u, w) in zip(breaks, breaks.dropFirst()) {
                    guard let start = fastest500(endingAt: u) else { continue }
                    if start < target { return u }
                    // Linear in between: from the start and the middle.
                    let middle = (u + w) / 2
                    guard let mid = fastest500(endingAt: middle), mid < start else { continue }
                    let crossing = u + (start - target) / (start - mid) * (middle - u)
                    if crossing < w { return crossing }
                }
                return breaks.last.flatMap { fastest500(endingAt: $0) }.map { $0 < target } == true ? breaks.last : nil
            default: return nil
            }
        }
    }

    /// Live record values at each fix, the alerts by recorder clock, the safety state the
    /// watch was told at each update, and the engine and watch at the end.
    private struct Run {
        var live: [(t: Double, values: [PersonalRecordKind: Double])] = []
        var alerts: [(t: Double, alert: PersonalRecordAlert)] = []
        var updates: [(clock: Double, suppressed: Bool)] = []
        var engine: SessionEngine
        var watch: PersonalRecordWatch

        var announced: Set<PersonalRecordKind> { Set(alerts.flatMap(\.alert.kinds)) }

        /// The fixes ingested, for the oracle.
        var fixes: [GPSFix] = []
        /// Where the watch placed each announced kind's crossing when it announced it.
        var placedWhenAnnounced: [PersonalRecordKind: PersonalRecordWatch.Improvement] = [:]

        /// The first data time at which the session as it ends beat `record`, from the
        /// independent oracle.
        func crossing(of kind: PersonalRecordKind, record: Double) -> Double? {
            Oracle(self).crossing(of: kind, record: record)
        }

        /// The safety windows as the watch saw them, on the recorder clock: from the first
        /// update told something more important owned attention to `minimumGap` after the
        /// first update told it no longer did.
        var quietWindows: [Range<Double>] {
            var windows: [Range<Double>] = []
            var start: Double?
            for update in updates {
                if update.suppressed, start == nil { start = update.clock }
                if !update.suppressed, let since = start {
                    windows.append(since..<(update.clock + PersonalRecordWatch.minimumGap))
                    start = nil
                }
            }
            if let start { windows.append(start..<Double.infinity) }
            return windows
        }

        func isQuiet(_ time: Double) -> Bool { quietWindows.contains { $0.contains(time) } }
    }

    private func kayak(
        _ fixes: [GPSFix], records: [PersonalRecordKind: Double], suppressed: (Double) -> Bool = { _ in false }
    ) -> Run {
        kayak(fixes, recordsAt: { _ in records }, suppressed: suppressed)
    }

    /// As the app does: the records as they are at each fix (`recordsAt`), then the update.
    /// Each fix arrives `delay` after its own time (the recorder clock, which `suppressed`
    /// and the alerts go by, has moved on), and `blank` hides the live values of a snapshot
    /// (its settled ones stay). The user closes a lap at each of `laps`, between fixes.
    private func kayak(
        _ fixes: [GPSFix], recordsAt: (Double) -> [PersonalRecordKind: Double],
        delay: (Double) -> Double = { _ in 0 }, blank: (Double) -> Bool = { _ in false }, laps: [Double] = [],
        suppressed: (Double) -> Bool = { _ in false }
    ) -> Run {
        var run = Run(
            engine: SessionEngine(sport: .kayak),
            watch: PersonalRecordWatch(sport: .kayak, records: recordsAt(fixes.first?.t ?? 0)))
        var clock = 0.0
        var laps = laps.sorted()[...]
        for fix in fixes {
            clock = max(clock, fix.t + delay(fix.t))
            run.engine.advance(to: clock)
            while let lap = laps.first, lap < fix.t {
                run.engine.ingest(.event(SessionEvent(t: lap, type: .lap)))
                laps.removeFirst()
            }
            run.engine.ingest(.gps(fix))
            run.fixes.append(fix)
            var snapshot = run.engine.snapshot
            run.live.append((fix.t, PersonalRecordSession.values(sport: .kayak, metrics: snapshot)))
            if blank(fix.t) {
                snapshot.movingTime = 0
                snapshot.distance = 0
                snapshot.paddlingBests = nil
                snapshot.credited = []
                snapshot.rolledBackTo = nil
            }
            run.watch.replaceRecords(recordsAt(fix.t))
            let quiet = suppressed(clock)
            run.updates.append((clock, quiet))
            if let alert = run.watch.update(snapshot, suppressed: { quiet }) {
                run.alerts.append((clock, alert))
                for kind in alert.kinds {
                    run.placedWhenAnnounced[kind] = recordsAt(fix.t)[kind].flatMap { run.watch.crossing(of: kind, record: $0) }
                }
            }
        }
        return run
    }

    /// Paddling at 2 m/s, a 3 s stop at 200 s, then a tow: 6 m/s for 30 s (a paddler could
    /// not hold it, but it is under 8 m/s) and 12 m/s for 12 s, a 5 s stop, then paddling at
    /// 2.6 m/s.
    private func towThenPaddle(until end: Int) -> [GPSFix] {
        route(0...end) { t in
            switch t {
            case ..<200: 2
            case ..<203: 0
            case ..<233: 6
            case ..<245: 12
            case ..<250: 0
            default: 2.6
            }
        }
    }

    @Test func aCrossingARollbackTookBackDoesNotDropALaterOne() throws {
        // Review of #304 at a357bbd: a tow crosses the 500 m, longest and farthest records
        // under a man-overboard mark; the vehicle leg is rolled back, taking all three back
        // below them. Paddling later sets all three for real, well after the mark: each is
        // announced once settled. The old watch dropped all three for the session.
        let records: [PersonalRecordKind: Double] = [.paddle500m: 205, .longestTime: 225, .longestDistance: 500]
        let mob: (Double) -> Bool = { t in t >= 205 && t < 240 }
        let run = kayak(towThenPaddle(until: 900), records: records, suppressed: mob)
        #expect(!run.engine.transportIntervals.isEmpty)
        for (kind, record) in records {
            // Crossed under the mark, then taken back.
            let underMOB = run.live.contains { mob($0.t) && $0.values[kind].map { kind.isBetter($0, than: record) } == true }
            #expect(underMOB, "\(kind)")
            let crossed = try #require(run.crossing(of: kind, record: record), "\(kind)")
            #expect(crossed >= 240 + PersonalRecordWatch.minimumGap, "\(kind) crossed again at \(crossed) s")
        }
        #expect(run.announced == Set(records.keys), "announced \(run.alerts.map { ($0.t, $0.alert.kinds) })")
    }

    @Test func aRecordCrossedBeforeASafetyAlertIsAnnouncedAfterIt() throws {
        // Review of #304 at a357bbd: at 2.505 m/s the session crosses all three records at
        // 200 s; man overboard runs from 201 s to 215 s. They were crossed before it, so they
        // are announced once settled (275 s), not dropped.
        let records: [PersonalRecordKind: Double] = [.paddle500m: 200, .longestTime: 199, .longestDistance: 500]
        let run = kayak(route(0...400) { _ in 2.505 }, records: records) { t in t >= 201 && t < 215 }
        for (kind, record) in records {
            // The 500 m's span ends between the fixes, within the step to 200 s.
            let crossing = try #require(run.crossing(of: kind, record: record), "\(kind)")
            #expect(crossing > 199 && crossing <= 200, "\(kind)")
        }
        let (t, alert) = try #require(run.alerts.first)
        #expect(run.alerts.count == 1)
        #expect(Set(alert.kinds) == Set(records.keys))
        #expect(t >= 215 + PersonalRecordWatch.minimumGap && t <= 280, "announced at \(t) s")
    }

    @Test(arguments: [29.9, 30.1])
    func theGapAfterASafetyAlertRunsFromWhenItCleared(after: Double) throws {
        // Review of #304 at a357bbd: man overboard is still active at 189 s and cleared at
        // 190 s. A record crossed 29 s after it cleared was announced, the gap measured from
        // the last update under the mark (189 s). Under 30 s after 190 s it drops; past it,
        // it is announced.
        var watch = PersonalRecordWatch(sport: .motorboating, records: [.longestTime: 200])
        #expect(watch.update(metrics(elapsed: 100, movingTime: 100)) == nil)
        #expect(watch.update(metrics(elapsed: 189, movingTime: 189), suppressed: { true }) == nil)
        #expect(watch.update(metrics(elapsed: 190, movingTime: 190)) == nil)
        let crossed = 190 + after
        let result = watch.update(metrics(elapsed: crossed, movingTime: 201))
        if after < PersonalRecordWatch.minimumGap {
            #expect(result == nil)
            for t in stride(from: crossed + 1, through: 400, by: 1) {
                #expect(watch.update(metrics(elapsed: t, movingTime: t + 11)) == nil, "announced at \(t) s")
            }
        } else {
            #expect(try #require(result).kinds == [.longestTime])
        }
    }

    /// Moving time equal to the session time, settled `lag` seconds behind (as a kayak's
    /// vehicle leg window holds it).
    private func moving(_ t: Double, lag: Double = 75) -> LiveMetrics {
        var metrics = metrics(elapsed: t, movingTime: t)
        metrics.settled = SettledTotals(through: max(0, t - lag), movingTime: max(0, t - lag), distance: 0)
        return metrics
    }

    @Test func aReplacedRecordCrossedUnderASafetyAlertIsDropped() {
        // Review of #304 at af0f783: a 135 s moving-time record, crossed at 136 s; man
        // overboard from 150 s to 170 s; at 210 s the iPhone sends 160 s, which the session
        // crossed at 161 s, under the mark. The unknown crossing was bounded by the old one
        // (136 s), so it was announced at 236 s.
        var watch = PersonalRecordWatch(sport: .kayak, records: [.longestTime: 135])
        for second in 0...400 {
            let t = Double(second)
            if t >= 210 { watch.replaceRecords([.longestTime: 160]) }
            let alert = watch.update(moving(t)) { t >= 150 && t < 170 }
            #expect(alert == nil, "announced at \(t) s")
        }
        #expect(watch.crossing(of: .longestTime, record: 160)?.t == 161)
        // Clear of the mark, the same replacement is announced once settled.
        var clear = PersonalRecordWatch(sport: .kayak, records: [.longestTime: 135])
        var announced: [Double] = []
        for second in 0...400 {
            let t = Double(second)
            if t >= 210 { clear.replaceRecords([.longestTime: 160]) }
            if clear.update(moving(t), suppressed: { t >= 100 && t < 120 }) != nil { announced.append(t) }
        }
        #expect(announced == [236])
    }

    @Test func safetyIsTrackedBeforeAnyRecordArrives() {
        // Review of #304 at af0f783: no records at the start (an empty store); man overboard
        // from 150 s to 170 s; the first record, 160 s, arrives at 210 s. The session crossed
        // it at 161 s, under the mark, but safety was not tracked without records, so it was
        // announced at 236 s.
        var watch = PersonalRecordWatch(sport: .kayak, records: [:])
        for second in 0...400 {
            let t = Double(second)
            if t >= 210 { watch.replaceRecords([.longestTime: 160]) }
            let alert = watch.update(moving(t)) { t >= 150 && t < 170 }
            #expect(alert == nil, "announced at \(t) s")
        }
    }

    @Test func sixHoursOfHistoryStayCheap() {
        // Every fix improves moving time and distance, so their histories grow all session:
        // 6 h at 1 Hz must stay a small fraction of a second of work, with no copies.
        var watch = PersonalRecordWatch(sport: .kayak, records: [.longestTime: 100_000, .longestDistance: 1e9])
        let clock = ContinuousClock()
        let elapsed = clock.measure {
            for second in 0...21_600 {
                let t = Double(second)
                _ = watch.update(metrics(elapsed: t, movingTime: t, distance: 2 * t))
            }
        }
        #expect(elapsed < .seconds(2), "\(elapsed)")
        #expect(watch.crossing(of: .longestTime, record: 20_000)?.t == 20_001)
    }

    @Test func aPartialRollbackKeepsTheCrossingWhereItWas() {
        // Review of #304 at 533487f: a 205.25 s moving-time record, crossed at 206 s under man
        // overboard (200 s to 210 s). At 243 s a rollback takes moving time back to 205.5 s,
        // which still beats the record. The history dropped the 206 s improvement, so the
        // crossing moved to 243 s, clear of the mark, and the record was announced at 318 s.
        // The rollback only lowers it: the crossing stays at 206 s and the record is dropped.
        func live(_ t: Double) -> Double { t < 243 ? t : 205.5 + (t - 243) }
        var watch = PersonalRecordWatch(sport: .kayak, records: [.longestTime: 205.25])
        for second in 0...600 {
            let t = Double(second)
            var snapshot = metrics(elapsed: t, movingTime: live(t))
            snapshot.settled = SettledTotals(through: max(0, t - 75), movingTime: max(0, live(t) - 75), distance: 0)
            #expect(watch.update(snapshot) { t >= 200 && t < 210 } == nil, "announced at \(t) s")
            if t >= 206 { #expect(watch.crossing(of: .longestTime, record: 205.25)?.t == 206, "at \(t) s") }
        }
        // A rollback below the record takes the crossing back; the next one counts.
        #expect(watch.crossing(of: .longestTime, record: 205.6)?.t == 244)
    }

    @Test(arguments: [(50.0, false), (110.0, true)])
    func aValueWithinTheToleranceDoesNotHideACrossing(mob: Double, dropped: Bool) {
        // Review of #304 at 533487f: against a 10 m/s record, 10.000000009 m/s at 100 s is a
        // tie (within the tolerance) and 10.000000011 m/s at 110 s beats it. The history
        // skipped the second, as no better than the first by the tolerance; with no crossing,
        // the watch took "now", so a record crossed under man overboard was announced after
        // it. Under a mark from 110 s to 115 s it is dropped; one from 50 s to 55 s is clear.
        var watch = PersonalRecordWatch(sport: .windsurfing, records: [.speed2s: 10])
        var announced: [Double] = []
        for second in 0...300 {
            let t = Double(second)
            let max2s = t < 100 ? 9.0 : t < 110 ? 10.000000009 : 10.000000011
            if watch.update(metrics(elapsed: t, max2s: max2s), suppressed: { t >= mob && t < mob + 5 }) != nil {
                announced.append(t)
            }
        }
        #expect(watch.crossing(of: .speed2s, record: 10)?.t == 110)
        #expect(announced == (dropped ? [] : [110]))
    }

    @Test func aRecordWhoseCrossingCannotBePlacedIsNeverAnnounced() {
        // Review of #304 at 533487f: a settled value beat the record with no live value in the
        // history (here, the live moving time is missing); the watch placed the crossing at
        // "now" and announced it. It cannot place it, so it drops it.
        var watch = PersonalRecordWatch(sport: .motorboating, records: [.longestTime: 100])
        for second in 0...200 {
            let t = Double(second)
            var snapshot = metrics(elapsed: t, movingTime: 0)
            snapshot.settled = SettledTotals(through: t, movingTime: t, distance: 0)
            #expect(watch.update(snapshot) == nil, "announced at \(t) s")
        }
        #expect(watch.crossing(of: .longestTime, record: 100)?.t == nil)
    }

    @Test func theCrossingIsTheFirstFixWhoseCorrectedValueBeatsTheRecord() {
        // Property (review of #304 at 533487f): values that rise and stall, with random
        // rollbacks, some partial (still above some records) and some full. Each fix's
        // corrected value is its own lowered by every later rollback (the lowest value from
        // it on). At every fix, the watch's crossing of any record is the first fix whose
        // corrected value beats it, records straddling the tolerance included.
        var random = Seeded(state: 0x5EED_0533)
        var rollbacks = (partial: 0, toAnEarlierValue: 0)
        var crossings = (found: 0, none: 0)
        for scenario in 0..<200 {
            // Higher is better for moving time; lower for the 500 m.
            let kind: PersonalRecordKind = scenario.isMultiple(of: 2) ? .longestTime : .paddle500m
            var watch = PersonalRecordWatch(sport: .kayak, records: [:])
            var timeline: [Double] = []
            // In the better direction: moving time itself, or the 500 m as 1000 minus it.
            var score = Double.random(in: 1...50, using: &random)
            for step in 0..<Int.random(in: 20...160, using: &random) {
                let t = Double(step)
                switch Double.random(in: 0..<1, using: &random) {
                case ..<0.08 where timeline.count > 2:
                    // Back to an earlier value, or between two.
                    let earlier = timeline[Int.random(in: 0..<timeline.count, using: &random)]
                    let ceiling = kind == .longestTime ? earlier : 1_000 - earlier
                    score = Bool.random(using: &random) ? ceiling : Double.random(in: 1...ceiling, using: &random)
                case ..<0.25: break
                case ..<0.3: score = score.nextUp
                default: score += Double.random(in: 0.01...3, using: &random)
                }
                let value = kind == .longestTime ? score : 1_000 - score
                timeline.append(value)
                if kind == .longestTime {
                    _ = watch.update(metrics(elapsed: t, movingTime: value))
                } else {
                    _ = watch.update(metrics(elapsed: t, movingTime: 0, best500: value))
                }
                // The corrected timeline: each fix lowered by every later value.
                var corrected = timeline
                for index in corrected.indices.reversed().dropFirst() {
                    if kind.improves(corrected[index], on: corrected[index + 1]) { corrected[index] = corrected[index + 1] }
                }
                // Records at, just past and between the values, and straddling the tolerance.
                var records: [Double] = []
                for _ in 0..<6 {
                    let base = timeline[Int.random(in: 0..<timeline.count, using: &random)]
                    let nudge = [0, 9e-10, -9e-10, 1.1e-9, -1.1e-9, 0.5, -0.5].randomElement(using: &random)!
                    records.append(base * (1 + nudge))
                }
                for record in records {
                    let expected = corrected.firstIndex { kind.isBetter($0, than: record) }.map(Double.init)
                    if expected == nil { crossings.none += 1 } else { crossings.found += 1 }
                    #expect(
                        watch.crossing(of: kind, record: record)?.t == expected,
                        "\(kind) \(record) at \(t) s: timeline \(timeline)")
                }
                // A rollback: to an earlier value, or between earlier ones.
                if timeline.count > 1, let last = timeline.last, kind.improves(timeline[timeline.count - 2], on: last) {
                    if timeline.dropLast().contains(last) { rollbacks.toAnEarlierValue += 1 } else { rollbacks.partial += 1 }
                }
            }
        }
        #expect(rollbacks.partial >= 100 && rollbacks.toAnEarlierValue >= 50, "\(rollbacks)")
        #expect(crossings.found >= 1_000 && crossings.none >= 1_000, "\(crossings)")
    }

    /// A sailing session at 3 m/s, its fixes arriving `delay` after their own time, against a
    /// moving-time record, under man overboard from 200 s to 210 s on the recorder clock.
    /// Returns when it was announced, by the recorder clock.
    private func sailing(
        _ fixes: [GPSFix], record: Double, autoPause: Bool = false, delay: Double = 0,
        suppressed: (Double) -> Bool
    ) -> (announced: [Double], engine: SessionEngine) {
        var profile = SportProfile.standard(for: .sailing)
        profile.autoPause.enabled = autoPause
        var engine = SessionEngine(profile: profile)
        var watch = PersonalRecordWatch(sport: .sailing, records: [.longestTime: record])
        var announced: [Double] = []
        for fix in fixes {
            let clock = fix.t + delay
            engine.advance(to: clock)
            engine.ingest(.gps(fix))
            if watch.update(engine.snapshot, suppressed: { suppressed(clock) }) != nil { announced.append(clock) }
        }
        return (announced, engine)
    }

    @Test(arguments: [(238.5, 1.0, [Double]()), (238.5, 0, []), (240.5, 1, [242])])
    func aFixArrivingLateIsPlacedAtItsOwnTime(record: Double, delay: Double, announced: [Double]) {
        // Review of #304 at d61bb59: man overboard from 200 s to 210 s, so the window ends at
        // 240 s. The fix stamped 239 s, which beats a 238.5 s moving-time record, arrives when
        // the recorder clock reads 240 s: the crossing was stamped 240 s and announced at once.
        // It is placed at 239 s, under the window, and dropped, as it is when the fix is on
        // time. A 240.5 s record, crossed by the fix stamped 241 s, is clear of it: announced
        // when that fix arrives, at 242 s.
        let fixes = route(0...400) { _ in 3 }
        let run = sailing(fixes, record: record, delay: delay) { t in t >= 200 && t < 210 }
        #expect(run.announced == announced)
    }

    @Test func aResumeDatedBackPlacesTheCrossingAtTheStepsItCredits() {
        // Review of #304 at d61bb59: a sailing session with auto-pause stops at 100 s of moving
        // time and sets off again at 236 s; the resume is confirmed at 238 s and dated back to
        // 235 s, crediting the steps to 236 s, 237 s and 238 s. The step to 236 s beats a
        // 100.5 s record, under a window ending at 237 s (man overboard cleared at 207 s). The
        // crossing was stamped 238 s, when the watch saw it, and announced. It is dropped.
        let fixes = route(0...400) { t in t < 100 || t >= 236 ? 3 : 0 }
        let run = sailing(fixes, record: 100.5, autoPause: true) { t in t >= 190 && t < 207 }
        let resume = run.engine.generatedEvents.first { $0.type == .resume }
        #expect(resume?.t == 235)
        #expect(run.announced == [])
        // Clear of the mark, the same resume is announced once confirmed.
        #expect(sailing(fixes, record: 100.5, autoPause: true) { t in t >= 150 && t < 160 }.announced == [238])
    }

    @Test func aRecordSettledPastWhileItsLiveValueWasMissingIsNeverAnnounced() {
        // Review of #304 at d61bb59: a 100 s moving-time record. The live value goes missing at
        // 95 s; the settled one beats the record at 205 s (101 s), under man overboard from
        // 190 s to 210 s. When the live value returns at 250 s with 102 s, the watch took
        // 250 s for the crossing and announced it. It cannot place the crossing, so it drops
        // the record for good.
        var watch = PersonalRecordWatch(sport: .motorboating, records: [.longestTime: 100])
        var announced: [Double] = []
        for second in 0...400 {
            let t = Double(second)
            let live = t < 95 ? t : t < 250 ? 0 : 102 + (t - 250)
            var snapshot = metrics(elapsed: t, movingTime: live)
            snapshot.settled = SettledTotals(
                through: t, movingTime: t < 95 ? t : t < 250 ? min(101, max(94, t - 104)) : live, distance: 0)
            if watch.update(snapshot, suppressed: { t >= 190 && t < 210 }) != nil { announced.append(t) }
        }
        #expect(announced == [])
    }

    @Test(arguments: [(200.0, 219.5, [Double]()), (150.0, 159.5, [325.5])])
    func theFirstSpanToBeatARecordPlacesItsCrossingNotTheFastest(
        mobFrom: Double, mobTo: Double, announced: [Double]
    ) {
        // Review of #304 at 87f17f5: a 250 s 500 m record. The kayak covers 499.5 m by 249 s,
        // then 4 m in the next second: the first 500 m to beat the record ends at 249.125 s,
        // under a window ending at 249.5 s (man overboard cleared at 219.5 s on the clock,
        // fixes arriving 0.5 s late). The watch placed it at the end of the fastest span,
        // 250 s, and announced it. It may have been beaten anywhere after the fix at 249 s, so
        // it is dropped. Clear of the mark, it is announced once settled.
        let fixes = route(0...400) { t in t < 249 ? 499.5 / 249 : t < 250 ? 4 : 2 }
        let run = kayak(
            fixes, recordsAt: { _ in [.paddle500m: 250] }, delay: { _ in 0.5 },
            suppressed: { t in t >= mobFrom && t < mobTo })
        #expect(run.quietWindows.first?.upperBound == mobTo + PersonalRecordWatch.minimumGap)
        #expect(run.alerts.map(\.t) == announced)
    }

    @Test(arguments: [(170.0, 175.5, [Double]()), (100.0, 110.0, [281.75])])
    func aStepARollbackCutsAtALapIsPlacedOverTheWholeStep(mobFrom: Double, mobTo: Double, announced: [Double]) {
        // Review of #304 at 87f17f5: the kayak stops at 205 s and the user closes a lap at
        // 205.5 s; the pause is dated back to the lap, keeping half of the step to 206 s, which
        // beats a 205.25 s moving-time record. The window ends at 205.75 s (fixes 0.75 s late).
        // The step kept its 206 s time and the record was announced. It was beaten somewhere
        // in that step, so it is dropped. Clear of the mark, it is announced once settled.
        let fixes = route(0...400) { t in t < 205 ? 2 : 0 }
        let run = kayak(
            fixes, recordsAt: { _ in [.longestTime: 205.25] }, delay: { _ in 0.75 }, laps: [205.5],
            suppressed: { t in t >= mobFrom && t < mobTo })
        #expect(run.engine.generatedEvents.contains { $0.type == .pause && $0.t == 205.5 })
        #expect(run.engine.snapshot.movingTime == 205.5)
        #expect(run.alerts.map(\.t) == announced)
    }

    /// SplitMix64, so the property test's sessions are the same on every run.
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

    @Test func aRecordIsAnnouncedOnlyWhenWhereverItWasCrossedIsClearOfEverySafetyWindow() throws {
        // Property (reviews of #304 at a357bbd, af0f783, d61bb59 and 87f17f5), against the
        // independent `Oracle`: random man-overboard windows (some with an edge within 1 s of
        // a crossing), a tow that is rolled back, a stop long enough to pause with a lap closed
        // just after it (the pause dated back to the lap, cutting a step), its resume dated
        // back, an accelerating pace (500 m spans ending between fixes), fixes up to 5 s
        // behind the recorder clock, gaps in the live values, and records that are there from
        // the start, arrive mid-session into an empty store, or replace others mid-session:
        // - wherever the watch places a crossing it can place, the oracle's first crossing is
        //   in it;
        // - a record announced was crossed (by the oracle) where, from that first crossing to
        //   the watch's interval, no safety window reaches, as the watch saw them on the
        //   recorder clock (to 30 s after each cleared);
        // - without gaps in the live values, a record crossed with no window within 10 s is
        //   announced.
        // Crossings late in the session, which may not settle before it ends, are left out, as
        // are kinds announced against the record replaced since.
        var random = Seeded(state: 0x5EED_0304)
        var checked = 0
        var outcomes = (
            announced: 0, dropped: 0, never: 0, tows: 0, lapCuts: 0, resumes: 0, spansBetweenFixes: 0, edges: 0,
            droppedAtEdges: 0, announcedAtEdges: 0, seenLate: 0, gapped: 0, announcedWithGaps: 0, placed: 0,
            late: 0, replaced: 0
        )
        for scenario in 0..<90 {
            let v0 = Double.random(in: 2.2...2.6, using: &random)
            let acceleration = Double.random(in: 0...0.0015, using: &random)
            let tow = Double(Int.random(in: 150...900, using: &random))
            let ramp = Double(Int.random(in: 0...30, using: &random))
            let fast = Double(Int.random(in: 12...20, using: &random))
            // A stop long enough to pause, a lap closed just after it stopped: the pause is
            // dated back to the lap, cutting the step it falls in. The resume after it is
            // dated back.
            let stop = Double(Int.random(in: 300...1_500, using: &random))
            let stopLength = Double(Int.random(in: 12...40, using: &random))
            let lap = stop + Double.random(in: 0.05...0.95, using: &random)
            func draw() -> [PersonalRecordKind: Double] {
                [
                    .paddle500m: Double.random(in: 150...230, using: &random),
                    .longestDistance: Double.random(in: 300...6_000, using: &random),
                    .longestTime: Double.random(in: 150...2_500, using: &random),
                ]
            }
            // A third start with the records; a third with none, which arrive mid-session (an
            // empty store); a third with others, replaced mid-session.
            let records = draw()
            let mode = scenario % 3
            let initial: [PersonalRecordKind: Double] = mode == 0 ? records : mode == 1 ? [:] : draw()
            let arrival = mode == 0 ? 0 : Double(Int.random(in: 100...1_400, using: &random))
            let recordsAt: (Double) -> [PersonalRecordKind: Double] = { t in t < arrival ? initial : records }
            if mode == 1 { outcomes.late += 1 }
            if mode == 2 { outcomes.replaced += 1 }
            let fixes = route(0...2_400) { t in
                if t >= stop, t < stop + stopLength, t < tow || t >= tow + 60 { return 0 }
                return switch t - tow {
                case ..<0: v0 + acceleration * t
                case ..<3: 0
                case ..<(3 + ramp): 6
                case ..<(3 + ramp + fast): 12
                case ..<(8 + ramp + fast): 0
                default: v0 + acceleration * t
                }
            }
            // Half the sessions get fixes up to 5 s late; half get gaps in the live values.
            let delays: [Double] =
                Bool.random(using: &random)
                ? fixes.map { _ in Double.random(in: 0...5, using: &random) } : Array(repeating: 0, count: fixes.count)
            var gaps: [Range<Double>] = []
            if Bool.random(using: &random) {
                outcomes.gapped += 1
                for _ in 0..<Int.random(in: 1...3, using: &random) {
                    let start = Double(Int.random(in: 100...1_900, using: &random))
                    gaps.append(start..<(start + Double(Int.random(in: 3...60, using: &random))))
                }
            }
            let delay: (Double) -> Double = { t in delays[Int(t)] }
            let blank: (Double) -> Bool = { t in gaps.contains { $0.contains(t) } }
            // The engine does not depend on safety: a first pass finds the crossings, and some
            // windows are placed around them: ending (30 s after clearing) or starting within
            // 1 s of one, or ending on either side of 30 s before it.
            let unguarded = kayak(fixes, recordsAt: recordsAt, delay: delay, blank: blank, laps: [lap])
            let oracle = Oracle(unguarded)
            var windows: [Range<Double>] = []
            var edges: [Double] = []
            for (kind, record) in records.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
                guard let c = oracle.crossing(of: kind, record: record), Bool.random(using: &random) else { continue }
                let near = Double.random(in: -1...1, using: &random)
                switch Int.random(in: 0..<3, using: &random) {
                case 0:
                    let end = c + near - PersonalRecordWatch.minimumGap
                    windows.append((end - Double(Int.random(in: 1...60, using: &random)))..<end)
                    edges.append(c)
                case 1:
                    windows.append((c + near)..<(c + near + Double(Int.random(in: 1...60, using: &random))))
                    edges.append(c)
                default:
                    let start = c - Double(Int.random(in: 0...90, using: &random))
                    windows.append(start..<max(start + 1, c - 30 + Double(Int.random(in: -3...3, using: &random))))
                }
            }
            // Others anywhere, often over the tow or the stop.
            for _ in 0..<Int.random(in: 0...3, using: &random) {
                let near = [tow, stop, stop + stopLength, Double(Int.random(in: 100...1_500, using: &random))]
                    .randomElement(using: &random)!
                let start = near + Double(Int.random(in: -20...20, using: &random))
                windows.append(start..<(start + Double(Int.random(in: 1...120, using: &random))))
            }
            windows = windows.filter { !$0.isEmpty }
            let run = kayak(
                fixes, recordsAt: recordsAt, delay: delay, blank: blank, laps: [lap],
                suppressed: { t in windows.contains { $0.contains(t) } })
            let truth = Oracle(run)
            // The oracle and the engine agree on the session as it ends.
            #expect(abs(truth.movingTime - run.engine.snapshot.movingTime) < 1e-6, "scenario \(scenario)")
            #expect(abs(truth.distance - run.engine.snapshot.distance) < 1e-3, "scenario \(scenario)")
            if let best = run.engine.snapshot.paddlingBests?.best500m?.time, let oracleBest = truth.best500 {
                #expect(abs(best - oracleBest) < 1e-6, "scenario \(scenario): \(best) vs \(oracleBest)")
            }
            if !run.engine.transportIntervals.isEmpty { outcomes.tows += 1 }
            if run.engine.generatedEvents.contains(where: { $0.type == .pause && $0.t == lap }) { outcomes.lapCuts += 1 }
            if run.engine.generatedEvents.contains(where: { $0.type == .resume }) { outcomes.resumes += 1 }
            let quiet = run.quietWindows
            func clear(_ span: ClosedRange<Double>) -> Bool {
                !quiet.contains { $0.lowerBound <= span.upperBound && span.lowerBound < $0.upperBound }
            }
            for (kind, record) in records {
                // Announced against the record replaced since: once a session, so the new one
                // cannot be.
                if run.alerts.contains(where: { $0.t < arrival && $0.alert.kinds.contains(kind) }) { continue }
                let crossed = truth.crossing(of: kind, record: record)
                if let crossed, crossed > 2_000 { continue }
                let announced = run.announced.contains(kind)
                let placed = run.watch.crossing(of: kind, record: record).flatMap { $0.known ? $0 : nil }
                let context =
                    "\(kind) \(record): crossed at \(crossed.map { "\($0)" } ?? "never"), placed \(placed.map { "\($0.from)...\($0.t)" } ?? "nowhere"), quiet \(quiet), gaps \(gaps), tow at \(tow), stop at \(stop), lap at \(lap), alerts \(run.alerts.map { ($0.t, $0.alert.kinds) })"
                if let placed, let crossed {
                    outcomes.placed += 1
                    #expect(placed.from <= crossed + 1e-6 && crossed <= placed.t + 1e-6, "\(context)")
                }
                if announced {
                    let crossed = try #require(crossed, "\(context)")
                    let placed = try #require(run.placedWhenAnnounced[kind], "\(context)")
                    #expect(placed.known, "\(context)")
                    #expect(placed.from <= crossed + 1e-6 && crossed <= placed.t + 1e-6, "\(context)")
                    #expect(clear(min(crossed, placed.from)...max(crossed, placed.t)), "\(context)")
                    if !gaps.isEmpty { outcomes.announcedWithGaps += 1 }
                }
                guard let crossed else {
                    outcomes.never += 1
                    continue
                }
                if announced { outcomes.announced += 1 } else { outcomes.dropped += 1 }
                if kind == .paddle500m, crossed != crossed.rounded() { outcomes.spansBetweenFixes += 1 }
                if edges.contains(where: { abs($0 - crossed) < 1e-9 }) {
                    outcomes.edges += 1
                    if announced { outcomes.announcedAtEdges += 1 } else { outcomes.droppedAtEdges += 1 }
                }
                if let seen = run.live.firstIndex(where: { $0.values[kind].map { kind.isBetter($0, than: record) } == true }),
                    run.updates[seen].clock >= crossed + 1
                {
                    outcomes.seenLate += 1
                }
                if gaps.isEmpty, clear((crossed - 10)...(crossed + 10)) { #expect(announced, "\(context)") }
                checked += 1
            }
        }
        // Every side of the property is exercised.
        #expect(checked > 120)
        #expect(outcomes.tows == 90 && outcomes.lapCuts >= 80 && outcomes.resumes >= 80, "\(outcomes)")
        #expect(
            outcomes.announced >= 30 && outcomes.dropped >= 30 && outcomes.never >= 5 && outcomes.placed >= 100
                && outcomes.spansBetweenFixes >= 20 && outcomes.edges >= 40 && outcomes.droppedAtEdges >= 15
                && outcomes.announcedAtEdges >= 5 && outcomes.seenLate >= 20 && outcomes.gapped >= 30
                && outcomes.announcedWithGaps >= 10, "\(outcomes)")
    }

    @Test func aNewerBetterRecordReplacesTheOneTheSessionStartedWith() {
        // Review of #304: the session starts against 150 s; the iPhone then sends 120 s (a
        // restored session). A 140 s 500 m is not a record.
        var watch = PersonalRecordWatch(sport: .kayak, records: [.paddle500m: 150])
        watch.replaceRecords([.paddle500m: 120])
        let result = watch.update(metrics(elapsed: 300, best500: 140))
        #expect(result == nil)
        #expect(watch.records == [.paddle500m: 120])
    }

    @Test func unsettledValuesAreNotCompared() {
        var watch = PersonalRecordWatch(sport: .kayak, records: [.paddle500m: 150, .longestTime: 60])
        var live = metrics(elapsed: 300, movingTime: 290, best500: 140)
        // The best ended after what is settled, and the settled moving time is short of it.
        live.settled = SettledTotals(through: 100, movingTime: 50, distance: 200)
        let partly = watch.update(live)
        #expect(partly == nil)
        live.settled = nil
        let none = watch.update(live)
        #expect(none == nil)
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
