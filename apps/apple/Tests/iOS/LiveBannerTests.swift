import Foundation
import SwiftUI
import WaterKit
import XCTest

@testable import MadeGood

/// The live screens' visible counterpart to cue haptics (design review CUE-1, CUE-7, X-2,
/// TGT-5, X-14; docs/metrics.md, "On screen"): banner text and triggers, which banner wins,
/// the cue status, and the target cue's metric.
@MainActor
final class LiveBannerTests: XCTestCase {
    private let knots = LiveDisplay(speed: .knots, distance: .nauticalMiles)
    private let metric = LiveDisplay(speed: .kilometresPerHour, distance: .metric)

    private func callout(_ number: Int, top: Double, best2s: Bool = false, best10s: Bool = false) -> RunCallout {
        let run = SpeedRun(
            start: 0, end: 30, top: SpeedBest(speed: top, range: 0...2),
            best10s: SpeedBest(speed: top * 0.9, range: 0...10))
        return RunCallout(
            number: number, run: run, sessionBest10s: top * 0.9, isNewBest2s: best2s, isNewBest10s: best10s)
    }

    // MARK: Banner text

    func testDistanceAlertBannerCarriesAMutedNoteAndAnnouncesWhenNotSpoken() {
        let spoken = LiveBanner.distanceAlert(.init(id: 1, distance: 1_000, cue: .spoken), display: metric)
        XCTAssertEqual(spoken.text, "Passed 1.00 km")
        XCTAssertEqual(spoken.systemImage, "ruler")
        XCTAssertNil(spoken.note)
        XCTAssertEqual(spoken.accessibilityLabel, "Distance alert, 1.00 km")
        XCTAssertEqual(spoken.accessibilityIdentifier, "distanceAlert.banner")
        XCTAssertFalse(spoken.announces, "the cue already said it")

        let muted = LiveBanner.distanceAlert(.init(id: 2, distance: 1_000, cue: .muted(.waterLock)), display: metric)
        XCTAssertEqual(muted.note, "Cue muted: water lock")
        XCTAssertEqual(muted.accessibilityLabel, "Distance alert, 1.00 km. Cue muted: water lock")
        XCTAssertTrue(muted.announces)
        XCTAssertNotEqual(spoken.id, muted.id)
    }

    func testStopConfirmationCannotCancelAtTheGunOrCancelAnotherTimer() {
        let timer = SessionController.Countdown(
            sport: .sailing, timer: StartCountdown(duration: 60, startingAt: 100), canSync: true)
        XCTAssertTrue(timer.canStop(requestedID: timer.id, at: 159.99))
        XCTAssertFalse(timer.canStop(requestedID: timer.id, at: 160))
        XCTAssertFalse(timer.canStop(requestedID: timer.id, at: 160.01))
        XCTAssertFalse(timer.canStop(requestedID: UUID(), at: 150))
    }

    func testDropPinIsDistinctFromStartLinePinAndManOverboard() {
        XCTAssertEqual(ActionButtonAction.mark.title, "Drop pin")
        XCTAssertNotEqual(ActionButtonAction.mark.title, ActionButtonAction.manOverboard.title)
    }

    func testMutedMultiRunBestFitsTheLargeTextFeedbackSlot() throws {
        let banner = try XCTUnwrap(LiveBanner.runs(
            .init(id: 1, callouts: [callout(6, top: 12.9, best2s: true), callout(7, top: 12)],
                  cue: .muted(.waterLock)), display: knots))
        XCTAssertEqual(banner.reading.compactRunTitle, "Runs")
        XCTAssertEqual(banner.reading.runWithoutPrefix, "Runs 6 and 7 · 25.1 kn")
        XCTAssertTrue(banner.accessibilityLabel.contains("Cue muted: water lock"))
        for (size, width) in [(DynamicTypeSize.large, 190.0), (.xxxLarge, 155.0), (.accessibility2, 340.0)] {
            let font = (size.isAccessibilitySize ? Font.caption : .subheadline).weight(.semibold)
            let slot = DistanceAlertBanner.feedbackSpace(spoken: true).font(font).frame(width: width)
            let height = try XCTUnwrap(ImageRenderer(content: slot.background(Color.black).dynamicTypeSize(size)).cgImage).height
            let reading = banner.reading.font(font).frame(width: width).dynamicTypeSize(size)
            let image = try XCTUnwrap(ImageRenderer(content: reading).cgImage)
            XCTAssertLessThanOrEqual(image.height, height, "\(size)")
        }
    }

