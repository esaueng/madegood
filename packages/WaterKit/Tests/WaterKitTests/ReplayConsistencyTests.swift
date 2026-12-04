import Foundation
import Testing

@testable import WaterKit

@Suite struct ReplayConsistencyTests {
    private static func fix(_ t: Double, east: Double = 0, speed: Double? = 8, accuracy: Double = 4) -> GPSFix {
        GPSFix(t: t, latitude: 0, longitude: east / 111_195, horizontalAccuracy: accuracy, speed: speed)
    }

    @Test(arguments: [40.0, 100.0])
    func replayTrackAndGPXUseAcceptedGPS(accuracy: Double) throws {
        var meta = RawSessionReaderTests.meta()
        meta.sport = .windsurfing
        let raw = RawSession(
            meta: meta,
            gps: [
                Self.fix(0), Self.fix(1, east: 500, speed: 45, accuracy: accuracy),
                Self.fix(2, east: 16), Self.fix(8, east: 64), Self.fix(90, east: 100),
            ])
        let selection = try SessionSelection(session: raw)
        let timeline = SessionReplayTimeline(replay: selection.replay)
        #expect(timeline.points.map(\.elapsed) == [0, 2, 8, 90])
        #expect(timeline.points.map(\.routeSegment) == [0, 0, 1, 2])
        #expect(timeline.selection(at: 1).speed == 8)
        #expect(timeline.selection(at: 5).position == nil)
        #expect(timeline.selection(at: 20).speed == nil)

        let analyzed = selection.replay.analyzedTrack(from: selection.track)
        let decoded = try TrackCodec.decode(TrackCodec.encode(analyzed))
        #expect(decoded.gps.map(\.speed) == [8, 45, 8, 8, 8])
        #expect(decoded.replayGPS?.map { $0?.segment } == [0, nil, 0, 1, 2])
        #expect(decoded.replayGPS?.map { $0?.speed } == [8, nil, 8, 8, 8])
        let writer = GPXWriter()
        #expect(writer.segments(of: selection).map { $0.map(\.t) } == [[0, 2], [8], [90]])
        #expect(writer.segments(of: decoded).map { $0.map(\.t) } == [[0, 2], [8], [90]])
        #expect(!String(decoding: writer.data(for: selection), as: UTF8.self).contains(">45<"))
    }

    @Test func retainedAnalysisSettingsSurviveRecordingAndTrackRoundTrips() throws {
        var profile = SportProfile.standard(for: .kayak)
        profile.autoPause.enabled = false
        profile.planingSpeedThreshold = 7
        var meta = RawSessionReaderTests.meta(endedAt: nil)
        meta.sport = .kayak
        meta.analysisSettings = .init(profile: profile)
        let raw = RawSession(meta: meta, gps: (0...20).map { Self.fix(Double($0), speed: 0.3) })
        let folder = try TempFolder()
        try RawSessionWriter.write(raw, to: folder.url)
        let loaded = try RawSessionReader.read(folder: folder.url)
        let selection = try SessionSelection(session: loaded)
        #expect(selection.replay.metrics.movingTime == 20)
        #expect(selection.replay.events.allSatisfy { $0.type != .pause })
        let trimmed = try SessionSelection(session: loaded, trim: SessionTrim(start: 2, end: 18))
        #expect(trimmed.replay.metrics.movingTime == 16)

        let analyzed = selection.replay.analyzedTrack(from: selection.track)
        let decoded = try TrackCodec.decode(TrackCodec.encode(analyzed))
        #expect(decoded.analysisSettings == meta.analysisSettings)
        #expect(SessionReplay(track: decoded).metrics.movingTime == 20)

        var legacy = loaded
        legacy.meta.analysisSettings = nil
        #expect(SessionReplay(track: legacy.track()).metrics.movingTime == 0)
    }

