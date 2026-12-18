import Foundation
import Testing

@testable import WaterKit

/// Voyage stats (#122). Synthetic tracks east of (0, 0); times are Unix seconds from a
/// UTC midnight (`day0`).
@Suite struct VoyageStatsTests {
    private let day0 = 20_000 * 86_400.0
    private let utc: (TimeInterval) -> TimeInterval = { _ in 0 }

    @Test func distanceTimeAndSpeedsOfASteadyLeg() throws {
        // An hour at 2 m/s, a fix every 8 s.
        let start = day0 + 8 * 3600
        let leg = makeLeg(start: start, end: start + 3600, fixes: steady(from: start, seconds: 3600, speed: 2))
        let stats = VoyageStats(legs: [leg], log: [], now: start + 9999, utcOffset: utc)
        #expect(abs(stats.distance - 7200) < 20)
        #expect(stats.timeUnderway == 3600)
        #expect(stats.timeUnderEngine == 0)
        #expect(stats.timeUnderSail == 3600)
        #expect(abs(try #require(stats.averageSpeed) - 2) < 1e-9)
        #expect(abs(try #require(stats.maxSpeed) - 2) < 1e-9)
        #expect(stats.nightsAtSea == 0)
        #expect(stats.daysRuns.count == 1)
        #expect(stats.daysRuns.first?.start == day0 - 12 * 3600, "the noon before")
    }

    @Test func theMaxSpeedIsAWindowedBestNeverOneFix() throws {
        let start = day0 + 8 * 3600
        var fixes = steady(from: start, seconds: 600, speed: 2)
        let spike = fixes.count / 2
        let p = fixes[spike].position
        fixes[spike] = VoyageTrackPoint(
            position: VoyagePosition(
                timestamp: p.timestamp, latitude: p.latitude, longitude: p.longitude, horizontalAccuracy: 5,
                speed: 12, course: 90),
            gapBefore: nil)
        let leg = makeLeg(start: start, end: start + 600, fixes: fixes)
        let stats = VoyageStats(legs: [leg], log: [], now: 0, utcOffset: utc)
        let max = try #require(stats.maxSpeed)
        #expect(max > 2 && max < 4, "one 12 m/s fix lifts a 60 s window, not to 12")
    }

    @Test func noDistanceWhileStoppedOrAcrossACaptureGap() {
        let start = day0 + 8 * 3600
        // Stopped: 60 s apart, jittering 5 m, below 0.4 m/s.
        let stopped = (0..<10).map { i in
            point(start + Double(i) * 60, east: i.isMultiple(of: 2) ? 0 : 5, speed: 0.1)
        }
        var stats = VoyageStats(
            legs: [makeLeg(start: start, end: start + 600, fixes: stopped)], log: [], now: 0, utcOffset: utc)
        #expect(stats.distance == 0)

        // Two moving fixes either side of a capture gap: no distance between them.
        let gap = VoyageGap(start: start + 10, end: start + 600)
        let moving = [
            point(start, east: 0, speed: 2), point(start + 8, east: 16, speed: 2),
            VoyageTrackPoint(position: point(start + 600, east: 5000, speed: 2).position, gapBefore: gap),
            point(start + 608, east: 5016, speed: 2),
        ]
        let leg = makeLeg(start: start, end: start + 608, fixes: moving)
        stats = VoyageStats(legs: [leg], log: [], now: 0, utcOffset: utc)
        #expect(abs(stats.distance - 32) < 0.5)
        #expect(abs((stats.averageSpeed ?? 0) - 2) < 1e-9)
    }

    @Test func engineTimeComesFromTheLogWithinTheLegs() {
        let start = day0 + 8 * 3600
        let legs = [
            makeLeg(start: start, end: start + 3600, fixes: []),
            makeLeg(start: start + 7200, end: nil, fixes: []),
        ]
        let log = [
            VoyageLogEntry(time: start - 600, kind: .engineOn),  // before the leg: counts from its start
            VoyageLogEntry(time: start + 600, fields: VoyageLogFields(engineOn: false), kind: .engineOff),
            VoyageLogEntry(time: start + 1800, text: "Reefed"),
            VoyageLogEntry(time: start + 3000, fields: VoyageLogFields(engineOn: true)),  // typed
            VoyageLogEntry(time: start + 7800, kind: .engineOff),
        ]
        // The second leg is active until `now`.
        let stats = VoyageStats(legs: legs, log: log, now: start + 9000, utcOffset: utc)
        #expect(stats.timeUnderway == 3600 + 1800)
        // 600 s + the last 600 s of leg 1 + 600 s of leg 2.
        #expect(stats.timeUnderEngine == 1800)
        #expect(stats.timeUnderSail == 3600)
    }

