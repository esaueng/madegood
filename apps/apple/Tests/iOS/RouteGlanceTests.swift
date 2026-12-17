#if MADEGOOD_VOYAGES
    import WaterKit
    import XCTest

    @testable import MadeGood

    /// The route glance the iPhone sends the watch (#381): its message, what the watch accepts,
    /// which alarms the watch plays, and how often the phone sends.
    @MainActor
    final class RouteGlanceTests: XCTestCase {
        private let follow = UUID()

        private func glance(
            waypoint: Int = 2, distance: Double? = 1000, alarm: RouteGlance.Alarm? = nil
        ) -> RouteGlance {
            RouteGlance(
                followID: follow, routeName: "R", waypointName: "WP\(waypoint)", waypointNumber: waypoint,
                waypointCount: 3, bearing: "090°T", distance: distance, crossTrack: 150, steer: .starboard,
                eta: 1_000_200, fixAt: 1_000_000, isOffCourse: true, alarm: alarm)
        }

        private func alarm(_ sequence: Int, at: Double = 1_000_000) -> RouteGlance.Alarm {
            .init(kind: .offCourse, sequence: sequence, text: "Off course.", at: at)
        }

        // MARK: Message

        func testMessageRoundTripsAndEnds() throws {
            let sent = glance(alarm: alarm(1))
            XCTAssertEqual(RouteGlance.read(RouteGlance.message(for: sent)), .glance(sent))
            XCTAssertEqual(RouteGlance.read(RouteGlance.message(for: nil)), .ended)
            XCTAssertNil(RouteGlance.read([:]))
            XCTAssertNil(RouteGlance.read([RouteGlance.requestKey: true]))
            XCTAssertNil(RouteGlance.read([RouteGlance.messageKey: Data("not json".utf8)]))
            XCTAssertNil(RouteGlance.read([RouteGlance.messageKey: "a string"]))
        }

        func testWatchRefusesGlancesThatAreNotPlainValues() throws {
            func read(_ change: (inout RouteGlance) -> Void) -> RouteGlance.Received? {
                var value = glance()
                change(&value)
                return RouteGlance.read(RouteGlance.message(for: value))
            }
            XCTAssertNotNil(read { _ in })
            XCTAssertNil(read { $0.waypointNumber = 4 })
            XCTAssertNil(read { $0.waypointNumber = 0 })
            XCTAssertNil(read { $0.waypointCount = 0 })
            XCTAssertNil(read { $0.distance = -1 })
            XCTAssertNil(read { $0.crossTrack = -1 })
            XCTAssertNil(read { $0.routeName = String(repeating: "x", count: 201) })
            XCTAssertNil(
                read { $0.alarm = .init(kind: .arrival, sequence: 1, text: String(repeating: "x", count: 201), at: 0) })
            // JSON can't carry a NaN, but a peer could write a huge number that decodes as one.
            var json = String(decoding: try JSONEncoder().encode(glance()), as: UTF8.self)
            json = json.replacingOccurrences(of: "\"distance\":1000", with: "\"distance\":1e999")
            XCTAssertNil(RouteGlance.read([RouteGlance.messageKey: Data(json.utf8)]))
            // Review of #389: finite but beyond any display (a Duration traps on an ETA of 1e100).
            XCTAssertNil(read { $0.eta = 1e100 })
            XCTAssertNil(read { $0.fixAt = -1 })
            XCTAssertNil(read { $0.distance = 1e9 })
            XCTAssertNil(read { $0.alarm = .init(kind: .arrival, sequence: 1, text: "", at: 1e11) })
            XCTAssertNil(read { $0.alarm = .init(kind: .arrival, sequence: 0, text: "", at: 0) })
            // Too large to be a glance.
            XCTAssertNil(RouteGlance.read([RouteGlance.messageKey: Data(count: 16 << 10)]))
        }

        // MARK: Order

        /// Review of #389: a reply to the watch's request that arrives after a newer push (or
        /// after the end) is dropped, so it can't bring back an older route or replay its alarm.
        func testWatchTakesOnlyNewerMessagesFromOneRunOfThePhoneApp() throws {
            var ordering = RouteGlanceOrdering()
            let at = Date(timeIntervalSince1970: 2_000_000)
            let run = UUID()
            func order(_ serial: Int) -> RouteGlance.Order { .init(link: run, launched: 1_000_000, serial: serial) }
            XCTAssertTrue(ordering.accept(order(2), now: at))
            XCTAssertFalse(ordering.accept(order(1), now: at))
            XCTAssertFalse(ordering.accept(order(2), now: at))
            XCTAssertTrue(ordering.accept(order(3), now: at))
            XCTAssertTrue(ordering.accept(nil, now: at))
        }

        /// Re-check of #389: a late reply from a run of the phone app that has since ended
        /// can't bring its route back once a later run has spoken.
        func testWatchDropsALateReplyFromAnEarlierRunOfThePhoneApp() {
            var ordering = RouteGlanceOrdering()
            var now = Date(timeIntervalSince1970: 2_000_000)
            let first = RouteGlance.Order(link: UUID(), launched: 1_000_000, serial: 7)
            let second = RouteGlance.Order(link: UUID(), launched: 1_000_500, serial: 1)
            XCTAssertTrue(ordering.accept(second, now: now))
            now += 1
            XCTAssertFalse(ordering.accept(first, now: now))
            // A later run (the phone app started again): its count starts again.
            XCTAssertTrue(ordering.accept(.init(link: UUID(), launched: 1_000_600, serial: 1), now: now))
            // A run whose phone clock was set back is held out only while the watch hears
            // from the other run, at most `keptFor` after the last message it took.
            let setBack = RouteGlance.Order(link: UUID(), launched: 900_000, serial: 1)
            now += 60
            XCTAssertFalse(ordering.accept(setBack, now: now))
            now += RouteGlance.keptFor
            XCTAssertTrue(ordering.accept(setBack, now: now))
            // Second re-check of #389: the runs it replaced never come back, though their
            // clocks say they started later.
            now += 1
            XCTAssertFalse(ordering.accept(.init(link: second.link, launched: second.launched, serial: 9), now: now))
            now += RouteGlance.keptFor
            XCTAssertFalse(ordering.accept(.init(link: second.link, launched: second.launched, serial: 10), now: now))
            XCTAssertTrue(ordering.accept(.init(link: setBack.link, launched: setBack.launched, serial: 2), now: now))
        }

        func testLinkNumbersPushesAndRepliesInOneOrder() throws {
            var sent: [[String: Any]] = []
            var now = Date(timeIntervalSince1970: 1_000_000)
            let link = WatchRouteLink(isReachable: { true }, transmit: { sent.append($0) }, clock: { now })
            link.send(glance(), urgent: false)
            let reply = link.reply()
            now += 3
            link.send(nil, urgent: true)
            let orders = try (sent + [reply]).map { try XCTUnwrap(RouteGlance.readOrdered($0)?.order) }
            XCTAssertEqual(Set(orders.map(\.link)).count, 1)
            XCTAssertEqual(Set(orders.map(\.launched)), [1_000_000])
            XCTAssertEqual(orders.map(\.serial), [1, 3, 2])
            // The watch got the push, then the end, then the late reply: it keeps the end.
            var ordering = RouteGlanceOrdering()
            XCTAssertEqual(orders.map { ordering.accept($0, now: now) }, [true, true, false])
        }

        /// Re-check of #389: a message from the phone without a valid order is dropped, not
        /// taken as unordered.
        func testWatchDropsMessagesWithoutAValidOrder() throws {
            let order = RouteGlance.Order(link: UUID(), launched: 1_000_000, serial: 1)
            let valid = RouteGlance.message(for: glance(), order: order)
            XCTAssertEqual(RouteGlance.readOrdered(valid)?.order, order)
            XCTAssertNil(RouteGlance.readOrdered(RouteGlance.message(for: glance())))
            XCTAssertNil(RouteGlance.readOrdered(RouteGlance.message(for: nil)))
            for (key, bad) in [
                (RouteGlance.linkKey, "not a uuid" as Any), (RouteGlance.launchedKey, Double.nan),
                (RouteGlance.launchedKey, "1"), (RouteGlance.serialKey, "1"),
            ] {
                var message = valid
                message[key] = bad
                XCTAssertNil(RouteGlance.readOrdered(message), "\(key) = \(bad)")
            }
        }

        // MARK: Watch haptics

        func testWatchPlaysEachAlarmOncePerFollowingAndNoneTooOld() {
            var judge = RouteAlarmJudge()
            let now = 1_000_000.0
            XCTAssertTrue(judge.shouldPlay(alarm(1), of: follow, now: now))
            // The same alarm again (the next glance, or the reply to a request): silent.
            XCTAssertFalse(judge.shouldPlay(alarm(1), of: follow, now: now + 2))
            XCTAssertTrue(judge.shouldPlay(alarm(2, at: now + 4), of: follow, now: now + 4))
            // A message that arrives late with an earlier alarm: silent.
            XCTAssertFalse(judge.shouldPlay(alarm(1), of: follow, now: now + 5))
            // Older than the freshness when it arrives: silent, and not played later either.
            XCTAssertFalse(judge.shouldPlay(alarm(3, at: now), of: follow, now: now + 16))
            XCTAssertFalse(judge.shouldPlay(alarm(3, at: now), of: follow, now: now + 17))
            XCTAssertTrue(judge.shouldPlay(alarm(4, at: now + 20), of: follow, now: now + 20))
            // A new following counts from 1 again.
            XCTAssertTrue(judge.shouldPlay(alarm(1, at: now + 30), of: UUID(), now: now + 30))
            // A clock ahead of the watch's within the freshness still plays.
            XCTAssertTrue(judge.shouldPlay(alarm(2, at: now + 40), of: follow, now: now + 30))
        }

        // MARK: Phone link

        func testLinkSendsChangesAtOnceAndOtherwiseEveryTwoSeconds() throws {
            var reachable = true
            var sent: [RouteGlance.Received?] = []
            var now = Date(timeIntervalSince1970: 1_000_000)
            let link = WatchRouteLink(
                isReachable: { reachable }, transmit: { sent.append(RouteGlance.read($0)) }, clock: { now })
            link.send(glance(), urgent: false)
            XCTAssertEqual(sent.count, 1)
            now += 1
            link.send(glance(distance: 990), urgent: false)
            XCTAssertEqual(sent.count, 1)
            now += 1
            link.send(glance(distance: 980), urgent: false)
            XCTAssertEqual(sent.last, .glance(glance(distance: 980)))
            // Another waypoint, a new alarm, or an urgent send go at once.
            now += 0.5
            link.send(glance(waypoint: 3), urgent: false)
            now += 0.5
            link.send(glance(waypoint: 3, alarm: alarm(1)), urgent: false)
            now += 0.5
            link.send(glance(waypoint: 3, distance: 500, alarm: alarm(1)), urgent: true)
            XCTAssertEqual(sent.count, 5)
            // Out of reach: nothing goes, but the watch's request gets the latest.
            reachable = false
            now += 5
            link.send(glance(waypoint: 3, distance: 400), urgent: true)
            XCTAssertEqual(sent.count, 5)
            XCTAssertEqual(RouteGlance.read(link.reply()), .glance(glance(waypoint: 3, distance: 400)))
            reachable = true
            // Stopping sends the end once.
            link.send(nil, urgent: true)
            link.send(nil, urgent: true)
            XCTAssertEqual(sent.count, 6)
            XCTAssertEqual(sent.last, .ended)
            XCTAssertEqual(RouteGlance.read(link.reply()), .ended)
        }

        /// A watch that asked while the phone was out of reach still hears when following ends.
        func testLinkSendsTheEndAfterAReplyAndNotBeforeAnyGlance() {
            var sent: [RouteGlance.Received?] = []
            var reachable = false
            let link = WatchRouteLink(isReachable: { reachable }, transmit: { sent.append(RouteGlance.read($0)) })
            link.send(nil, urgent: true)
            reachable = true
            link.send(nil, urgent: true)
            XCTAssertEqual(sent, [])
            reachable = false
            link.send(glance(), urgent: false)
            _ = link.reply()
            reachable = true
            link.send(nil, urgent: true)
            XCTAssertEqual(sent, [.ended])
        }
    }
#endif
