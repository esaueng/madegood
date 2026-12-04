import Foundation
import Testing

@testable import WaterKit

@Suite struct RecordingIntegrityTests {
    private static let start = 946_684_800.0

    private func meta(sport: Sport = .kayak) -> RawFormat.Meta {
        RawFormat.Meta(
            sessionId: UUID(), sport: sport, startedAt: Self.start,
            device: .init(kind: "watch", model: "Watch0,0", os: "watchOS"),
            app: .init(version: "0", build: "0"))
    }

    @Test(arguments: [-60.0, 60.0, -120.0])
    func clockCorrectionsDoNotChangeReplayOrderOrDuration(step: Double) throws {
        let folder = try TempFolder()
        let clock = RawFormat.MonotonicClock(startUnix: Self.start, startUptime: 10)
        var meta = meta(sport: .motorboating)
        meta.endedAt = Self.start + 150 + step
        meta.endedMono = Self.start + 150
        try folder.write(RawFormat.metaFileName, RawFormat.encodeMeta(meta))
        let correction = step == -120 ? 60.0 : 120.0
        try folder.write("clock.ndjson", RawFormat.line(
            clock.anchor(unix: Self.start + correction + step, uptime: correction + 10)))

        var fixes = Data()
        for second in 0...149 {
            let t = Double(second)
            let unix = Self.start + t + (t >= correction ? step : 0)
            let receipt = clock.anchor(unix: unix + 0.25, uptime: 10 + t + 0.25)
            fixes.append(try RawFormat.line(RawFormat.GPSLine(
                ts: unix, mono: clock.sampleTime(unix: unix, receivedAt: receipt),
                lat: 0, lon: t * 0.00002, hacc: 4, spd: 2, crs: 90)))
        }
        try folder.write("gps.ndjson", fixes)
        var events = try RawFormat.line(RawFormat.EventLine(ts: Self.start, mono: Self.start, type: .start))
        events.append(try RawFormat.line(RawFormat.EventLine(
            ts: Self.start + 150 + step, mono: Self.start + 150, type: .stop)))
        try folder.write("events.ndjson", events)

        let session = try RawSessionReader.read(folder: folder.url, includeMotion: false)
        let selection = try SessionSelection(session: session)
        #expect(session.gps.map(\.t) == (0...149).map(Double.init))
        #expect(session.events.map(\.t) == [0, 150])
        #expect(session.duration == 150)
        #expect(selection.replay.metrics.elapsed == 150)
        #expect(selection.replay.fixes.count == 150)
    }

    @Test(arguments: [-60.0, 60.0])
    func aDelayedSampleCanUseTheOffsetBeforeTheStep(step: Double) {
        let clock = RawFormat.MonotonicClock(startUnix: Self.start, startUptime: 0)
        let before = clock.anchor(unix: Self.start + 119, uptime: 119)
        let after = clock.anchor(unix: Self.start + 120 + step, uptime: 120)
        let receipt = clock.anchor(unix: Self.start + 121 + step, uptime: 121)
        let delayed = clock.sampleTime(
            unix: Self.start + 119.5, receivedAt: receipt, steps: [(before, after)])
        let fresh = clock.sampleTime(
            unix: Self.start + 120.5 + step, receivedAt: receipt, steps: [(before, after)])
        #expect(delayed == Self.start + 119.5)
        #expect(fresh == Self.start + 120.5)
    }

    @Test func delayedSampleCanPredateMultipleCorrections() {
        let clock = RawFormat.MonotonicClock(startUnix: Self.start, startUptime: 0)
        let before = clock.anchor(unix: Self.start + 119, uptime: 119)
        let forward = clock.anchor(unix: Self.start + 180, uptime: 120)
        let backward = clock.anchor(unix: Self.start + 121, uptime: 121)
        let receipt = clock.anchor(unix: Self.start + 122, uptime: 122)
        let delayed = clock.sampleTime(
            unix: Self.start + 119.5, receivedAt: receipt, steps: [(before, forward), (forward, backward)])
        #expect(delayed == Self.start + 119.5)
    }

    @Test func motionStreamsAcrossMembersAndChunkBoundaries() throws {
        let folder = try TempFolder()
        var simulator = PaddleMotionSimulator(
            sport: .kayak, segments: [.init(duration: 60, strokeRate: 62)])
        simulator.seed = 7
        let samples = simulator.generate().samples
        let session = RawSession(meta: meta(), motion: samples)
        try RawSessionWriter.write(session, to: folder.url, gzip: false)
        let plain = folder.url.appendingPathComponent("motion.ndjson")
        let bytes = try Data(contentsOf: plain)
        #expect(bytes.count > 64 * 1024)
        let split = 31
        var members = try Gzip.compress(bytes.prefix(split))
        members.append(try Gzip.compress(bytes.dropFirst(split)))
        try FileManager.default.removeItem(at: plain)
        try folder.write("motion.ndjson.gz", members)
        let loaded = try RawSessionReader.read(folder: folder.url, includeMotion: false)
        let full = try RawSessionReader.read(folder: folder.url)
        let result = try StrokeAnalysis.detect(folder: folder.url, session: loaded)
        let streamed = try #require(result)
        #expect(!streamed.strokes.isEmpty)
        #expect(streamed == StrokeAnalysis.detect(session: full))
    }

    @Test func malformedLongMotionRowCannotHideValidRowsOrGPS() throws {
        let folder = try TempFolder()
        try RawSessionWriter.write(
            RawSession(meta: meta(), gps: [GPSFix(t: 1, latitude: 0, longitude: 0)]),
            to: folder.url, gzip: false)
        var bytes = Data(repeating: 0x31, count: 128 * 1024)
        bytes.append(0x0a)
        bytes.append(try RawFormat.line(RawFormat.MotionLine(
            ts: Self.start, userAcceleration: .zero, gravity: .zero, rotationRate: .zero, attitude: .identity)))
        try folder.write("motion.ndjson.gz", Gzip.compress(bytes))
        let session = try RawSessionReader.read(folder: folder.url)
        #expect(session.gps.count == 1)
        #expect(session.motion.count == 1)
        #expect(session.issues.map(\.line) == [1])
    }
}
