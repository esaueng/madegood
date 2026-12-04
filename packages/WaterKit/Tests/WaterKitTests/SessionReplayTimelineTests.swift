import Foundation
import Testing

@testable import WaterKit

@Suite struct SessionReplayTimelineTests {
    @Test func usesRecordingTimeAndAcceptedDopplerReadings() throws {
        let track = syntheticTrack([
            fix(10, metres: 0, speed: 2),
            fix(10.5, metres: 100, speed: 20, accuracy: 100),
            fix(11, metres: 2, speed: 4),
            fix(12, metres: 6, speed: nil),
            fix(13, metres: 9, speed: 3),
        ])
        let replay = SessionReplay(track: track)
        let timeline = SessionReplayTimeline(replay: replay, recordedFixes: track.gps)

        #expect(timeline.duration == 25)
        #expect(timeline.points.map(\.elapsed) == [10, 11, 12, 13])
        #expect(timeline.selection(at: 5).position == nil)
        #expect(timeline.selection(at: 5).routeDistance == 0)
        let middle = timeline.selection(at: 10.5)
        #expect(middle.elapsed == 10.5)
        #expect(middle.speed == 3)
        #expect(abs(middle.routeDistance - 1) < 0.001)
        let position = try #require(middle.position)
        #expect(abs(Geo.distance(lat1: 0, lon1: 0, lat2: position.latitude, lon2: position.longitude) - 1) < 0.001)
        #expect(timeline.selection(at: 11.5).position != nil)
        #expect(timeline.selection(at: 11.5).speed == nil)
        #expect(timeline.selection(at: 12).speed == nil)
        #expect(timeline.selection(at: 13).speed == 3)
        let end = timeline.selection(at: 50)
        #expect(end.elapsed == 25)
        #expect(end.position == nil)
        #expect(end.speed == nil)
        #expect(abs(end.routeDistance - 9) < 0.001)
    }

    @Test func breaksAtAnOutageAndAtRecoveryAfterRejectedFixes() {
        let track = syntheticTrack([
            fix(1, metres: 0), fix(2, metres: 2),
            fix(9, metres: 10), fix(10, metres: 12),
            fix(10.5, metres: 30, accuracy: 100), fix(11, metres: 30, accuracy: 100),
            fix(11.5, metres: 30, accuracy: 100), fix(12, metres: 30, accuracy: 100),
            fix(12.5, metres: 30, accuracy: 100),
            fix(13, metres: 100), fix(14, metres: 102),
        ])
        let replay = SessionReplay(track: track)
        let timeline = SessionReplayTimeline(replay: replay, recordedFixes: track.gps)
        #expect(timeline.points.map(\.routeSegment) == [0, 0, 1, 1, 2, 2])

        let outage = timeline.selection(at: 5)
        #expect(outage.position == nil)
        #expect(outage.speed == nil)
        #expect(abs(outage.routeDistance - 2) < 0.001)
        let recovery = timeline.selection(at: 11)
        #expect(recovery.position == nil)
        #expect(recovery.speed == nil)
        #expect(abs(recovery.routeDistance - 4) < 0.001)
        #expect(timeline.selection(at: 13).position != nil)
        #expect(abs(timeline.selection(at: 14).routeDistance - 6) < 0.001)
        // The summary bridges the 2 → 9 s gap (2 m/s at both ends, an 8 m chord), but not the
        // recovery, whose 88 m step in 3 s is more than 2 m/s allows (docs/metrics.md "Distance").
        #expect(abs(replay.metrics.distance - 14) < 0.001)
    }

    @Test func pauseRetainsRoutePositionsAndResumeBreaksTheLine() {
        var track = syntheticTrack((0...6).map { fix(Double($0), metres: Double($0) * 2) })
        track.events += [SessionEvent(t: 1, type: .pause), SessionEvent(t: 4, type: .resume)]
        let replay = SessionReplay(track: track)
        let timeline = SessionReplayTimeline(replay: replay, recordedFixes: track.gps)

        #expect(abs(replay.metrics.distance - 4) < 0.001)
        #expect(timeline.selection(at: 2).position != nil)
        #expect(timeline.selection(at: 3.5).position == nil)
        #expect(abs(timeline.selection(at: 6).routeDistance - 10) < 0.001)
    }

