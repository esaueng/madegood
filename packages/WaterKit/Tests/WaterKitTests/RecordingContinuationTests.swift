import Foundation
import Testing

@testable import WaterKit

/// Going on with a recording after the app stopped mid-session (#315).
@Suite struct RecordingContinuationTests {
    static let start = 1_800_000_000.0

    static func meta(version: Int = RawFormat.version, endedAt: Double? = nil) -> RawFormat.Meta {
        RawFormat.Meta(
            sessionId: UUID(), sport: .kayak, startedAt: start, endedAt: endedAt,
            device: .init(kind: "watch", model: "Watch7,5", os: "watchOS 26.0"),
            app: .init(version: "1.0", build: "1"), version: version)
    }

    /// Due east at `speed`, 1 Hz; the wall clock is `offset` s ahead of the monotonic one.
    static func fix(_ t: Double, speed: Double = 2, offset: Double = 0) -> RawFormat.GPSLine {
        .init(
            ts: start + t + offset, mono: start + t, lat: 0, lon: speed * t / 111_195, hacc: 3, spd: speed, spdacc: 0.3,
            crs: 90, crsacc: 5)
    }

    static func event(_ type: EventType, _ t: Double) -> RawFormat.EventLine {
        .init(ts: start + t, mono: start + t, type: type)
    }

    /// A recording cut off after `seconds` of fixes, one flush per 5 s.
    static func interrupted(
        in folder: TempFolder, seconds: Int = 60, version: Int = RawFormat.version, events: [RawFormat.EventLine] = []
    ) throws {
        try RawFormat.encodeMeta(meta(version: version)).write(to: folder.url.appendingPathComponent("meta.json"))
        let gps = RawStreamWriter(stream: .gps, folder: folder.url, version: version)
        for t in 0...seconds {
            gps.append(fix(Double(t)))
            if t % 5 == 0 { #expect(gps.flushAndWait()) }
        }
        #expect(gps.flushAndWait())
        let writer = RawStreamWriter(stream: .events, folder: folder.url, version: version)
        for line in [event(.start, 0)] + events { writer.append(line) }
        #expect(writer.flushAndWait())
    }

    static func append(_ lines: [some Encodable], to stream: RawFormat.Stream, in folder: TempFolder) {
        let writer = RawStreamWriter(stream: stream, folder: folder.url)
        for line in lines { writer.append(line) }
        #expect(writer.flushAndWait())
    }

    // MARK: Torn writes

    /// A reader stops at a torn member, so what is appended behind one is lost unless it is
    /// cut off first.
    @Test func appendsBehindATornWriteAreReadable() throws {
        let folder = try TempFolder()
        try Self.interrupted(in: folder)
        let url = folder.url.appendingPathComponent("gps.ndjson.gz")
        let lines = try (61...300).map { try RawFormat.line(Self.fix(Double($0))) }
        let member = try Gzip.compress(lines.reduce(Data(), +))
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: member.prefix(member.count * 2 / 3))
        try handle.close()

        let continued = try RecordingContinuation(folder: folder.url)
        let salvaged = continued.session.gps
        #expect(salvaged.count > 62 && salvaged.count < 301)
        #expect(salvaged.map(\.t) == (0..<salvaged.count).map(Double.init))
        #expect(continued.interruptedAt.mono == (Self.start + salvaged.last!.t).nextUp)

        Self.append([Self.fix(400)], to: .gps, in: folder)
        let session = try RawSessionReader.read(folder: folder.url)
        #expect(session.issues.isEmpty)
        #expect(session.gps.count == salvaged.count + 1)
        #expect(session.gps.last?.t == 400)
    }

    @Test(arguments: [Data([0x1f]), Data([0x1f, 0x8b, 0x08, 0, 0, 0]), Data(count: 4096)])
    func cutsOffAPartialHeaderOrPadding(_ tail: Data) throws {
        let folder = try TempFolder()
        try Self.interrupted(in: folder)
        let url = folder.url.appendingPathComponent("gps.ndjson.gz")
        let intact = try Data(contentsOf: url)
        try (intact + tail).write(to: url)
        _ = try RecordingContinuation(folder: folder.url)
        #expect(try Data(contentsOf: url) == intact)
    }

    @Test func leavesUndamagedStreamsAlone() throws {
        let folder = try TempFolder()
        try Self.interrupted(in: folder)
        let before = RawSessionReader.revision(of: folder.url)
        _ = try RecordingContinuation(folder: folder.url)
        #expect(RawSessionReader.revision(of: folder.url) == before)
    }