    func testRunBanners() throws {
        let one = try XCTUnwrap(
            LiveBanner.runs(.init(id: 1, callouts: [callout(7, top: 12.76)], cue: .spoken), display: knots))
        XCTAssertEqual(one.reading.compactRunTitle, "Run 7")
        XCTAssertEqual(one.text, "Run 7 · 24.8 kn")
        XCTAssertEqual(one.systemImage, "speedometer")
        XCTAssertEqual(one.accessibilityIdentifier, "cue.runBanner")
        XCTAssertFalse(one.announces)
        XCTAssertTrue(one.accessibilityLabel.hasPrefix("Run 7, top 24.8 knots."), one.accessibilityLabel)

        let best = try XCTUnwrap(
            LiveBanner.runs(
                .init(id: 2, callouts: [callout(8, top: 14, best2s: true)], cue: .muted(.waterLock)), display: knots))
        XCTAssertEqual(best.reading.compactRunTitle, "Run 8")
        XCTAssertEqual(best.text, "New best · Run 8 · 27.2 kn")
        XCTAssertEqual(best.systemImage, "trophy.fill")
        XCTAssertEqual(best.note, "Cue muted: water lock")
        XCTAssertTrue(best.announces)
        XCTAssertTrue(best.accessibilityLabel.hasSuffix("Cue muted: water lock"), best.accessibilityLabel)

        // Two runs at once: both numbers and the faster top, as the sentence says.
        let two = try XCTUnwrap(
            LiveBanner.runs(
                .init(id: 3, callouts: [callout(6, top: 12.9), callout(7, top: 12)], cue: .spoken), display: knots))
        XCTAssertEqual(two.text, "Runs 6 and 7 · 25.1 kn")
        let record = try XCTUnwrap(LiveBanner.runs(
            .init(id: 4, callouts: [callout(6, top: 12.9, best2s: true), callout(7, top: 12)], cue: .spoken),
            display: knots))
        XCTAssertEqual(record.text, "New best · Runs 6 and 7 · 25.1 kn")
        XCTAssertEqual(record.reading.runSpeed, "25.1 kn")
        XCTAssertEqual(record.reading.runWithoutPrefix, "Runs 6 and 7 · 25.1 kn")
        XCTAssertEqual(best.reading.runWithoutPrefix, "Run 8 · 27.2 kn")
        XCTAssertEqual(record.systemImage, "trophy.fill")

        XCTAssertNil(LiveBanner.runs(.init(id: 4, callouts: [], cue: .spoken), display: knots))
    }

    func testTargetBanners() {
        let high = LiveBanner.target(.init(id: 1, metric: .strokeRate, cue: .high, value: 63.6), display: metric)
        XCTAssertEqual(high.text, "Stroke rate high · 64 spm")
        XCTAssertEqual(high.systemImage, "arrow.up")
        XCTAssertEqual(high.accessibilityLabel, "Stroke rate, Above target, 64 strokes a minute")
        XCTAssertEqual(high.accessibilityIdentifier, "cue.targetBanner")
        XCTAssertTrue(high.announces, "a target cue has no speech")

        let low = LiveBanner.target(.init(id: 2, metric: .speed, cue: .low, value: 1.4167), display: metric)
        XCTAssertEqual(low.text, "Speed low · 5.1 km/h")
        XCTAssertEqual(low.systemImage, "arrow.down")

        let back = LiveBanner.target(.init(id: 3, metric: .strokeRate, cue: .backInRange, value: 60), display: metric)
        XCTAssertEqual(back.text, "Stroke rate on target")
        XCTAssertEqual(back.systemImage, "checkmark")
        XCTAssertEqual(back.accessibilityLabel, "Stroke rate, On target")
    }

