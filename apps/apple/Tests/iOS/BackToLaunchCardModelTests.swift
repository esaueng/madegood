import Foundation
import Observation
import WaterKit
import XCTest

@testable import MadeGood

/// The iPhone's Back to launch card model: freshness of mirrored readings, which fails
/// stale (re-check regressions on #268).
@MainActor
final class BackToLaunchCardModelTests: XCTestCase {
    /// The phone's wall and monotonic clocks, moved by hand; the model's ticker moves both by
    /// a second per tick. `setWall` changes only the wall clock, as the user or the network can.
    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var date = Date(timeIntervalSince1970: 1_000_000)
        private var running: TimeInterval = 0
        private let base = ContinuousClock.now
        var now: Date { lock.withLock { date } }
        var uptime: ContinuousClock.Instant { lock.withLock { base.advanced(by: .milliseconds(Int(running * 1000))) } }
        func advance(_ seconds: TimeInterval) {
            lock.withLock {
                date += seconds
                running += seconds
            }
        }
        func setWall(by seconds: TimeInterval) { lock.withLock { date += seconds } }
        var elapsed: TimeInterval { lock.withLock { running } }
    }

    private func readings(distance: Double = 2400, atLaunch: Bool = false, fixAge: Double = 1) -> BackToLaunchReadings {
        let estimate = ReturnToLaunch.Estimate(
            t: 1200, distance: distance, isAtLaunch: atLaunch, bearing: atLaunch ? nil : 270,
            arrow: atLaunch ? nil : 270, isCourseRelative: false, speedTowardLaunch: nil, returnSpeed: 1.6,
            basis: .outbound, timeHome: atLaunch ? 0 : 1500, isObserved: true)
        return BackToLaunchReadings(estimate, elapsed: 1200 + fixAge)
    }

    private func model(_ clock: Clock, ticks: Bool = false) -> BackToLaunchCardModel {
        BackToLaunchCardModel(
            now: { clock.now },
            uptime: { clock.uptime },
            sleep: { interval in
                if ticks {
                    XCTAssertEqual(interval, .seconds(1))
                    if clock.elapsed < 10 {
                        clock.advance(1)
                        return
                    }
                    // Park at the boundary until stop() cancels the ticker.
                }
                try? await Task.sleep(for: .seconds(3600))
            })
    }

    /// Packets stop: with no new snapshot the card turns "Position not current" once the
    /// fix (1 s old when sent) is more than 10 s old, by the model's own once-a-second check.
    func testMirroredCardGoesStaleWhenPacketsStop() async {
        let clock = Clock()
        let model = model(clock, ticks: true)
        defer { model.stop() }
        model.update(.init(session: UUID(), readings: readings(fixAge: 1), mirrorSequence: 7))
        XCTAssertNotNil(model.card.launch)
        let checked = expectation(description: "The card changed at the freshness boundary")
        withObservationTracking {
            _ = model.card
        } onChange: {
            XCTAssertEqual(clock.elapsed, 10)
            checked.fulfill()
        }
        let result = await XCTWaiter.fulfillment(of: [checked], timeout: 5)
        XCTAssertEqual(result, .completed)
        XCTAssertTrue(model.card.isStale, "no tick made the card stale; clock at \(clock.elapsed) s")
        XCTAssertNil(model.card.launch)
        XCTAssertEqual(clock.elapsed, 10)
    }

    /// The same at an exact time: fresh at 9 s after receipt, stale at 10 s.
    func testFreshnessBoundary() {
        let clock = Clock()
        let model = model(clock)
        defer { model.stop() }
        model.update(.init(session: UUID(), readings: readings(fixAge: 1), mirrorSequence: 1))
        clock.advance(9)
        model.tick()
        XCTAssertFalse(model.card.isStale)
        clock.advance(1)
        model.tick()
        XCTAssertTrue(model.card.isStale)
        // A new snapshot (a new sequence) is current again.
        model.update(.init(session: UUID(), readings: readings(fixAge: 1), mirrorSequence: 2))
        XCTAssertFalse(model.card.isStale)
    }

    /// One mirrored snapshot of `session`, received now: sent `delay` s ago by the phone's
    /// clock, stamped by a watch clock `watchAhead` s ahead of the phone's (negative:
    /// behind), with a fix 1 s old when sent.
    private func send(
        _ model: BackToLaunchCardModel, _ clock: Clock, session: UUID, sequence: UInt64, delay: TimeInterval = 0,
        watchAhead: TimeInterval = 0
    ) {
        model.update(
            .init(
                session: session, readings: readings(fixAge: 1), mirrorSequence: sequence,
                sentAt: clock.now - delay + watchAhead))
    }

    /// Re-check 4 regression (#268): a session's first packet 30 s late. The clock-offset
    /// estimator took the first packet as the fastest, so it looked 1 s old: a bearing and a
    /// time home for a boat that may be anywhere. By the phone's clock less `sentAt` it is
    /// 31 s old: stale at once.
    func testALateFirstPacketIsStale() {
        for delay in [30.0, 15.0] {
            let clock = Clock()
            let model = model(clock)
            defer { model.stop() }
            send(model, clock, session: UUID(), sequence: 1, delay: delay)
            XCTAssertTrue(model.card.isStale, "first packet \(delay) s late")
            XCTAssertNil(model.card.launch, "first packet \(delay) s late")
        }
    }

    /// A late packet after prompt ones is stale too, and the next prompt one is current.
    func testALatePacketMidSessionIsStale() {
        let clock = Clock()
        let model = model(clock)
        defer { model.stop() }
        let session = UUID()
        send(model, clock, session: session, sequence: 1)
        XCTAssertFalse(model.card.isStale)
        clock.advance(5)
        send(model, clock, session: session, sequence: 2, delay: 15)
        XCTAssertTrue(model.card.isStale)
        clock.advance(1)
        send(model, clock, session: session, sequence: 3)
        XCTAssertFalse(model.card.isStale)
    }

    /// The watch 8 s ahead, packets on time: the phone's clock less `sentAt` is negative, so
    /// the age is the time since receipt. Current until the fix is 10 s old, stale after.
    func testWatchAheadAgesFromReceipt() {
        let clock = Clock()
        let model = model(clock)
        defer { model.stop() }
        send(model, clock, session: UUID(), sequence: 1, watchAhead: 8)
        XCTAssertFalse(model.card.isStale)
        XCTAssertNotNil(model.card.launch)
        clock.advance(9)
        model.tick()
        XCTAssertFalse(model.card.isStale)
        clock.advance(1)
        model.tick()
        XCTAssertTrue(model.card.isStale)
    }

    /// The watch 12 s behind, packets on time: each looks 12 s old by the phone's clock, so
    /// the card fails stale rather than trusting a reading it cannot date.
    func testWatchBehindFailsStale() {
        let clock = Clock()
        let model = model(clock)
        defer { model.stop() }
        send(model, clock, session: UUID(), sequence: 1, watchAhead: -12)
        XCTAssertTrue(model.card.isStale)
        XCTAssertNil(model.card.launch)
        // A watch 4 s behind still shows, aged by its clock rather than by receipt: the fix
        // (1 s old) plus 4 s, so the card goes stale 6 s after receipt, not 10 s.
        let other = self.model(clock)
        defer { other.stop() }
        send(other, clock, session: UUID(), sequence: 1, watchAhead: -4)
        XCTAssertFalse(other.card.isStale)
        clock.advance(5)
        other.tick()
        XCTAssertFalse(other.card.isStale)
        clock.advance(1)
        other.tick()
        XCTAssertTrue(other.card.isStale)
    }

    /// A new session whose sequence restarts at the old one's number is a new snapshot: its
    /// time since receipt starts at its own receipt, checked a few seconds after it, not at
    /// the old session's.
    func testANewSessionWithTheSameSequenceIsReceivedAfresh() {
        let clock = Clock()
        let model = model(clock)
        defer { model.stop() }
        send(model, clock, session: UUID(), sequence: 1)
        clock.advance(9)
        send(model, clock, session: UUID(), sequence: 1)
        XCTAssertFalse(model.card.isStale)
        clock.advance(5)
        model.tick()
        XCTAssertFalse(model.card.isStale, "aged from the old session's receipt")
        XCTAssertNotNil(model.card.launch)
    }

    /// Re-check 5 regression (#268): the card stamped receipt when it first saw a snapshot.
    /// One the phone accepted while the Record view was closed, opened 11 s later with the
    /// watch 15 s ahead, looked 0 s old: an old bearing and time home shown as current. Its
    /// age counts from the receiver's stamp: 11 s plus the fix's 1 s, stale.
    func testASnapshotAgesFromItsArrivalNotFromWhenTheCardFirstSeesIt() {
        let clock = Clock()
        let arrived = clock.uptime
        let sentAt = clock.now + 15
        clock.advance(11)
        let model = model(clock)
        defer { model.stop() }
        model.update(
            .init(
                session: UUID(), readings: readings(fixAge: 1), mirrorSequence: 1, sentAt: sentAt,
                receivedAt: arrived, transit: 0))
        XCTAssertTrue(model.card.isStale)
        XCTAssertNil(model.card.launch)
    }

    /// Re-check 5 regression (#268): receipt age was on the wall clock, so setting the phone's
    /// clock back a minute made an 11 s old snapshot look current again (both terms negative).
    /// On the monotonic clock it stays 11 s old: stale, whatever the wall clock does.
    func testSettingThePhoneClockBackDoesNotReviveAStaleReading() {
        let clock = Clock()
        let model = model(clock)
        defer { model.stop() }
        send(model, clock, session: UUID(), sequence: 1)
        clock.advance(11)
        model.tick()
        XCTAssertTrue(model.card.isStale)
        clock.setWall(by: -60)
        model.tick()
        XCTAssertTrue(model.card.isStale)
        XCTAssertNil(model.card.launch)
        // A new snapshot is current again, by either clock.
        send(model, clock, session: UUID(), sequence: 2)
        XCTAssertFalse(model.card.isStale)
    }

    /// Re-check 6 regression (#268): a snapshot 15 s in transit with a fix 1 s old is stale
    /// (16 s). A second later the phone's clock went back 60 s, the wall-clock term fell to 0,
    /// and the fix looked 2 s old: shown again. The transit is read once, at receipt, so the
    /// reading stays 17 s old.
    func testSettingThePhoneClockBackAfterALateSnapshotKeepsItStale() {
        let clock = Clock()
        let model = model(clock)
        defer { model.stop() }
        send(model, clock, session: UUID(), sequence: 1, delay: 15)
        XCTAssertTrue(model.card.isStale)
        clock.advance(1)
        clock.setWall(by: -60)
        model.tick()
        XCTAssertTrue(model.card.isStale)
        XCTAssertNil(model.card.launch)
    }

    /// The wall clock is not read after receipt either way: setting it forward a minute does
    /// not by itself make a current reading stale. It goes stale on the monotonic clock: a
    /// prompt snapshot with a 1 s fix, 9 s after receipt.
    func testSettingThePhoneClockForwardDoesNotAgeACurrentReading() {
        let clock = Clock()
        let model = model(clock)
        defer { model.stop() }
        send(model, clock, session: UUID(), sequence: 1)
        clock.advance(1)
        clock.setWall(by: 60)
        model.tick()
        XCTAssertFalse(model.card.isStale)
        XCTAssertNotNil(model.card.launch)
        clock.advance(8)
        model.tick()
        XCTAssertFalse(model.card.isStale)
        clock.advance(1)
        model.tick()
        XCTAssertTrue(model.card.isStale)
    }

    /// This phone's own recording is never aged here: the recorder blanks a stale reading.
    func testLocalReadingsAreNotAged() {
        let clock = Clock()
        let model = model(clock)
        defer { model.stop() }
        model.update(.init(session: UUID(), readings: readings(), mirrorSequence: nil))
        clock.advance(60)
        model.tick()
        XCTAssertNotNil(model.card.launch)
    }
}