    @Test func aTornFirstWriteLeavesAnEmptyStream() throws {
        let folder = try TempFolder()
        try Self.interrupted(in: folder)
        try Data([0x1f, 0x8b, 0x08]).write(to: folder.url.appendingPathComponent("hr.ndjson.gz"))
        _ = try RecordingContinuation(folder: folder.url)
        Self.append([RawFormat.HRLine(ts: Self.start + 70, mono: Self.start + 70, bpm: 99)], to: .hr, in: folder)
        #expect(try RawSessionReader.read(folder: folder.url).hr.map(\.bpm) == [99])
    }

    /// Damage before the last flush: nothing appended would be read, so the recording is
    /// left as it is.
    @Test func refusesDamageBeforeTheLastFlush() throws {
        let folder = try TempFolder()
        try Self.interrupted(in: folder)
        let url = folder.url.appendingPathComponent("gps.ndjson.gz")
        var data = try Data(contentsOf: url)
        for index in 40..<60 { data[index] = 0xFF }
        try data.write(to: url)
        #expect(throws: RecordingContinuation.Error.damagedStream("gps.ndjson.gz")) {
            try RecordingContinuation(folder: folder.url)
        }
        #expect(try Data(contentsOf: url) == data)
    }

    @Test func refusesAFinishedRecording() throws {
        let folder = try TempFolder()
        try Self.interrupted(in: folder, events: [Self.event(.stop, 60)])
        #expect(throws: RecordingContinuation.Error.finished) { try RecordingContinuation(folder: folder.url) }
        try RawFormat.encodeMeta(Self.meta(endedAt: Self.start + 60))
            .write(to: folder.url.appendingPathComponent("meta.json"))
        #expect(!RecordingContinuation.isUnfinished(folder.url))
        #expect(throws: RecordingContinuation.Error.finished) { try RecordingContinuation(folder: folder.url) }
    }

    // MARK: The clock

    /// The clock needs no uptime reading, so a reboot changes nothing. A correction recorded
    /// before the crash stays applied.
    @Test func theClockGoesOnFromTheLastAnchor() throws {
        let folder = try TempFolder()
        try Self.interrupted(in: folder)
        Self.append([RawFormat.ClockAnchor(unix: Self.start + 57, mono: Self.start + 50)], to: .clock, in: folder)
        let continued = try RecordingContinuation(folder: folder.url)
        #expect(continued.resumed(at: Self.start + 367).mono == Self.start + 360)
        // Set back an hour while the app was down: never before what is recorded.
        let back = continued.resumed(at: Self.start - 3600)
        #expect(back.mono == continued.interruptedAt.mono)
        #expect(back.mono > Self.start + 60)
    }

    /// The latest motion sample can be later than any other stream's.
    @Test func motionSetsTheEndOfTheRecording() throws {
        let folder = try TempFolder()
        try Self.interrupted(in: folder)
        let sample = RawFormat.MotionLine(
            ts: Self.start + 60.98, userAcceleration: .init(x: 0, y: 0, z: 0), gravity: .init(x: 0, y: 0, z: -9.8),
            rotationRate: .init(x: 0, y: 0, z: 0), attitude: .init(x: 0, y: 0, z: 0, w: 1))
        Self.append([sample], to: .motion, in: folder)
        let continued = try RecordingContinuation(folder: folder.url)
        #expect(continued.interruptedAt.mono == (Self.start + 60.98).nextUp)
        var times: [Double] = []
        try continued.forEachMotion { times.append($0.t) }
        #expect(times.count == 1 && abs(times[0] - 60.98) < 1e-6)
    }

    // MARK: The gap

    /// Under way at 2 m/s before and after 5 min down, in a straight line: the engine bridges
    /// such a GPS gap, so without the pause it would credit all of it.
    @Test(arguments: [2, 3, 4]) func theGapAddsNoDistanceOrMovingTime(_ version: Int) throws {
        let folder = try TempFolder()
        try Self.interrupted(in: folder, version: version)
        let before = SessionReplay(track: try RawSessionReader.read(folder: folder.url).track()).metrics
        let continued = try RecordingContinuation(folder: folder.url)
        let resumed = continued.resumed(at: Self.start + 360)
        let events = continued.gapEvents(until: resumed)
        #expect(events.map(\.type) == ["pause", "resume"])
        #expect(events.allSatisfy { $0.data == RecordingContinuation.interruptedData })

        func write(_ lines: [some Encodable], _ stream: RawFormat.Stream) {
            let writer = RawStreamWriter(stream: stream, folder: folder.url, version: version)
            for line in lines { writer.append(line) }
            #expect(writer.flushAndWait())
        }
        write([resumed], .clock)
        write((361...420).map { Self.fix(Double($0)) }, .gps)
        let bridged = SessionReplay(track: try RawSessionReader.read(folder: folder.url).track()).metrics
        #expect(bridged.distance > 800)
        write(events, .events)

        let session = try RawSessionReader.read(folder: folder.url)
        #expect(session.issues.isEmpty)
        #expect(session.meta.version == version)
        let after = SessionReplay(track: session.track()).metrics
        #expect(abs(after.distance - before.distance - 118) < 1)
        #expect(abs(after.movingTime - before.movingTime - 59) < 0.01)
        #expect(after.elapsed == 420)
        #expect(after.acceptedFixes == 121)
    }

    @Test func aPauseLeftOpenStaysOpen() throws {
        let folder = try TempFolder()
        try Self.interrupted(in: folder, events: [Self.event(.pause, 50)])
        let continued = try RecordingContinuation(folder: folder.url)
        #expect(continued.isPaused)
        let resumed = continued.resumed(at: Self.start + 360)
        #expect(continued.gapEvents(until: resumed).isEmpty)
        // The workout says the user had resumed, in the last seconds never flushed.
        #expect(continued.gapEvents(until: resumed, paused: false).map(\.type) == ["resume"])
    }

    @Test func aPauseTheRecordingMissedIsKept() throws {
        let folder = try TempFolder()
        try Self.interrupted(in: folder)
        let continued = try RecordingContinuation(folder: folder.url)
        let resumed = continued.resumed(at: Self.start + 360)
        #expect(continued.gapEvents(until: resumed, paused: true).map(\.type) == ["pause"])
    }

    /// A second crash goes on from the first recovery.
    @Test func continuesMoreThanOnce() throws {
        let folder = try TempFolder()
        try Self.interrupted(in: folder)
        for restart in [200.0, 400] {
            let continued = try RecordingContinuation(folder: folder.url)
            let resumed = continued.resumed(at: Self.start + restart)
            #expect(resumed.mono == Self.start + restart)
            Self.append([resumed], to: .clock, in: folder)
            Self.append(continued.gapEvents(until: resumed), to: .events, in: folder)
            Self.append((1...60).map { Self.fix(restart + Double($0)) }, to: .gps, in: folder)
        }
        let metrics = SessionReplay(track: try RawSessionReader.read(folder: folder.url).track()).metrics
        #expect(metrics.acceptedFixes == 181)
        #expect(abs(metrics.movingTime - (60 + 59 + 59)) < 0.01)
    }

    // MARK: The turnaround alert

    /// `#expect` cannot call a mutating method on a variable itself.
    static func check(_ alert: inout TurnaroundAlert, at t: Double) -> Bool { alert.check(at: t) }

    /// #315's report: a 30 min budget, a crash at 14:50 and a relaunch at 14:55 still turns
    /// back at 15:00, by the backstop.
    @Test func theTurnaroundAlertStillFiresAfterACrashBeforeIt() throws {
        var alert = try #require(TurnaroundAlert(budget: 1800))
        alert.progress = TurnaroundAlert.Progress()
        #expect(!Self.check(&alert, at: 895))
        #expect(Self.check(&alert, at: 900))
    }

    @Test func theTurnaroundAlertKeepsWhatItDid() throws {
        func restored(_ alert: TurnaroundAlert) throws -> TurnaroundAlert {
            let saved = try JSONEncoder().encode(alert.progress)
            var copy = try #require(TurnaroundAlert(budget: alert.budget))
            copy.progress = try JSONDecoder().decode(TurnaroundAlert.Progress.self, from: saved)
            return copy
        }
        var alert = try #require(TurnaroundAlert(budget: 1800))
        #expect(Self.check(&alert, at: 900))
        // Fired: no repeat before its time, then one.
        var fired = try restored(alert)
        #expect(fired.alerts == 1)
        #expect(!Self.check(&fired, at: 1010))
        #expect(Self.check(&fired, at: 1020))
        // Dismissed: snoozed as before.
        alert.dismiss(at: 1000)
        var snoozed = try restored(alert)
        #expect(!Self.check(&snoozed, at: 1100))
        #expect(Self.check(&snoozed, at: 1120))
        // Heading back: never again.
        alert.headBack(at: 1000)
        var headedBack = try restored(alert)
        #expect(headedBack.headedBackAt == 1000)
        #expect(!Self.check(&headedBack, at: 5000))
    }
}