    @Test(arguments: [[1.0], [0.5, 1.5]])
    func manualLapsApportionTheAcceptedStep(marks: [Double]) {
        let first = Self.fix(0)
        let last = Self.fix(2, east: 16)
        let events = marks.map { SessionEvent(t: $0, type: .lap) }
        let profile = SportProfile.standard(for: .motorboating)
        var engine = SessionEngine(profile: profile)
        engine.ingest(.gps(first))
        for event in events { engine.ingest(.event(event)) }
        engine.ingest(.gps(last))

        let track = Track(
            sessionId: UUID(), sport: .motorboating, startedAt: Date(timeIntervalSince1970: 0),
            gps: [first, last], events: events)
        let replay = SessionReplay(track: track)
        #expect(replay.metrics == engine.snapshot)
        let laps = replay.metrics.laps + [replay.metrics.currentLap]
        #expect(laps.map(\.end) == marks + [2])
        #expect(laps.map(\.movingTime) == laps.map(\.duration))
        for lap in laps {
            #expect(abs(lap.distance - replay.metrics.distance * lap.duration / 2) < 1e-10)
        }
    }

    @Test func backdatedPauseKeepsOnlyTheClosedLapsPartOfTheStep() {
        var profile = SportProfile.standard(for: .kayak)
        profile.autoPause.pauseAfter = 2
        let track = Track(
            sessionId: UUID(), sport: .kayak, startedAt: Date(timeIntervalSince1970: 0),
            gps: [Self.fix(0, speed: 0.3), Self.fix(2, east: 0.6, speed: 0.3)],
            events: [SessionEvent(t: 1, type: .lap)])
        let replay = SessionReplay(track: track, profile: profile)
        #expect(replay.metrics.movingTime == 1)
        #expect(replay.metrics.laps.first?.movingTime == 1)
        #expect(replay.metrics.currentLap.movingTime == 0)
        #expect(replay.paddlingMovement.map(\.elapsedRange) == [0...1])
        #expect(replay.paddlingMovement.first?.distance == replay.metrics.laps.first?.distance)
    }

    @Test func clippedOutageDoesNotBecomePaddlingSplitEvidence() {
        let track = Track(
            sessionId: UUID(), sport: .kayak, startedAt: Date(timeIntervalSince1970: 0),
            gps: [Self.fix(0, speed: 0.3), Self.fix(10, east: 3, speed: 0.3)],
            events: [SessionEvent(t: 2, type: .lap)])
        let replay = SessionReplay(track: track)
        #expect(replay.paddlingMovement.isEmpty)
        #expect(replay.paddlingSplits.isEmpty)
    }

    @Test func rejectedFixCannotEraseASharedTrackPrivacyBreak() {
        let track = Track(
            sessionId: UUID(), sport: .sailing, startedAt: Date(timeIntervalSince1970: 0),
            gps: [Self.fix(0), Self.fix(1, accuracy: 100), Self.fix(2, east: 16)],
            events: [SessionEvent(t: 1, type: "privacyGap", data: ["index": 1])])
        let projected = SessionReplay(track: track).analyzedTrack(from: track)
        #expect(GPXWriter().segments(of: projected).map { $0.map(\.t) } == [[0], [2]])
    }

    @Test func confirmedResumeAllocatesItsBackdatedMovementToBothLaps() {
        var profile = SportProfile.standard(for: .kayak)
        profile.autoPause.pauseAfter = 1
        profile.autoPause.resumeAfter = 2
        let track = Track(
            sessionId: UUID(), sport: .kayak, startedAt: Date(timeIntervalSince1970: 0),
            gps: [
                Self.fix(0, speed: 0.3), Self.fix(1, speed: 0.3), Self.fix(2, east: 2, speed: 2),
                Self.fix(3, east: 4, speed: 2),
            ], events: [SessionEvent(t: 2.5, type: .lap)])
        let replay = SessionReplay(track: track, profile: profile)
        #expect(replay.metrics.movingTime == 2)
        #expect(replay.metrics.laps.first?.movingTime == 1.5)
        #expect(replay.metrics.currentLap.movingTime == 0.5)
    }
}
