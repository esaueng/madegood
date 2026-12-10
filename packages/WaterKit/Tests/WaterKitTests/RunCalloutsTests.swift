import Foundation
import Testing

@testable import WaterKit

/// A windsurfing session at 1 Hz, built second by second from Doppler speed and course;
/// positions follow them, so the GPS filter accepts every fix.
private struct Session {
    private(set) var fixes: [GPSFix] = []
    private var x = 0.0
    private var y = 0.0

    /// `seconds` more fixes; `speed` and `course` take the offset within this stretch. The
    /// fixes report the course only where `reportsCourse` says so (a receiver can leave it out).
    mutating func add(
        _ seconds: Int, speed: (Double) -> Double, course: (Double) -> Double,
        reportsCourse: (Double) -> Bool = { _ in true }
    ) {
        for i in 0..<seconds {
            let t = Double(fixes.count)
            let v = speed(Double(i))
            let c = course(Double(i))
            if let last = fixes.last, let previous = last.speed {
                let step = (previous + v) / 2
                x += step * sin(c * .pi / 180)
                y += step * cos(c * .pi / 180)
            }
            let metresPerDegree = Geo.earthRadius * .pi / 180
            fixes.append(
                GPSFix(
                    t: t, latitude: y / metresPerDegree, longitude: x / metresPerDegree, horizontalAccuracy: 5,
                    speed: v, course: reportsCourse(Double(i)) ? c : nil))
        }
    }

    mutating func add(_ speeds: [Double], course: Double, reportsCourse: Bool = true) {
        add(speeds.count, speed: { speeds[Int($0)] }, course: { _ in course }, reportsCourse: { _ in reportsCourse })
    }
}

/// A triangle of `height` m/s at `t0`, `width` s either side.
private func bump(_ t: Double, at t0: Double, height: Double, width: Double = 4) -> Double {
    height * max(0, 1 - abs(t - t0) / width)
}

/// Six runs and the stops and turns between them (times are seconds since the start):
/// - A, 0–41 s east, top about 9 m/s; ends at a gybe (41 s) confirmed one fix later.
/// - B, west to 97 s, top about 11 m/s, with a one-fix course spike at 60 s; ends at a stop.
/// - C, east to 142 s at 8 m/s; ends at a stop.
/// - a 12 m/s burst too short for a 10 s window; D, 3 m/s, below the planing speed.
/// - E, east at 10.8 m/s to 236 s: a new 10 s best, but slower than the burst's 2 s.
/// - F, 6 m/s, still going when the session ends.
private func sixRuns() -> [GPSFix] {
    var s = Session()
    s.add(40, speed: { min(8, 2 + 2 * $0) + bump($0, at: 25, height: 1) }, course: { _ in 90 })  // A
    s.add(5, speed: { _ in 6 }, course: { 90 + 180 * ($0 + 1) / 5 })  // gybe: 126°…270°
    s.add(50, speed: { min(10, 6 + 2 * $0) + bump($0, at: 25, height: 1) }, course: { $0 == 15 ? 200 : 270 })  // B
    s.add([6, 2, 0.5, 0.5, 0.5], course: 270)  // stop
    s.add(40, speed: { min(8, 2 + 2 * $0) }, course: { _ in 90 })  // C
    s.add([5, 2, 0.5, 0.5, 0.5], course: 90)  // stop
    s.add([2, 5, 8, 11, 12, 11, 8, 4, 0.5, 0.5, 0.5], course: 90)  // burst, then a stop
    s.add(30, speed: { _ in 3 }, course: { _ in 90 })  // D
    s.add([0.5, 0.5, 0.5], course: 90)  // stop
    s.add(45, speed: { min(10.8, 0.5 + 3 * ($0 + 1)) }, course: { _ in 90 })  // E
    s.add([7, 3, 0.5, 0.5, 0.5], course: 90)  // stop
    s.add(20, speed: { min(6, 1.5 + 2 * $0) }, course: { _ in 90 })  // F
    return s.fixes
}