    @Test func daysRunsAreNoonToNoonInLocalTimeAndNightsCountMidnights() throws {
        // UTC+2: local noon is 10:00 UTC, local midnight 22:00 UTC.
        let plus2: (TimeInterval) -> TimeInterval = { _ in 7200 }
        let start = day0 + 9.5 * 3600  // 11:30 local
        let end = start + 26 * 3600  // 13:30 local the next day
        let leg = makeLeg(start: start, end: end, fixes: steady(from: start, seconds: 26 * 3600, speed: 2))
        let stats = VoyageStats(legs: [leg], log: [], now: 0, utcOffset: plus2)
        #expect(stats.nightsAtSea == 1)
        let runs = stats.daysRuns
        #expect(runs.count == 3)
        #expect(runs.map(\.start) == [day0 - 14 * 3600, day0 + 10 * 3600, day0 + 34 * 3600])
        // 30 minutes, 24 hours and 1.5 hours at 2 m/s.
        #expect(abs(runs[0].distance - 3600) < 20)
        #expect(abs(runs[1].distance - 172_800) < 400)
        #expect(abs(runs[2].distance - 10_800) < 40)
        #expect(abs(runs.map(\.distance).reduce(0, +) - stats.distance) < 1e-6)
    }

    /// Review of #394: an offset that goes back near noon put the local end before the
    /// local start, and building the day range trapped.
    @Test func anOffsetThatGoesBackNearNoonDoesNotCrash() {
        let change = day0 + 11.5 * 3600
        let offset: (TimeInterval) -> TimeInterval = { $0 < change ? 3600 : 0 }
        let start = day0 + 11.25 * 3600  // 12:15 local
        let end = day0 + 11.75 * 3600  // 11:45 local
        let fixes = [
            point(start, east: 0, speed: 2), point(start + 900, east: 1800, speed: 2), point(end, east: 3600, speed: 2),
        ]
        let leg = makeLeg(start: start, end: end, fixes: fixes)
        let stats = VoyageStats(legs: [leg], log: [], now: 0, utcOffset: offset)
        #expect(stats.timeUnderway == 1800)
        #expect(abs(stats.daysRuns.map(\.distance).reduce(0, +) - stats.distance) < 1e-6)
        #expect(stats.nightsAtSea == 0)
    }

    /// Review of #394: an offset that jumps forward at midnight counted a night before the
    /// date changed.
    @Test func anOffsetThatJumpsAtMidnightCountsNoNightBeforeIt() {
        let midnight = day0 + 86_400
        let offset: (TimeInterval) -> TimeInterval = { $0 < midnight ? 0 : 3600 }
        let evening = makeLeg(start: midnight - 2 * 3600, end: midnight - 1800, fixes: [])
        #expect(VoyageStats(legs: [evening], log: [], now: 0, utcOffset: offset).nightsAtSea == 0)
        let overnight = makeLeg(start: midnight - 2 * 3600, end: midnight + 3600, fixes: [])
        #expect(VoyageStats(legs: [overnight], log: [], now: 0, utcOffset: offset).nightsAtSea == 1)
        // Two legs in the same night count it once; a leg ending at midnight hasn't passed it.
        let first = makeLeg(start: midnight - 3600, end: midnight + 600, fixes: [])
        let second = makeLeg(start: midnight + 1200, end: midnight + 7200, fixes: [])
        #expect(VoyageStats(legs: [first, second], log: [], now: 0, utcOffset: utc).nightsAtSea == 1)
        let toMidnight = makeLeg(start: midnight - 3600, end: midnight, fixes: [])
        #expect(VoyageStats(legs: [toMidnight], log: [], now: 0, utcOffset: utc).nightsAtSea == 0)
    }

