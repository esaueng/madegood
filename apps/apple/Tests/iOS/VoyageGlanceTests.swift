#if MADEGOOD_VOYAGES
    import WaterKit
    import XCTest

    @testable import MadeGood

    /// The voyage glance the iPhone sends the watch (#126): what it holds for a leg under way or
    /// a voyage waiting to leave, its message, and how often the phone sends it. Synthetic
    /// positions near 10°N 30°W.
    @MainActor
    final class VoyageGlanceTests: XCTestCase {
        private var root: URL!

        override func setUpWithError() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("VoyageGlance-\(UUID().uuidString)")
        }

        override func tearDownWithError() throws {
            try? FileManager.default.removeItem(at: root)
        }

        private func position(_ time: Double, speed: Double? = 3, course: Double? = 225) -> VoyagePosition {
            VoyagePosition(
                timestamp: time, latitude: 10, longitude: -30, horizontalAccuracy: 5, speed: speed, course: course)
        }

        private func glance(status: String? = "Under way", entry: String? = nil, problem: String? = nil) -> VoyageGlance {
            VoyageGlance(
                voyageID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, voyageName: "Passage",
                phase: .underway, status: status, legStartedAt: 1_000_000, legDistance: 1000, speed: 3, course: 225,
                fixAt: 1_000_000, lastEntry: entry.map { .init(title: $0, time: 1_000_000) }, problem: problem)
        }

        func testALegUnderWayAndAVoyageWaitingToLeave() throws {
            var store = try VoyageStore(root: root)
            let voyage = try store.createVoyage(named: "Passage")
            let leg = try store.startLeg(in: voyage.id, at: 1_000_000)
            try store.addLogEntry(VoyageLogEntry(time: 1_000_010, text: "Cast off"), to: voyage.id)
            let recording = try XCTUnwrap(store.activeVoyage)

            let underway = try XCTUnwrap(
                VoyageGlance.make(
                    voyage: recording, leg: leg, watching: nil, status: "Under way", lastFix: position(1_000_020),
                    legDistance: 120, problem: nil))
            XCTAssertEqual(underway.phase, .underway)
            XCTAssertEqual(underway.voyageName, "Passage")
            XCTAssertEqual(underway.legStartedAt, 1_000_000)
            XCTAssertEqual(underway.legDistance, 120)
            XCTAssertEqual(underway.speed, 3)
            XCTAssertEqual(underway.course, 225)
            XCTAssertEqual(underway.fixAt, 1_000_020)
            XCTAssertEqual(underway.lastEntry, .init(title: "Cast off", time: 1_000_010))
            XCTAssertEqual(underway.status, "Under way")

            // Moored between legs: no leg figures.
            let ended = try store.endLeg(at: 1_000_100)
            let moored = try XCTUnwrap(store.voyages.first)
            let watching = try XCTUnwrap(
                VoyageGlance.make(
                    voyage: nil, leg: nil, watching: moored, status: "Moored", lastFix: position(1_000_090),
                    legDistance: 120, problem: nil))
            XCTAssertEqual(watching.phase, .watching)
            XCTAssertNil(watching.legStartedAt)
            XCTAssertNil(watching.legDistance)
            XCTAssertNil(watching.speed)
            XCTAssertNil(watching.fixAt)
            XCTAssertEqual(watching.lastEntry?.title, "Cast off")

            // Neither: nothing to show. A finished leg isn't one under way.
            XCTAssertNil(
                VoyageGlance.make(
                    voyage: moored, leg: ended, watching: nil, status: nil, lastFix: nil, legDistance: nil, problem: nil))
        }

        func testValuesAGlanceCantCarryAreLeftOut() throws {
            var store = try VoyageStore(root: root)
            let voyage = try store.createVoyage(named: String(repeating: "N", count: 300))
            let leg = try store.startLeg(in: voyage.id, at: 1_000_000)
            let recording = try XCTUnwrap(store.activeVoyage)
            let glance = try XCTUnwrap(
                VoyageGlance.make(
                    voyage: recording, leg: leg, watching: nil, status: nil,
                    lastFix: position(1_000_010, speed: -1, course: 725), legDistance: 1e12, problem: nil))
            XCTAssertEqual(glance.voyageName.count, 200)
            XCTAssertEqual(glance.speed, 0)
            XCTAssertEqual(glance.course, 5)
            XCTAssertNil(glance.legDistance)
            XCTAssertTrue(glance.isValid)
            XCTAssertNil(
                VoyageGlance.make(
                    voyage: recording, leg: leg, watching: nil, status: nil, lastFix: position(1_000_010, course: -1),
                    legDistance: nil, problem: nil)?.course)
        }

        func testTheMessageRoundTripsAndRefusesWhatItCantShow() throws {
            let order = RouteGlance.Order(link: UUID(), launched: 1_000_000, serial: 4)
            let message = VoyageGlance.message(for: glance(entry: "Reefed"), order: order)
            let read = try XCTUnwrap(VoyageGlance.readOrdered(message))
            XCTAssertEqual(read.received, .glance(glance(entry: "Reefed")))
            XCTAssertEqual(read.order, order)
            XCTAssertEqual(VoyageGlance.readOrdered(VoyageGlance.message(for: nil, order: order))?.received, .ended)
            // A route glance message isn't a voyage glance, and the other way round.
            XCTAssertNil(VoyageGlance.read(RouteGlance.message(for: nil)))
            XCTAssertNil(RouteGlance.read(message))

            var fast = glance()
            fast.speed = 500
            let data = try JSONEncoder().encode(fast)
            XCTAssertNil(VoyageGlance.read([VoyageGlance.messageKey: data]))
            XCTAssertNil(VoyageGlance.read([VoyageGlance.messageKey: Data(count: 20_000)]))
            XCTAssertNil(VoyageGlance.readOrdered([VoyageGlance.messageKey: try JSONEncoder().encode(glance())]))
        }

        func testThePhoneSendsChangesAtOnceAndTheRestEveryInterval() {
            var sent: [VoyageGlance.Received?] = []
            var now = Date(timeIntervalSince1970: 1_000_000)
            let link = WatchVoyageLink(isReachable: { true }, transmit: { sent.append(VoyageGlance.read($0)) }, clock: { now })
            link.send(glance())
            XCTAssertEqual(sent.count, 1)
            // The same glance isn't sent again; a new speed waits for the interval.
            link.send(glance())
            now += 1
            var faster = glance()
            faster.speed = 4
            link.send(faster)
            XCTAssertEqual(sent.count, 1)
            // Review of #399: a distance read again goes at once (no fix may follow to carry it).
            now += 1
            var further = faster
            further.legDistance = 1100
            link.send(further)
            XCTAssertEqual(sent.last, .glance(further))
            now += 1
            further.speed = 5
            link.send(further)
            XCTAssertEqual(sent.count, 2)
            now += VoyageGlance.interval
            link.send(further)
            XCTAssertEqual(sent.last, .glance(further))
            // A new entry, status or problem goes at once.
            now += 0.5
            link.send(glance(entry: "Reefed"))
            XCTAssertEqual(sent.last, .glance(glance(entry: "Reefed")))
            now += 0.5
            link.send(glance(status: "Stopped", entry: "Reefed"))
            XCTAssertEqual(sent.count, 5)
            now += 0.5
            link.send(glance(status: "Stopped", entry: "Reefed", problem: "Location is off."))
            XCTAssertEqual(sent.count, 6)
            // Nothing recorded or watched: the end, once.
            link.send(nil)
            link.send(nil)
            XCTAssertEqual(sent.last, .ended)
            XCTAssertEqual(sent.count, 7)
        }

        /// Review of #399: a stopped recording says so, not "Leg recording".
        func testThePhaseSaysWhenRecordingStopped() {
            XCTAssertEqual(glance().phaseText, "Leg recording · Under way")
            XCTAssertEqual(glance(status: nil).phaseText, "Leg recording")
            XCTAssertEqual(glance(problem: "Location is off.").phaseText, "Recording stopped")
            var waiting = glance(status: "Moored")
            waiting.phase = .watching
            XCTAssertEqual(waiting.phaseText, "Waiting to leave · Moored")
            waiting.problem = "Location is off."
            XCTAssertEqual(waiting.phaseText, "Watching stopped")
        }

        /// Review of #399: text with many combining marks per character is clipped short enough
        /// for the watch to take the message.
        func testLongCombiningTextStillReachesTheWatch() throws {
            let heavy = String(repeating: "e" + String(repeating: "\u{301}", count: 30), count: 200)
            var store = try VoyageStore(root: root)
            let voyage = try store.createVoyage(named: heavy)
            let leg = try store.startLeg(in: voyage.id, at: 1_000_000)
            try store.addLogEntry(VoyageLogEntry(time: 1_000_010, text: heavy), to: voyage.id)
            let made = try XCTUnwrap(
                VoyageGlance.make(
                    voyage: XCTUnwrap(store.activeVoyage), leg: leg, watching: nil, status: heavy, lastFix: nil,
                    legDistance: nil, problem: heavy))
            let message = VoyageGlance.message(for: made, order: .init(link: UUID(), launched: 1, serial: 1))
            XCTAssertLessThan(try XCTUnwrap(message[VoyageGlance.messageKey] as? Data).count, 16 << 10)
            XCTAssertEqual(VoyageGlance.read(message), .glance(made))
            XCTAssertLessThanOrEqual(made.voyageName.unicodeScalars.count, 200)
        }

        /// Review of #399: the leg's distance is read off the main actor, only while the watch
        /// can show it, once at a time and at most every minute.
        func testTheLegDistanceIsReadOnlyWhenWantedAndAtMostEveryMinute() async throws {
            var store = try VoyageStore(root: root)
            let voyage = try store.createVoyage(named: "Passage")
            let leg = try store.startLeg(in: voyage.id, at: 1_000_000)
            var elsewhere = try VoyageStore(root: root.appendingPathComponent("Other"))
            let other = try elsewhere.startLeg(in: elsewhere.createVoyage(named: "Other").id, at: 1_000_000)
            let reads = Reads()
            let reader = LegDistanceReader { _ in
                XCTAssertFalse(Thread.isMainThread)
                return await reads.next()
            }
            var updates = 0
            reader.onRead = { updates += 1 }

            XCTAssertNil(reader.distance(for: leg, now: 1_000_000, wanted: false))
            await Task.yield()
            let none = await reads.count
            XCTAssertEqual(none, 0, "not wanted: not read")

            XCTAssertNil(reader.distance(for: leg, now: 1_000_000, wanted: true))
            XCTAssertNil(reader.distance(for: leg, now: 1_000_001, wanted: true))
            try await waitUntil { updates == 1 }
            let once = await reads.count
            XCTAssertEqual(once, 1, "one read at a time")
            XCTAssertEqual(reader.distance(for: leg, now: 1_000_059, wanted: true), 100)
            await Task.yield()
            let fresh = await reads.count
            XCTAssertEqual(fresh, 1, "fresh for a minute")

            XCTAssertEqual(reader.distance(for: leg, now: 1_000_061, wanted: true), 100, "the last one until read")
            try await waitUntil { updates == 2 }
            XCTAssertEqual(reader.distance(for: leg, now: 1_000_062, wanted: true), 200)
            XCTAssertNil(reader.distance(for: other, now: 1_000_062, wanted: true), "another leg's isn't shown")
            try await waitUntil { updates == 3 }
        }

        /// Re-check of #399: a journal that can't be read is tried again a minute later, not on
        /// every fix.
        func testALegDistanceThatCantBeReadIsTriedAgainAMinuteLater() async throws {
            var store = try VoyageStore(root: root)
            let leg = try store.startLeg(in: store.createVoyage(named: "Passage").id, at: 1_000_000)
            let reads = Reads()
            let reader = LegDistanceReader { _ in
                _ = await reads.next()
                return nil
            }
            XCTAssertNil(reader.distance(for: leg, now: 1_000_000, wanted: true))
            try await waitUntil { await reads.count == 1 }
            for second in 1...59 {
                XCTAssertNil(reader.distance(for: leg, now: 1_000_000 + Double(second), wanted: true))
                await Task.yield()
            }
            try await Task.sleep(for: .milliseconds(50))
            let afterFailure = await reads.count
            XCTAssertEqual(afterFailure, 1, "not again within the minute")
            XCTAssertNil(reader.distance(for: leg, now: 1_000_060, wanted: true))
            try await waitUntil { await reads.count == 2 }
        }

        private func waitUntil(_ condition: () async -> Bool) async throws {
            for _ in 0..<200 where !(await condition()) { try await Task.sleep(for: .milliseconds(10)) }
            let met = await condition()
            XCTAssertTrue(met)
        }


        func testNothingGoesOutOfReachAndTheReplyHasTheLatest() throws {
            var sent: [VoyageGlance.Received?] = []
            var reachable = false
            let link = WatchVoyageLink(isReachable: { reachable }, transmit: { sent.append(VoyageGlance.read($0)) })
            link.send(glance())
            XCTAssertEqual(sent, [])
            XCTAssertEqual(VoyageGlance.read(link.reply()), .glance(glance()))
            reachable = true
            link.send(nil)
            XCTAssertEqual(sent, [.ended], "the watch had it from the reply")
            XCTAssertEqual(VoyageGlance.read(link.reply()), .ended)
        }

        /// Re-check of #399: the watch's request has the recorder publish first, so a stopped
        /// leg with no fixes coming still gets its distance read and the answer is current.
        func testTheWatchsRequestRefreshesTheGlanceFirst() {
            let link = WatchVoyageLink(isReachable: { true }, transmit: { _ in })
            var requests = 0
            let stopped = glance(problem: "Location is off.")
            link.onRequest = { [unowned link] in
                requests += 1
                link.send(stopped)
            }
            link.send(glance())
            XCTAssertEqual(VoyageGlance.read(link.reply()), .glance(stopped))
            XCTAssertEqual(requests, 1)
        }
    }

    /// Distances handed out in turn (100, 200, …) by a test's reads, counted.
    private actor Reads {
        var count = 0

        func next() -> Double {
            count += 1
            return Double(count) * 100
        }
    }
#endif
