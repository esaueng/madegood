import Foundation
import Testing

@testable import WaterKit

struct SailingTrackTests {
    @Test(arguments: [45.0, 135.0])
    func savedUserWindAndManeuverSurviveTrackRoundTrip(halfAngle: Double) throws {
        let course = SyntheticCourse.beat(windFrom: 0, legs: [120, 80], halfAngle: halfAngle, noise: 0)
        var session = course.session()
        var profile = SportProfile.standard(for: .sailing)
        profile.planingSpeedThreshold = 6
        let settings = SportProfile.RecordingSettings(profile: profile)
        session.meta.analysisSettings = settings
        let selection = try SessionSelection(session: session)
        let encoded = try TrackCodec.encode(selection.analyzedTrack(windFromDegreesTrue: 0))
        let track = try TrackCodec.decode(encoded)
        #expect(track.analysisSettings == settings)
        #expect(track.replayGPS?.count == track.gps.count)
        #expect(track.replayGPS?.compactMap { $0 }.count == selection.replay.fixes.count)
        let tack = halfAngle == 45
        let turn = try #require(track.events.first { $0.type == .tack || $0.type == .gybe })
        #expect(turn.type == (tack ? .tack : .gybe))
        #expect(turn.data?["resolved"] == .bool(true))
        #expect(turn.data?["auto"] == .bool(true))
        #expect(turn.data?["durationS"] != nil)
        #expect(turn.data?["speedLossPct"] != nil)
        #expect(turn.data?["angleDeg"] != nil)
        #expect(track.events.map(\.t) == track.events.map(\.t).sorted())
        // Replaying an analyzed track drops generated turns before deriving new events.
        #expect(!SessionReplay(track: track).events.contains { $0.type == turn.type })
        #expect(track.analyzerVersion == SessionReplay.analyzerVersion)
        let summary = try summaryFields(track)
        #expect(summary["windFrom"] == .number(0))
        #expect(summary["windSource"] == .string("user"))
        #expect(summary["windResolved"] == .bool(true))
        #expect(summary["tackCount"] == .number(tack ? 1 : 0))
        #expect(summary["gybeCount"] == .number(tack ? 0 : 1))
        guard case .number(let vmg) = summary[tack ? "upwindVMG" : "downwindVMG"] else {
            Issue.record("expected a VMG")
            return
        }
        #expect(abs(vmg - 5 * cos(Double.pi / 4)) < 0.001)
        #expect(summary["starboardTime"] != nil)
        #expect(summary["portTime"] != nil)
    }

    @Test func estimatedAxisSavesOnlySideIndependentResults() throws {
        let course = SyntheticCourse.beat(windFrom: 0, legs: [120, 80], noise: 0)
        let selection = try SessionSelection(session: course.session())
        let track = try TrackCodec.decode(TrackCodec.encode(selection.analyzedTrack()))
        let turns = track.events.filter { $0.type == .tack || $0.type == .gybe }
        #expect(turns.count == 1)
        #expect(turns.first?.data?["resolved"] == .bool(false))
        let summary = try summaryFields(track)
        #expect(summary["windSource"] == .string("estimate"))
        #expect(summary["windResolved"] == .bool(false))
        #expect(summary["maneuverCount"] == .number(1))
        #expect(summary["axisConfidence"] != nil)
        #expect(summary["axisVMG"] != nil)
        for key in ["tackCount", "gybeCount", "upwindVMG", "downwindVMG", "starboardTime", "portTime"] {
            #expect(summary[key] == nil)
        }
    }

    private func summaryFields(_ track: Track) throws -> [String: JSONValue] {
        guard case .object(let summary) = track.summary else {
            throw CocoaError(.coderInvalidValue)
        }
        return summary
    }
}
