import Foundation
import Testing

@testable import WaterKit

struct AnchorAlarmTests {
    private let anchor = AnchorAlarm.Point(latitude: 0, longitude: 179.9999)!

    private func fix(_ time: Double, _ distance: Double, accuracy: Double? = 5) -> GPSFix {
        let point = Geo.destination(lat: anchor.latitude, lon: anchor.longitude, bearing: 90, distance: distance)
        return GPSFix(t: time, latitude: point.lat, longitude: point.lon, horizontalAccuracy: accuracy)
    }

    @Test func readingLooksBackAcrossAntimeridian() throws {
        let alarm = try #require(AnchorAlarm(anchor: anchor, radius: 30))
        let sample = fix(0, 40)
        let boat = try #require(AnchorAlarm.Point(latitude: sample.latitude, longitude: sample.longitude))
        #expect(boat.longitude < 0)
        let reading = alarm.reading(at: boat)
        #expect(abs(reading.distance - 40) < 0.001)
        #expect(abs(try #require(reading.bearing) - 270) < 0.001)
        #expect(alarm.reading(at: anchor).bearing == nil)
        #expect(AnchorAlarm(anchor: anchor, radius: .nan) == nil)
        #expect(AnchorAlarm.Point(latitude: 91, longitude: 0) == nil)
    }

    @Test func threeDistinctOutsideFixesConfirmDriftWithoutAMinimumDuration() throws {
        var alarm = try #require(AnchorAlarm(anchor: anchor, radius: 30))
        #expect(alarm.ingest(fix(0, 50)) == false)
        #expect(alarm.ingest(fix(1, 50)) == false)
        #expect(alarm.ingest(fix(1, 50)) == false)
        #expect(alarm.ingest(fix(0.5, 50)) == false)
        #expect(alarm.ingest(fix(2, 50)) == true)
    }

    @Test func stopSnoozesOnlyWhenDriftRemainsConfirmed() throws {
        var alarm = try #require(AnchorAlarm(anchor: anchor, radius: 30))
        for time in 0...2 { alarm.ingest(fix(Double(time), 50)) }
        #expect(alarm.snoozeDeadline(afterStopAt: 4) == 124)
        alarm.ingest(fix(10, 33))
        #expect(alarm.snoozeDeadline(afterStopAt: 10) == 130)
        alarm.ingest(fix(11, 28, accuracy: 1))
        #expect(alarm.snoozeDeadline(afterStopAt: 12) == nil)
        #expect(alarm.ingest(fix(13, 50)) == false)
        #expect(alarm.ingest(fix(14, 50)) == false)
        #expect(alarm.ingest(fix(15, 50)) == true)
    }

    @Test(arguments: [5.0, 15.0, 30.0, 60.0])
    func sustainedDriftWorksWithSparseFixes(interval: Double) throws {
        var alarm = try #require(AnchorAlarm(anchor: anchor, radius: 30))
        #expect(alarm.ingest(fix(0, 50)) == false)
        #expect(alarm.ingest(fix(interval, 50)) == false)
        #expect(alarm.ingest(fix(2 * interval, 50)) == true)
    }

    @Test func threeOptimisticFixesNearTheBoundaryDoNotConfirmDrift() throws {
        var alarm = try #require(AnchorAlarm(anchor: anchor, radius: 10))
        for time in [0.0, 150, 300] {
            // Beyond the radius, so it no longer renews the GPS backup either.
            #expect(alarm.assess(fix(time, 12, accuracy: 1)) == .uncertainBeyondRadius)
        }
        #expect(!alarm.isDrifting)
    }

    @Test func usableFixOverlappingTheBoundaryPreservesEvidence() throws {
        var alarm = try #require(AnchorAlarm(anchor: anchor, radius: 30))
        #expect(alarm.ingest(fix(0, 50)) == false)
        #expect(alarm.ingest(fix(5, 50)) == false)
        #expect(alarm.ingest(fix(11, 33)) == false)
        #expect(alarm.ingest(fix(12, 50)) == true)
    }