    func testMutedCueBanner() {
        let banner = LiveBanner.mutedCue(.init(id: 1, reason: .waterLock))
        XCTAssertEqual(banner.text, "Cue muted: water lock")
        XCTAssertEqual(banner.systemImage, "speaker.slash.fill")
        XCTAssertEqual(banner.accessibilityLabel, "Spoken cue muted, water lock")
        XCTAssertEqual(CueMuteReason.manOverboard.note, "Cue muted: man overboard")
    }

    /// Review of #304 at f0b0959 (LiveCueBanner.swift:206/279): the delayed record
    /// announcement checked a copy of the safety latch SwiftUI updates later, so it could
    /// post after a safety event. A record banner posts no announcement at all; it stays an
    /// accessible element (its label), and a routine banner is still announced, politely
    /// (low priority).
    func testARecordBannerPostsNoAnnouncementAndARoutineOneDoes() async throws {
        var posted: [LiveBanner.ID] = []
        let model = LiveBannerModel(delay: .milliseconds(50)) { posted.append($0.id) }
        let alert = PersonalRecordAlert(kinds: [.speed2s], values: [.speed2s: 10])
        let record = LiveBanner.personalRecord(.init(id: 1, alert: alert), display: knots)
        XCTAssertFalse(record.announces)
        XCTAssertTrue(record.accessibilityLabel.hasPrefix("New personal best. 2 s, "), "VoiceOver can still reach it")
        model.offer(record)
        XCTAssertEqual(model.banner, record)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(posted, [], "a record banner is never announced")
        model.dismiss(record.id)
        let muted = LiveBanner.mutedCue(.init(id: 2, reason: .waterLock))
        model.offer(muted)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(posted, [muted.id], "a routine banner still is")

        let routine: [LiveBanner] = [
            LiveBanner.mutedCue(.init(id: 2, reason: .waterLock)),
            LiveBanner.distanceAlert(.init(id: 3, distance: 1_000, cue: .muted(.waterLock)), display: metric),
            try XCTUnwrap(
                LiveBanner.runs(
                    .init(id: 4, callouts: [callout(7, top: 12)], cue: .muted(.waterLock)), display: knots)),
        ]
        for banner in routine {
            XCTAssertEqual(
                LiveBanner.announcement(for: banner).accessibilitySpeechAnnouncementPriority, .low, banner.id)
        }
    }

    /// Review of #304 at 4e19165 (LiveCueBanner.swift:192/229): a record banner offered just
    /// before the safety latch still showed. The latch now takes it down (and a record
    /// banner is never announced, `testARecordBannerPostsNoAnnouncementAndARoutineOneDoes`).
    func testTheSafetyLatchTakesARecordBannerDown() async throws {
        var posted: [LiveBanner.ID] = []
        let model = LiveBannerModel(delay: .milliseconds(100)) { posted.append($0.id) }
        let record = LiveBanner.personalRecord(
            .init(id: 1, alert: PersonalRecordAlert(kinds: [.speed2s], values: [.speed2s: 10])), display: knots)
        model.offer(record)
        XCTAssertEqual(model.banner, record)
        // Within the announcement delay, a safety event latches the recording.
        model.setRecordsSilenced(true)
        XCTAssertNil(model.banner)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(posted, [])
        // No record banner shows while latched; others still do, and are announced.
        model.offer(record)
        XCTAssertNil(model.banner)
        let muted = LiveBanner.mutedCue(.init(id: 2, reason: .waterLock))
        model.offer(muted)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(model.banner, muted)
        XCTAssertEqual(posted, [muted.id])
        // A routine banner stays up when the latch sets.
        model.setRecordsSilenced(true)
        XCTAssertEqual(model.banner, muted)
    }

    func testStartWarningOnlyRevealsACueThatIsStillCurrent() {
        let model = LiveBannerModel(post: { _ in })
        let cue = LiveBanner.mutedCue(.init(id: 2, reason: .waterLock))
        model.offer(cue)
        XCTAssertNil(model.drawn(by: nil, obscured: true))
        XCTAssertEqual(model.drawn(by: nil), cue)
        model.dismiss(cue.id)
        XCTAssertNil(model.drawn(by: nil))
    }