/// Feeds `fixes` to a live engine one at a time, as the recorder does, and collects the
/// callouts with the time of the fix that made each.
private func live(
    _ fixes: [GPSFix], bests: RunCalloutBests = .none
) -> (callouts: [(callout: RunCallout, at: Double)], metrics: LiveMetrics) {
    var engine = SessionEngine(sport: .windsurfing)
    var callouts = RunCallouts(minimumTop: SportSettings.defaultPlaningSpeedThreshold, bestsToBeat: bests)
    var said: [(RunCallout, Double)] = []
    for fix in fixes {
        engine.ingest(.gps(fix))
        let snapshot = engine.snapshot
        said += callouts.update(snapshot).map { ($0, fix.t) }
    }
    return (said, engine.snapshot)
}

private func replay(_ fixes: [GPSFix]) -> SessionReplay {
    SessionReplay(
        track: Track(sessionId: UUID(), sport: .windsurfing, startedAt: Date(timeIntervalSince1970: 0), gps: fixes))
}

@Suite struct RunCalloutsTests {
    // MARK: Live and post-session runs

    @Test func liveRunEndsAndTopsMatchSessionDetail() throws {
        let route = sixRuns()
        let (said, metrics) = live(route)
        let replayed = try #require(replay(route).metrics.speedCategories)
        let runs = try #require(metrics.speedCategories?.runs)
        // The live engine and session detail find the same runs, bit for bit.
        #expect(runs == replayed.runs)
        // A, B, C, the burst, D, E (stopped fixes start and end empty runs, which have no top).
        #expect(runs.count == 6)
        let expectedEnds: [Double] = [41, 97, 142, 153, 186, 236]
        for (run, end) in zip(runs, expectedEnds) { #expect(run.end == end) }
        // The one-fix course spike at 60 s did not end B.
        #expect(!runs.contains { (58...64).contains($0.end) })

        // Each top is the best 2 s inside the run, by the session max speed's rules.
        for run in runs {
            let inside = route.filter { $0.t >= run.start && $0.t <= run.end }
            let oracle = try #require(SpeedProfile(inside).bestWindow(2))
            #expect(abs(run.top.speed - oracle.speed) < 1e-12)
            #expect(run.top.range.lowerBound >= run.start && run.top.range.upperBound <= run.end)
            #expect(run.top.speed <= (metrics.maxSpeed2s ?? 0))
            if let best10s = run.best10s {
                let tenOracle = try #require(SpeedProfile(inside).bestWindow(10))
                #expect(abs(best10s.speed - tenOracle.speed) < 1e-9)
            }
        }
        // The run holding the session's best 2 s has exactly that top.
        #expect(runs.map(\.top.speed).max() == metrics.maxSpeed2s)

        // Called out: A, B, C and E, each when its end was known: at the stop fix, or at the
        // fix after a turn, which confirmed it.
        #expect(said.map(\.callout.number) == [1, 2, 3, 4])
        #expect(said.map(\.callout.run) == [runs[0], runs[1], runs[2], runs[5]])
        #expect(said.map(\.at) == [42, 97, 142, 236])
        #expect(said.allSatisfy { $0.callout.run.end <= $0.at })
    }

    @Test func newBestsFollowTheSessionBests() {
        let said = live(sixRuns()).callouts.map(\.callout)
        // A has nothing to beat; B beats A's 2 s and 10 s; C beats neither.
        #expect(!said[0].isNewBest)
        #expect(said[1].isNewBest2s && said[1].isNewBest10s)
        #expect(!said[2].isNewBest)
        // E is slower than the burst's 2 s, but its 10 s is the session's best.
        #expect(!said[3].isNewBest2s && said[3].isNewBest10s)
        // Each says the session's 10 s best as it stands.
        #expect(abs((said[3].sessionBest10s ?? 0) - 10.8) < 1e-9)
        #expect(said[2].sessionBest10s == said[1].sessionBest10s)
    }

    /// Review regression (#270): a turn confirmed late credited the next run's 10 s record
    /// to the run before it, and the next run lost its "New best".
    @Test func aLateTurnConfirmationKeepsEachRunsOwnBests() throws {
        var s = Session()
        s.add(20, speed: { min(7, 2 + 2 * $0) }, course: { _ in 90 })  // 1: east, 7 m/s, to 21 s
        s.add(4, speed: { _ in 6 }, course: { 135 + 45 * $0 })  // gybe: 135°…270°
        s.add(12, speed: { _ in 6 }, course: { _ in 270 })  // 2: west, 6 m/s, to 36 s
        s.add([6], course: 90)  // 36 s: the course turns east
        // No course is reported for 13 s, so the turn waits; meanwhile 10 s at 12 m/s.
        s.add(13, speed: { min(12, 8 + 2 * $0) }, course: { _ in 90 }, reportsCourse: { _ in false })
        s.add(11, speed: { _ in 12 }, course: { _ in 90 })  // 50 s: confirmed; 3 carries on
        s.add([8, 4, 0.5], course: 90)  // 3 ends at the stop
        let said = live(s.fixes)
        let callouts = said.callouts.map(\.callout)
        try #require(callouts.count == 3)
        #expect(callouts.map(\.run.end) == [21, 36, 63])
        #expect(said.callouts.map(\.at) == [22, 50, 63])
        // Run 2 is slower than run 1 in both, and says the 10 s best as of its own end.
        #expect(!callouts[1].isNewBest)
        #expect(abs((callouts[1].sessionBest10s ?? 0) - 7) < 1e-9)
        // The 12 m/s 10 s is run 3's.
        #expect(callouts[2].isNewBest2s && callouts[2].isNewBest10s)
        #expect(abs((callouts[2].sessionBest10s ?? 0) - 12) < 1e-9)
    }

    @Test func bestsFromOutsideTheSessionCount() {
        // The records seam (#249): A beats a 2 s record below it, the first run included;
        // B's 10 s does not beat a 10 s record of 11 m/s, but its top beats 9 m/s.
        let said = live(sixRuns(), bests: RunCalloutBests(twoSecond: 8.5, tenSecond: 11)).callouts.map(\.callout)
        #expect(said[0].isNewBest2s && !said[0].isNewBest10s)
        #expect(said[1].isNewBest2s && !said[1].isNewBest10s)
        #expect(!said[3].isNewBest)
        let none = live(sixRuns(), bests: RunCalloutBests(twoSecond: 30, tenSecond: 30)).callouts
        #expect(none.allSatisfy { !$0.callout.isNewBest })
    }

    @Test func slowAndShortRunsAreQuiet() {
        let run = SpeedRun(
            start: 0, end: 30, top: SpeedBest(speed: 6, range: 10...12), best10s: SpeedBest(speed: 5, range: 5...15))
        #expect(RunCallouts(minimumTop: 5).qualifies(run))
        #expect(!RunCallouts(minimumTop: 6.5).qualifies(run))
        var short = run
        short.best10s = nil
        #expect(!RunCallouts(minimumTop: 5).qualifies(short))
    }

    // MARK: Text

    @Test func textSaysTheRunTopAndTheTenSecondBest() {
        let knots = SpeedUnit.knots
        let run = SpeedRun(
            start: 0, end: 60, top: SpeedBest(speed: knots.toSI(24.8), range: 10...12),
            best10s: SpeedBest(speed: knots.toSI(22), range: 5...15))
        var callout = RunCallout(
            number: 7, run: run, sessionBest10s: knots.toSI(23.1), isNewBest2s: false, isNewBest10s: false)
        #expect(SpokenCue.run(callout, speedUnit: .knots) == "Run 7, top 24.8 knots. Ten second best 23.1.")
        callout.isNewBest10s = true
        #expect(
            SpokenCue.text(
                for: .runs([callout]), sport: .windsurfing, values: SpokenCueValues(distance: 5000),
                speedUnit: .knots, distanceUnit: .nauticalMiles)
                == "Run 7, top 24.8 knots. New ten second best, 23.1.")
        // No 10 s best to say: the record word goes with it, never alone.
        callout.sessionBest10s = nil
        #expect(SpokenCue.run(callout, speedUnit: .kilometresPerHour) == "Run 7, top 45.9 kilometres an hour.")
    }