    @Test(arguments: [26.0, -1.0, nil] as [Double?])
    func weakFixesDoNotHideSustainedDrift(accuracy: Double?) throws {
        var alarm = try #require(AnchorAlarm(anchor: anchor, radius: 30))
        #expect(alarm.ingest(fix(0, 50)) == false)
        #expect(alarm.ingest(fix(3, 300, accuracy: accuracy)) == false)
        #expect(alarm.ingest(fix(5, 50)) == false)
        #expect(alarm.ingest(fix(8, 300, accuracy: accuracy)) == false)
        #expect(alarm.ingest(fix(10, 50)) == true)
    }

    @Test(arguments: [(60.0, [120.0]), (150.0, [])] as [(Double, [Double])])
    func sparseOutsideFixesNeverPostponeTheWatchdog(interval: Double, alerts: [Double]) throws {
        var alarm = try #require(AnchorAlarm(anchor: anchor, radius: 10))
        var loss = AnchorGPSLoss()
        loss.arm(at: 0)
        let original = try #require(loss.request)
        var alertTimes: [Double] = []
        for index in 0...24 {
            let time = Double(index) * interval
            let assessment = alarm.assess(fix(time, 111, accuracy: 5))
            if assessment == .driftConfirmed { alertTimes.append(time) }
            loss.recordFix(at: time, assessment: assessment)
            #expect(loss.request == original)
        }
        // Fixes 150 s apart are no evidence of persistent drift; the GPS backup, which
        // they never renew, sounds at 120 s instead.
        #expect(alertTimes == alerts)
        #expect(original.deadline == 120)
    }

    /// Review regression: three outside fixes minutes apart, with no confidently inside
    /// fix between them, confirmed drift from stale evidence.
    @Test func outsideEvidenceLapsesAcrossLongGaps() throws {
        var alarm = try #require(AnchorAlarm(anchor: anchor, radius: 40))
        #expect(alarm.assess(fix(0, 48, accuracy: 2)) == .outside)
        #expect(alarm.assess(fix(90, 48, accuracy: 2)) == .outside)
        #expect(alarm.assess(fix(200, 48, accuracy: 2)) == .outside)
        #expect(!alarm.isDrifting)
        // Three within the gap of each other do confirm, crossing fixes between them or not.
        #expect(alarm.assess(fix(230, 44, accuracy: 2)) == .uncertainBeyondRadius)
        #expect(alarm.assess(fix(259, 48, accuracy: 2)) == .outside)
        #expect(alarm.assess(fix(318, 48, accuracy: 2)) == .driftConfirmed)
        #expect(alarm.isDrifting)
    }

    /// Review regression: near the boundary the alarm could never confirm drift, yet the
    /// fixes kept renewing the GPS backup, so a boat dragging just past the radius was
    /// never alerted. A fix beyond the radius whose accuracy crosses it keeps the evidence
    /// and leaves the backup due.
    @Test(arguments: [(43.0, 1.0), (50.0, 20.0)])
    func sustainedAmbiguityBeyondTheRadiusLetsTheBackupSound(distance: Double, accuracy: Double) throws {
        var alarm = try #require(AnchorAlarm(anchor: anchor, radius: 40))
        var loss = AnchorGPSLoss()
        loss.arm(at: 0)
        let original = try #require(loss.request)
        for second in stride(from: 1.0, through: 600, by: 1) {
            let assessment = alarm.assess(fix(second, distance, accuracy: accuracy))
            #expect(assessment == .uncertainBeyondRadius)
            loss.recordFix(at: second, assessment: assessment)
        }
        #expect(loss.request == original)
        #expect(!alarm.isDrifting)
    }