    /// Re-check of #394: an offset that changes exactly at a leg's excluded end applied to
    /// the leg, so a leg ending at midnight counted a night and one ending at noon gave
    /// distance to the next day.
    @Test func anOffsetThatChangesAtTheEndDoesNotApplyToTheLeg() {
        let midnight = day0 + 86_400
        let atMidnight: (TimeInterval) -> TimeInterval = { $0 < midnight ? 0 : 3600 }
        let toMidnight = makeLeg(start: midnight - 2 * 3600, end: midnight, fixes: [])
        #expect(VoyageStats(legs: [toMidnight], log: [], now: 0, utcOffset: atMidnight).nightsAtSea == 0)
        // Re-check of #394: a change within the leg's last second still applies to it.
        let change = midnight - 1800
        let atHalfPast: (TimeInterval) -> TimeInterval = { $0 < change ? 0 : 3600 }
        let pastTheChange = makeLeg(start: midnight - 2 * 3600, end: change + 0.5, fixes: [])
        #expect(VoyageStats(legs: [pastTheChange], log: [], now: 0, utcOffset: atHalfPast).nightsAtSea == 1)
        let toTheChange = makeLeg(start: midnight - 2 * 3600, end: change, fixes: [])
        #expect(VoyageStats(legs: [toTheChange], log: [], now: 0, utcOffset: atHalfPast).nightsAtSea == 0)

        let noon = day0 + 12 * 3600
        let atNoon: (TimeInterval) -> TimeInterval = { $0 < noon ? 0 : 3600 }
        let start = noon - 3600
        let fixes = stride(from: 0.0, through: 3600, by: 60).map { point(start + $0, east: 2 * $0, speed: 2) }
        let stats = VoyageStats(
            legs: [makeLeg(start: start, end: noon, fixes: fixes)], log: [], now: 0, utcOffset: atNoon)
        #expect(stats.daysRuns.count == 1)
        #expect(stats.daysRuns.first?.start == day0 - 12 * 3600)
        #expect(abs((stats.daysRuns.first?.distance ?? 0) - stats.distance) < 1e-6)
    }

    /// Review of #394: fixes a minute apart while stopped (no capture gap) had no max speed.
    @Test func fixesAMinuteApartStillHaveAMaxSpeed() throws {
        let start = day0 + 8 * 3600
        let fixes = [point(start, east: 0, speed: 0.2), point(start + 61, east: 0, speed: 0.2)]
        let stats = VoyageStats(
            legs: [makeLeg(start: start, end: start + 61, fixes: fixes)], log: [], now: 0, utcOffset: utc)
        #expect(abs(try #require(stats.averageSpeed) - 0.2) < 1e-9)
        #expect(abs(try #require(stats.maxSpeed) - 0.2) < 1e-9)
    }

    /// Review of #394: a leg ending exactly at noon had an empty day's run after it.
    @Test func aLegEndingAtNoonHasNoDayAfterIt() {
        let start = day0 + 11 * 3600
        let leg = makeLeg(start: start, end: day0 + 12 * 3600, fixes: steady(from: start, seconds: 3600, speed: 2))
        let stats = VoyageStats(legs: [leg], log: [], now: 0, utcOffset: utc)
        #expect(stats.daysRuns.count == 1)
        #expect(stats.daysRuns.first?.start == day0 - 12 * 3600)
        #expect(abs((stats.daysRuns.first?.distance ?? 0) - stats.distance) < 1e-6)
    }

    @Test func anEmptyVoyageHasNoSpeeds() {
        let stats = VoyageStats(legs: [], log: [], now: day0, utcOffset: utc)
        #expect(stats == VoyageStats())
        #expect(stats.averageSpeed == nil)
        #expect(stats.maxSpeed == nil)
    }

    private func steady(from start: Double, seconds: Double, speed: Double) -> [VoyageTrackPoint] {
        stride(from: 0.0, through: seconds, by: 8).map { point(start + $0, east: speed * $0, speed: speed) }
    }

    private func point(_ time: Double, east: Double, speed: Double) -> VoyageTrackPoint {
        let p = Geo.destination(lat: 0, lon: 0, bearing: 90, distance: east)
        return VoyageTrackPoint(
            position: VoyagePosition(
                timestamp: time, latitude: p.lat, longitude: p.lon, horizontalAccuracy: 5, speed: speed, course: 90),
            gapBefore: nil)
    }

    private func makeLeg(start: Double, end: Double?, fixes: [VoyageTrackPoint]) -> VoyageStats.Leg {
        VoyageStats.Leg(leg: VoyageLeg(id: UUID(), startedAt: start, endedAt: end, endingGap: nil), track: fixes)
    }
}
