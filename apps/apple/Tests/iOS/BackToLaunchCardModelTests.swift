import Foundation
import WaterKit
import XCTest

@testable import MadeGood

/// The iPhone's Back to launch card model: freshness of mirrored readings and the
/// once-per-session turnaround announcement (re-check regressions on #268).
@MainActor
final class BackToLaunchCardModelTests: XCTestCase {
    /// A clock the test moves by hand; the model's ticker moves it by a second per tick.
    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var date = Date(timeIntervalSince1970: 1_000_000)
        let start = Date(timeIntervalSince1970: 1_000_000)
        var now: Date { lock.withLock { date } }
        func advance(_ seconds: TimeInterval) { lock.withLock { date += seconds } }
        var elapsed: TimeInterval { now.timeIntervalSince(start) }
    }

    private var suites: [String] = []

    override func tearDown() async throws {
        for suite in suites { UserDefaults().removePersistentDomain(forName: suite) }
        suites = []
    }

    /// A delivery store on its own UserDefaults suite, as a relaunch would find it.
    private func store(_ suite: String? = nil) -> (TurnaroundDelivery, String) {
        let name = suite ?? "BackToLaunchCardModelTests.\(UUID().uuidString)"
        if suite == nil { suites.append(name) }
        return (TurnaroundDelivery(defaults: UserDefaults(suiteName: name)!), name)
    }

    private func readings(distance: Double = 2400, atLaunch: Bool = false, fixAge: Double = 1) -> BackToLaunchReadings {
        let estimate = ReturnToLaunch.Estimate(
            t: 1200, distance: distance, isAtLaunch: atLaunch, bearing: atLaunch ? nil : 270,
            arrow: atLaunch ? nil : 270, isCourseRelative: false, speedTowardLaunch: nil, returnSpeed: 1.6,
            basis: .outbound, timeHome: atLaunch ? 0 : 1500, isObserved: true)
        return BackToLaunchReadings(estimate, elapsed: 1200 + fixAge, alert: TurnaroundAlert(budget: 3600))
    }

    private func model(
        _ clock: Clock, delivery: TurnaroundDelivery, announced: @escaping () -> Void = {},
        ticks: Bool = false
    ) -> BackToLaunchCardModel {
        BackToLaunchCardModel(
            now: { clock.now },
            sleep: { _ in
                if ticks {
                    clock.advance(1)
                    await Task.yield()
                } else {
                    try? await Task.sleep(for: .seconds(3600))
                }
            },
            delivery: delivery, announce: announced)
    }

    /// Packets stop: with no new snapshot the card turns "Position not current" once the
    /// fix (1 s old when sent) is more than 10 s old, by the model's own once-a-second check.
    func testMirroredCardGoesStaleWhenPacketsStop() async {
        let clock = Clock()
        let model = model(clock, delivery: store().0, ticks: true)
        defer { model.stop() }
        model.update(.init(session: UUID(), readings: readings(fixAge: 1), turnedBack: false, mirrorSequence: 7))
        XCTAssertNotNil(model.card.launch)
        XCTAssertEqual(model.card.turnaround, "Turn back in 14 min")
        for _ in 0..<500 where !model.card.isStale { await Task.yield() }
        XCTAssertTrue(model.card.isStale, "no tick made the card stale; clock at \(clock.elapsed) s")
        XCTAssertNil(model.card.launch)
        XCTAssertNil(model.card.turnaround)
        XCTAssertGreaterThanOrEqual(clock.elapsed, 10)
        XCTAssertLessThanOrEqual(clock.elapsed, 12)
    }

    /// The same at an exact time: fresh at 9 s after receipt, stale at 10 s.
    func testFreshnessBoundary() {
        let clock = Clock()
        let model = model(clock, delivery: store().0)
        defer { model.stop() }
        model.update(.init(session: UUID(), readings: readings(fixAge: 1), turnedBack: false, mirrorSequence: 1))
        clock.advance(9)
        model.tick()
        XCTAssertFalse(model.card.isStale)
        clock.advance(1)
        model.tick()
        XCTAssertTrue(model.card.isStale)
        // A new snapshot (a new sequence) is current again.
        model.update(.init(session: UUID(), readings: readings(fixAge: 1), turnedBack: false, mirrorSequence: 2))
        XCTAssertFalse(model.card.isStale)
    }

    /// One mirrored snapshot of `session`: sent `sentAgo` s ago by the phone's clock (its
    /// delay), stamped by a watch clock `watchAhead` s ahead of the phone's, with a fix 1 s
    /// old when sent.
    private func send(
        _ model: BackToLaunchCardModel, _ clock: Clock, session: UUID, sequence: UInt64, delay: TimeInterval = 0,
        watchAhead: TimeInterval
    ) {
        model.update(
            .init(
                session: session, readings: readings(fixAge: 1), turnedBack: true, mirrorSequence: sequence,
                sentAt: clock.now - delay + watchAhead))
    }

    /// Re-check 3 regression (#268): the watch 8 s ahead and a packet 15 s late. Trusting
    /// the watch clock made a fix 16 s old look 8 s old, with a bearing and "Turn back now".
    /// The session's fastest packet bounds the offset, so the late one is 16 s old: stale.
    func testWatchAheadAndADelayedPacketIsStale() {
        let clock = Clock()
        let model = model(clock, delivery: store().0)
        defer { model.stop() }
        let session = UUID()
        send(model, clock, session: session, sequence: 1, watchAhead: 8)
        XCTAssertFalse(model.card.isStale)
        clock.advance(20)
        send(model, clock, session: session, sequence: 2, delay: 15, watchAhead: 8)
        XCTAssertTrue(model.card.isStale)
        XCTAssertNil(model.card.launch)
        XCTAssertNil(model.card.turnaround)
        // The next prompt packet is current again.
        clock.advance(1)
        send(model, clock, session: session, sequence: 3, watchAhead: 8)
        XCTAssertFalse(model.card.isStale)
    }

    /// Re-check 3 regression (#268): the watch 12 s behind, packets on time. Trusting the
    /// watch clock made every packet look 12 s old: stale at once. It is current until its
    /// fix is 10 s old.
    func testWatchBehindWithNoDelayIsCurrent() {
        let clock = Clock()
        let model = model(clock, delivery: store().0)
        defer { model.stop() }
        send(model, clock, session: UUID(), sequence: 1, watchAhead: -12)
        XCTAssertFalse(model.card.isStale)
        XCTAssertNotNil(model.card.launch)
        clock.advance(9)
        model.tick()
        XCTAssertFalse(model.card.isStale)
        clock.advance(1)
        model.tick()
        XCTAssertTrue(model.card.isStale)
    }

    /// A delay that grows mid-session ages each packet by how much later than the fastest it
    /// came: with fixes 1 s old when sent, current up to 9 s late, stale at 10 s.
    func testAGrowingDelayAgesEachPacket() {
        let clock = Clock()
        let model = model(clock, delivery: store().0)
        defer { model.stop() }
        let session = UUID()
        send(model, clock, session: session, sequence: 1, watchAhead: 5)
        for (sequence, delay) in [(2, 3.0), (3, 6.0), (4, 9.0)] {
            clock.advance(1)
            send(model, clock, session: session, sequence: UInt64(sequence), delay: delay, watchAhead: 5)
            XCTAssertFalse(model.card.isStale, "\(delay) s late")
        }
        clock.advance(1)
        send(model, clock, session: session, sequence: 5, delay: 10, watchAhead: 5)
        XCTAssertTrue(model.card.isStale)
    }

    /// The offset is per session: a new session (another watch clock) starts afresh rather
    /// than ageing its prompt packets by the old session's offset.
    func testANewSessionResetsTheClockOffset() {
        let clock = Clock()
        let model = model(clock, delivery: store().0)
        defer { model.stop() }
        send(model, clock, session: UUID(), sequence: 1, watchAhead: 20)
        clock.advance(1)
        send(model, clock, session: UUID(), sequence: 1, watchAhead: 0)
        XCTAssertFalse(model.card.isStale)
        XCTAssertNotNil(model.card.launch)
    }

    /// This phone's own recording is never aged here: the recorder blanks a stale reading.
    func testLocalReadingsAreNotAged() {
        let clock = Clock()
        let model = model(clock, delivery: store().0)
        defer { model.stop() }
        model.update(.init(session: UUID(), readings: readings(), turnedBack: false, mirrorSequence: nil))
        clock.advance(60)
        model.tick()
        XCTAssertNotNil(model.card.launch)
    }

    /// Back at launch after the alert, then packets stop: no "Turn back now" at launch, and
    /// none once the reading is stale either.
    func testNoInstructionAtLaunchOrWhileStale() {
        let clock = Clock()
        let model = model(clock, delivery: store().0)
        defer { model.stop() }
        let session = UUID()
        model.update(.init(session: session, readings: readings(), turnedBack: true, mirrorSequence: 1))
        XCTAssertEqual(model.card.turnaround, "Turn back now")
        XCTAssertTrue(model.card.isDue)
        model.update(
            .init(session: session, readings: readings(distance: 20, atLaunch: true), turnedBack: true, mirrorSequence: 2))
        XCTAssertNil(model.card.turnaround)
        clock.advance(30)
        model.tick()
        XCTAssertTrue(model.card.isStale)
        XCTAssertNil(model.card.turnaround)
        XCTAssertFalse(model.card.isDue)
    }

    /// A reconnect whose first snapshot already says "turned back" is announced, exactly
    /// once: not again on later snapshots, a recreated view (a new model), or a relaunch (a
    /// new store on the same defaults).
    func testAlertAlreadyFiredOnReconnectIsAnnouncedOnce() {
        let clock = Clock()
        let (delivery, suite) = store()
        var count = 0
        let session = UUID()
        let first = model(clock, delivery: delivery, announced: { count += 1 })
        defer { first.stop() }
        first.update(.init(session: session, readings: readings(), turnedBack: true, mirrorSequence: 40))
        XCTAssertEqual(count, 1)
        XCTAssertTrue(first.showsBanner)
        first.update(.init(session: session, readings: readings(), turnedBack: true, mirrorSequence: 41))
        XCTAssertEqual(count, 1)

        let recreated = model(clock, delivery: delivery, announced: { count += 1 })
        defer { recreated.stop() }
        recreated.update(.init(session: session, readings: readings(), turnedBack: true, mirrorSequence: 42))
        XCTAssertEqual(count, 1)
        XCTAssertFalse(recreated.showsBanner)

        let relaunched = model(clock, delivery: store(suite).0, announced: { count += 1 })
        defer { relaunched.stop() }
        relaunched.update(.init(session: session, readings: readings(), turnedBack: true, mirrorSequence: 43))
        XCTAssertEqual(count, 1)

        // Another session announces again.
        relaunched.update(.init(session: UUID(), readings: readings(), turnedBack: true, mirrorSequence: 1))
        XCTAssertEqual(count, 2)
    }

    func testNotAnnouncedBeforeItFiresAndBannerTimesOut() {
        let clock = Clock()
        var count = 0
        let model = model(clock, delivery: store().0, announced: { count += 1 })
        defer { model.stop() }
        let session = UUID()
        model.update(.init(session: session, readings: readings(), turnedBack: false, mirrorSequence: 1))
        XCTAssertEqual(count, 0)
        model.update(.init(session: session, readings: readings(), turnedBack: true, mirrorSequence: 2))
        XCTAssertEqual(count, 1)
        clock.advance(29)
        model.tick()
        XCTAssertTrue(model.showsBanner)
        clock.advance(1)
        model.tick()
        XCTAssertFalse(model.showsBanner)
    }

    /// The store keeps only the latest sessions.
    func testDeliveryStoreIsBounded() {
        let (delivery, _) = store()
        let ids = (0..<(TurnaroundDelivery.limit + 5)).map { _ in UUID() }
        for id in ids { XCTAssertTrue(delivery.claim(session: id, turnedBack: true)) }
        XCTAssertEqual(delivery.announced, Array(ids.suffix(TurnaroundDelivery.limit)))
        XCTAssertFalse(delivery.claim(session: nil, turnedBack: true))
        XCTAssertFalse(delivery.claim(session: UUID(), turnedBack: false))
    }
}