    func testLastRun() {
        XCTAssertNil(LastRunText(nil, display: knots))
        let run = LastRunText(
            .init(id: 1, callouts: [callout(6, top: 12.9), callout(7, top: 12.76)], cue: .spoken), display: knots)
        XCTAssertEqual(run?.text, "Last run 7 · 24.8 kn")
        XCTAssertEqual(run?.short, "Run 7 · 24.8 kn")
        XCTAssertEqual(run?.spoken, "Last run, run 7, 24.8 kn")
    }

    // MARK: Which banner shows

    func testALessImportantBannerWithinASecondIsDroppedNotQueued() {
        var slot = LiveBannerSlot()
        let start = Date(timeIntervalSince1970: 1_000)
        let distance = LiveBanner.distanceAlert(.init(id: 1, distance: 1_000), display: metric)
        let muted = LiveBanner.mutedCue(.init(id: 2, reason: .waterLock))
        let target = LiveBanner.target(.init(id: 3, metric: .speed, cue: .high, value: 3), display: metric)

        XCTAssertTrue(slot.offer(distance, at: start))
        XCTAssertFalse(slot.offer(muted, at: start.addingTimeInterval(0.5)))
        XCTAssertEqual(slot.banner, distance)
        // A second later, the newer one replaces it.
        XCTAssertTrue(slot.offer(target, at: start.addingTimeInterval(1.5)))
        XCTAssertEqual(slot.banner, target)
        // A more important one always replaces it.
        XCTAssertTrue(slot.offer(distance, at: start.addingTimeInterval(1.6)))
        XCTAssertEqual(slot.banner, distance)

        // Dismissing a banner no longer shown leaves the current one.
        slot.dismiss(target.id)
        XCTAssertEqual(slot.banner, distance)
        slot.dismiss(distance.id)
        XCTAssertNil(slot.banner)
        XCTAssertTrue(slot.offer(muted, at: start.addingTimeInterval(1.7)))
    }

    // MARK: Cue status

    func testCueStatusLabel() {
        XCTAssertEqual(LiveCueStatus.label(spokenCues: true, targets: false, muteReason: nil), "Spoken cues on")
        XCTAssertEqual(
            LiveCueStatus.label(spokenCues: true, targets: false, muteReason: .waterLock),
            "Spoken cues muted, water lock")
        XCTAssertEqual(LiveCueStatus.label(spokenCues: false, targets: true, muteReason: nil), "Targets on")
        XCTAssertEqual(
            LiveCueStatus.label(spokenCues: true, targets: true, muteReason: nil), "Spoken cues on, targets on")
    }

    // MARK: Target cue metric

    /// The metric of each cue played, for its banner: the one that left its range wins, as
    /// the haptic does.
    func testTargetCueNamesItsMetric() {
        var settings = SportSettings.standard(for: .kayak)
        settings.targetStrokeRate = TargetRange(lower: 58, upper: 64)
        settings.targetSpeed = TargetRange(lower: 2, upper: 2.5)
        var targets = LiveTargets(settings: settings, sport: .kayak)
        XCTAssertNil(targets.lastCueMetric)
        var played: [(TargetCue, LiveTargets.Metric?)] = []
        for t in 0...20 {
            if let cue = targets.update(strokeRate: 61, speed: 3, at: Double(t), active: true) {
                played.append((cue, targets.lastCueMetric))
            }
        }
        XCTAssertEqual(played.map(\.0), [.high])
        XCTAssertEqual(played.map(\.1), [.speed])
        played = []
        for t in 21...40 {
            if let cue = targets.update(strokeRate: 70, speed: 2.2, at: Double(t), active: true) {
                played.append((cue, targets.lastCueMetric))
            }
        }
        // The stroke rate's departure wins over the speed coming back.
        XCTAssertEqual(played.map(\.0), [.high])
        XCTAssertEqual(played.map(\.1), [.strokeRate])
    }
}