    /// Review re-check: a boat at 43 m from a 40 m circle reporting 39 m ±10 m and
    /// 44 m ±10 m in turn. Neither confirms drift, so the within-radius fixes must not
    /// keep renewing the backup either; only a confidently inside fix restores renewal.
    @Test func alternatingEdgeFixesDoNotKeepTheBackupQuiet() throws {
        var alarm = try #require(AnchorAlarm(anchor: anchor, radius: 40))
        var loss = AnchorGPSLoss()
        loss.arm(at: 0)
        let original = try #require(loss.request)
        #expect(alarm.assess(fix(1, 44, accuracy: 10)) == .uncertainBeyondRadius)
        for second in stride(from: 2.0, through: 600, by: 1) {
            let distance = second.truncatingRemainder(dividingBy: 2) == 0 ? 39.0 : 44.0
            let assessment = alarm.assess(fix(second, distance, accuracy: 10))
            #expect(assessment == .uncertainBeyondRadius)
            loss.recordFix(at: second, assessment: assessment)
        }
        #expect(loss.request == original)
        #expect(!alarm.isDrifting)

        #expect(alarm.assess(fix(601, 25, accuracy: 5)) == .withinOrUncertain)
        #expect(alarm.assess(fix(602, 39, accuracy: 10)) == .withinOrUncertain)
    }

    @Test func crossingFixWithinTheRadiusRenewsTheBackup() throws {
        var alarm = try #require(AnchorAlarm(anchor: anchor, radius: 40))
        var loss = AnchorGPSLoss()
        loss.arm(at: 0)
        let assessment = alarm.assess(fix(10, 38, accuracy: 5))
        #expect(assessment == .withinOrUncertain)
        loss.recordFix(at: 10, assessment: assessment)
        #expect(loss.request?.deadline == 160)
    }

    @Test func placementUsesTheAlarmsOwnMargin() throws {
        let alarm = try #require(AnchorAlarm(anchor: anchor, radius: 40))
        func place(_ distance: Double, _ accuracy: Double?) -> AnchorAlarm.Placement? {
            let point = Geo.destination(lat: anchor.latitude, lon: anchor.longitude, bearing: 90, distance: distance)
            return alarm.placement(
                at: try! #require(AnchorAlarm.Point(latitude: point.lat, longitude: point.lon)), accuracy: accuracy)
        }
        #expect(place(30, 5) == .inside)
        #expect(place(38, 5) == .edgeInside)
        #expect(place(43, 1) == .edgeOutside)  // 43 − max(1, 5) = 38: not confidently outside
        #expect(place(46, 1) == .outside)
        #expect(place(66, 25) == .outside)
        #expect(place(66, 26) == nil)
        #expect(place(66, nil) == nil)
        #expect(place(66, -1) == nil)
    }

    @Test func alertNowMakesTheBackupDueAndRenewsAfterwards() throws {
        var loss = AnchorGPSLoss()
        loss.alertNow(at: 5)
        #expect(loss.request == nil)
        loss.arm(at: 0)
        loss.recordFix(at: 10, assessment: .withinOrUncertain)
        loss.alertNow(at: 20)
        #expect(loss.request?.deadline == 20)
        loss.recordFix(at: 21, assessment: .withinOrUncertain)
        #expect(loss.request?.deadline == 171)
    }

    @Test func confidentlyInsideFixAfterGPSLossResetsEvidence() throws {
        var alarm = try #require(AnchorAlarm(anchor: anchor, radius: 30))
        #expect(alarm.ingest(fix(0, 50)) == false)
        #expect(alarm.ingest(fix(5, 50)) == false)
        #expect(alarm.ingest(fix(30, 55, accuracy: 40)) == false)
        #expect(alarm.ingest(fix(600, 20)) == false)
        #expect(alarm.ingest(fix(605, 50)) == false)
        #expect(alarm.ingest(fix(610, 50)) == false)
        #expect(alarm.ingest(fix(615, 50)) == true)
    }

    @Test func hoursOfSwingAndIsolatedJumpsStayQuiet() throws {
        var alarm = try #require(AnchorAlarm(anchor: anchor, radius: 30))
        for second in 0..<(12 * 3600) {
            let distance = second.isMultiple(of: 67) ? 55 : 24 + 6 * sin(Double(second) / 23)
            if alarm.ingest(fix(Double(second), distance)) {
                Issue.record("Unexpected drift at second \(second)")
                return
            }
        }
        #expect(!alarm.isDrifting)
    }
}