    @Test func aSpeedWindowNeverSpansARouteGap() throws {
        // Max-speed windows stop at GPS gaps, as the route does (docs/metrics.md "Speed").
        let gapped = syntheticTrack([0.0, 6, 12].map { fix($0, metres: $0 * 8, speed: 8) })
        #expect(SessionReplay(track: gapped).metrics.maxSpeed10sRange == nil)

        // 5 s intervals are not gaps, for the route or the windows.
        let track = syntheticTrack([0.0, 5, 9, 12].map { fix($0, metres: $0 * 8, speed: 8) })
        let replay = SessionReplay(track: track)
        let window = try #require(replay.metrics.maxSpeed10sRange)
        // Every window averages 8 m/s; the earliest, 0–10 s, wins and ends between fixes.
        #expect(window == 0...10)
        let timeline = SessionReplayTimeline(replay: replay, recordedFixes: track.gps)
        #expect(timeline.points.map(\.routeSegment) == [0, 0, 0, 0])
        #expect(timeline.selection(at: 2, speedWindow: window).speed == 8)
        #expect(timeline.selection(at: 9, speedWindow: window).speed == 8)
        #expect(timeline.speedCurve(in: window).map(\.elapsed) == [0, 5, 9, 10])
        #expect(timeline.speedCurve(in: window).map(\.speed) == [8, 8, 8, 8])
    }

    @Test func theWinningWindowCurveLeavesOutAnUntrustedReading() throws {
        // The engine interpolates across a reading with poor speed accuracy; the curve that
        // explains its best must not show that reading either (docs/metrics.md "GPS cleaning").
        var fixes = (0...12).map { fix(Double($0), metres: Double($0) * 8, speed: 8) }
        fixes[6].speed = 15
        fixes[6].speedAccuracy = 10
        let track = syntheticTrack(fixes)
        let replay = SessionReplay(track: track)
        let window = try #require(replay.metrics.maxSpeed10sRange)
        #expect(replay.metrics.maxSpeed10s == 8)
        #expect(window == 0...10)
        let timeline = SessionReplayTimeline(replay: replay, recordedFixes: track.gps)
        let curve = timeline.speedCurve(in: window)
        #expect(curve.map(\.elapsed) == [0, 1, 2, 3, 4, 5, 7, 8, 9, 10])
        #expect(curve.allSatisfy { $0.speed == 8 })
    }

    @Test func aPreStartFixIsLeftOut() throws {
        // A fix stamped before the start is not part of the session (docs/metrics.md "GPS cleaning").
        let track = syntheticTrack([-1.0, 0, 1, 2].map { fix($0, metres: $0 + 1, speed: 6) })
        let replay = SessionReplay(track: track)
        let window = try #require(replay.metrics.maxSpeed2sRange)
        let timeline = SessionReplayTimeline(replay: replay, recordedFixes: track.gps)
        #expect(replay.fixes.map(\.t) == [0, 1, 2])
        #expect(replay.metrics.rejectedFixes == 1)
        #expect(window == 0...2)
        #expect(timeline.start == 0)
        #expect(timeline.selection(at: -1).elapsed == 0)
        #expect(timeline.selection(at: window.lowerBound).speed == 6)
    }

    @Test func handlesEmptyAndSingleFixTracks() {
        for fixes in [[], [fix(10, metres: 0, speed: -1)]] {
            let track = syntheticTrack(fixes)
            let timeline = SessionReplayTimeline(replay: SessionReplay(track: track), recordedFixes: track.gps)
            #expect(timeline.selection(at: -1).elapsed == 0)
            #expect(timeline.selection(at: 10).speed == nil)
            #expect((timeline.selection(at: 10).position != nil) == !fixes.isEmpty)
            #expect(timeline.selection(at: 11).position == nil)
            #expect(timeline.selection(at: 25).routeDistance == 0)
        }
    }

    /// Fourth re-check regression: replay keeps raw Doppler readings, and planing used them,
    /// so 8 m/s readings at speed accuracy 10 m/s gave 3 s of planing.
    @Test func planingLeavesOutUntrustedReadings() {
        let fixes = (0...3).map { second in
            let position = Geo.destination(lat: 0, lon: 0, bearing: 90, distance: 8 * Double(second))
            return GPSFix(
                t: Double(second), latitude: position.lat, longitude: position.lon, horizontalAccuracy: 5, speed: 8,
                speedAccuracy: 10)
        }
        let track = Track(
            sessionId: UUID(), sport: .windsurfing, startedAt: Date(timeIntervalSince1970: 0), gps: fixes, hr: [],
            events: [SessionEvent(t: 4, type: .stop)])
        let replay = SessionReplay(track: track)
        #expect(replay.fixes.count == 4)
        #expect(replay.windsurfPlaning == nil)
    }

    private func syntheticTrack(_ fixes: [GPSFix]) -> Track {
        Track(
            sessionId: UUID(), sport: .sailing, startedAt: Date(timeIntervalSince1970: 0), gps: fixes,
            hr: [HRSample(t: 5, bpm: 100)], events: [SessionEvent(t: 25, type: .stop)])
    }

    private func fix(_ time: Double, metres: Double, speed: Double? = 2, accuracy: Double = 5) -> GPSFix {
        let position = Geo.destination(lat: 0, lon: 0, bearing: 90, distance: metres)
        return GPSFix(
            t: time, latitude: position.lat, longitude: position.lon, horizontalAccuracy: accuracy, speed: speed)
    }
}