    /// Design review CUE-2: "New best." did not say which best, so "New best … 25 knots"
    /// was heard as a 25 knot record when the record was the 10 s. The record word now sits
    /// next to the number it names.
    @Test func theRecordWordNamesWhichBest() {
        let knots = SpeedUnit.knots
        func callout(_ number: Int, top: Double, best10s: Double, new2s: Bool, new10s: Bool) -> RunCallout {
            let run = SpeedRun(start: 0, end: 60, top: SpeedBest(speed: knots.toSI(top), range: 10...12))
            return RunCallout(
                number: number, run: run, sessionBest10s: knots.toSI(best10s), isNewBest2s: new2s,
                isNewBest10s: new10s)
        }
        #expect(
            SpokenCue.run(callout(8, top: 27.2, best10s: 23.1, new2s: true, new10s: false), speedUnit: .knots)
                == "New top speed. Run 8, 27.2 knots. Ten second best 23.1.")
        #expect(
            SpokenCue.run(callout(9, top: 25, best10s: 24.4, new2s: false, new10s: true), speedUnit: .knots)
                == "Run 9, top 25 knots. New ten second best, 24.4.")
        #expect(
            SpokenCue.run(callout(10, top: 28, best10s: 25.2, new2s: true, new10s: true), speedUnit: .knots)
                == "New top speed and ten second best. Run 10, 28 knots. Ten second 25.2.")
    }

    /// Review regression (#270): two runs ending on one fix (a stop confirming a turn) are
    /// one sentence naming both, so the gate's gap cannot drop the newer one. Design review
    /// CUE-2: the record word goes with the best that was set, never next to the other
    /// run's top.
    @Test func runsEndingTogetherAreOneSentence() {
        let knots = SpeedUnit.knots
        func callout(_ number: Int, top: Double, best10s: Double, new2s: Bool = false, new10s: Bool = false)
            -> RunCallout
        {
            let run = SpeedRun(start: 0, end: 1, top: SpeedBest(speed: knots.toSI(top), range: 0...1))
            return RunCallout(
                number: number, run: run, sessionBest10s: knots.toSI(best10s), isNewBest2s: new2s,
                isNewBest10s: new10s)
        }
        let six = callout(6, top: 25.1, best10s: 23.1, new2s: true)
        let seven = callout(7, top: 22.4, best10s: 23.4)
        #expect(
            SpokenCue.runs([six, seven], speedUnit: .knots)
                == "New top speed. Runs 6 and 7, fastest 25.1 knots. Ten second best 23.4.")
        #expect(
            SpokenCue.runs([callout(6, top: 25.1, best10s: 23.1), seven], speedUnit: .knots)
                == "Runs 6 and 7, fastest 25.1 knots. Ten second best 23.4.")
        // Only run 7 set a record, and it was the 10 s: no "new" next to run 6's top.
        #expect(
            SpokenCue.runs(
                [callout(6, top: 25.1, best10s: 23.1), callout(7, top: 22.4, best10s: 23.4, new10s: true)],
                speedUnit: .knots)
                == "Runs 6 and 7, fastest 25.1 knots. New ten second best, 23.4.")
        #expect(
            SpokenCue.runs([six, callout(7, top: 22.4, best10s: 23.4, new10s: true)], speedUnit: .knots)
                == "New top speed and ten second best. Runs 6 and 7, fastest 25.1 knots. Ten second 23.4.")
        #expect(
            SpokenCue.runs([callout(5, top: 20, best10s: 19), seven, seven], speedUnit: .knots)
                .hasPrefix("Runs 5, 7 and 7, fastest 22.4 knots."))
        #expect(SpokenCue.runs([seven], speedUnit: .knots) == SpokenCue.run(seven, speedUnit: .knots))
        #expect(SpokenCue.runs([], speedUnit: .knots) == "")
        var gate = SpokenCueGate(settings: SpokenCueSettings(runCallouts: true))
        let spoke = gate.shouldSpeak(.runs([six, seven]), at: 100)
        #expect(spoke)
    }

    // MARK: Setting

    @Test func offByDefaultAndWindsurfingOnly() {
        for sport in Sport.allCases {
            #expect(!SportSettings.standard(for: sport).spokenCues.runCallouts)
            #expect(SportSettings.Key.all(sport).contains(SpokenCueSettings.Key.runCallouts) == (sport == .windsurfing))
        }
        #expect(SpokenCueSettings(runCallouts: true).isEnabled)
        let gate = SpokenCueGate(settings: SpokenCueSettings(runCallouts: true))
        let run = SpeedRun(start: 0, end: 1, top: SpeedBest(speed: 9, range: 0...1))
        let callout = RunCallout(number: 1, run: run, sessionBest10s: nil, isNewBest2s: false, isNewBest10s: false)
        #expect(gate.isEnabled(.runs([callout])))
        #expect(!gate.isEnabled(.lap(index: 1)))
    }

    /// Settings stored by a build before run callouts have no key for them.
    @Test func oldSettingsReadAsOffAndRoundTrip() {
        let store = SportSettingsTests.Store()
        store.values[SportSettings.Key.planingSpeedThreshold] = 6.0
        #expect(!SportSettings(sport: .windsurfing, reading: store.read).spokenCues.runCallouts)

        var settings = SportSettings.standard(for: .windsurfing)
        settings.spokenCues.runCallouts = true
        settings.write(sport: .windsurfing, to: store.write)
        #expect(store.values[SpokenCueSettings.Key.runCallouts] as? Bool == true)
        #expect(SportSettings(sport: .windsurfing, reading: store.read).spokenCues.runCallouts)
        // Another sport neither reads nor writes it.
        #expect(!SportSettings(sport: .sailing, reading: store.read).spokenCues.runCallouts)
        store.values[SpokenCueSettings.Key.runCallouts] = nil
        var sailing = SportSettings.standard(for: .sailing)
        sailing.spokenCues.runCallouts = true
        sailing.write(sport: .sailing, to: store.write)
        #expect(store.values[SpokenCueSettings.Key.runCallouts] == nil)
        store.values[SpokenCueSettings.Key.runCallouts] = true

        settings.spokenCues.runCallouts = false
        settings.write(sport: .windsurfing, to: store.write)
        #expect(store.values[SpokenCueSettings.Key.runCallouts] == nil)
        store.values[SpokenCueSettings.Key.runCallouts] = "yes"
        #expect(SportSettings(sport: .windsurfing, reading: store.read).spokenCues.runCallouts)
    }

    @Test func syncsAndOlderSnapshotsKeepIt() {
        let phone = SettingsSyncTests.Device(id: "phone")
        let watch = SettingsSyncTests.Device(id: "watch")
        phone.edit(.windsurfing, at: 10) { $0.spokenCues.runCallouts = true }
        _ = watch.receive(phone.snapshot)
        #expect(watch.settings(.windsurfing).spokenCues.runCallouts)

        // A build before run callouts never sends the key or its stamp, so even a newer
        // snapshot from it leaves the setting on.
        let older = SettingsSyncTests.Device(id: "older")
        older.edit(.windsurfing, at: 50) { $0.countdownMinutes = 3 }
        var snapshot = older.snapshot
        snapshot[SpokenCueSettings.Key.runCallouts] = nil
        var stamps = snapshot[SettingsSync.Key.stamps] as? [String: Any] ?? [:]
        stamps[SpokenCueSettings.Key.runCallouts] = nil
        snapshot[SettingsSync.Key.stamps] = stamps
        _ = phone.receive(snapshot)
        #expect(phone.settings(.windsurfing).countdownMinutes == 3)
        #expect(phone.settings(.windsurfing).spokenCues.runCallouts)

        let legacy = SettingsSyncTests.LegacyBuild(id: "legacy")
        legacy.edit(SportSettings.Key.countdown(.windsurfing), 5, at: 100)
        _ = phone.receive(legacy.snapshot)
        #expect(phone.settings(.windsurfing).countdownMinutes == 5)
        #expect(phone.settings(.windsurfing).spokenCues.runCallouts)

        // Turning it off syncs too.
        watch.edit(.windsurfing, at: 200) { $0.spokenCues.runCallouts = false }
        _ = phone.receive(watch.snapshot)
        #expect(!phone.settings(.windsurfing).spokenCues.runCallouts)
    }
}
