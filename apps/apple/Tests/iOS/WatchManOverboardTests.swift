#if MADEGOOD_VOYAGES
    import WaterKit
    import XCTest

    @testable import MadeGood

    /// Man overboard from the watch during a voyage (#126): the marks' message, the iPhone
    /// taking them, and the voyage log. Synthetic positions near (10, -30).
    @MainActor
    final class WatchManOverboardTests: XCTestCase {
        private var suite: String!
        private var defaults: UserDefaults!

        override func setUpWithError() throws {
            suite = "WatchManOverboardTests.\(UUID().uuidString)"
            defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        }

        override func tearDownWithError() throws {
            defaults.removePersistentDomain(forName: suite)
        }

        private func mark(at time: Double, latitude: Double = 10) -> ManOverboard.Mark {
            ManOverboard.Mark(
                latitude: latitude, longitude: -30, markedAt: Date(timeIntervalSince1970: time),
                positionAt: Date(timeIntervalSince1970: time - 2), positionAge: 2, positionAccuracy: 8)
        }

        func testTheMessageRoundTripsAndRefusesWhatNoWatchSends() throws {
            let snapshot = WatchManOverboardMarks(
                link: UUID(), sequence: 3, marks: [mark(at: 1_000_000)], cleared: [UUID()])
            XCTAssertEqual(WatchManOverboardMarks.read(snapshot.message), snapshot)
            XCTAssertNil(WatchManOverboardMarks.read([:]))
            var offGlobe = snapshot
            offGlobe.marks = [mark(at: 1_000_000, latitude: 91)]
            XCTAssertNil(WatchManOverboardMarks.read(offGlobe.message))
            var tooMany = snapshot
            tooMany.marks = (0...ManOverboard.markLimit).map { mark(at: 1_000_000 + Double($0)) }
            XCTAssertNil(WatchManOverboardMarks.read(tooMany.message))
        }

        /// A new mark is the phone's too, with the haptic; cleared on the watch, it is cleared
        /// here; an older snapshot arriving late (queued) brings nothing back.
        func testThePhoneTakesTheWatchsMarksInOrder() {
            let manOverboard = ManOverboard(defaults: defaults)
            let link = UUID()
            let pressed = mark(at: 1_000_000)
            var haptics: [Haptics.Event] = []
            func receive(_ sequence: UInt64, _ marks: [ManOverboard.Mark], cleared: [UUID] = []) -> Bool {
                WatchManOverboardReceiver.receive(
                    .init(link: link, sequence: sequence, marks: marks, cleared: cleared), manOverboard: manOverboard,
                    defaults: defaults, playHaptic: { haptics.append($0) })
            }
            XCTAssertTrue(receive(1, [pressed]))
            XCTAssertEqual(manOverboard.marks.map(\.id), [pressed.id])
            XCTAssertEqual(manOverboard.marks.first?.origin, .watch)
            XCTAssertEqual(haptics, [.manOverboard])
            XCTAssertFalse(receive(2, [pressed]), "taken once")
            XCTAssertEqual(haptics.count, 1)

            XCTAssertFalse(receive(4, [], cleared: [pressed.id!]))
            XCTAssertTrue(manOverboard.marks.isEmpty, "cleared on the watch")
            XCTAssertFalse(receive(3, [pressed]), "an older snapshot, queued, arriving late")
            XCTAssertTrue(manOverboard.marks.isEmpty)

            // Another watch (link) has its own order.
            let other = mark(at: 1_000_100)
            XCTAssertTrue(
                WatchManOverboardReceiver.receive(
                    .init(link: UUID(), sequence: 1, marks: [other], cleared: []), manOverboard: manOverboard,
                    defaults: defaults, playHaptic: { haptics.append($0) }))
            XCTAssertEqual(manOverboard.marks.map(\.id), [other.id])
        }

        /// #126 review: the watch sends only on a change, so a mark refused here at the
        /// limit is taken from its kept snapshot once a mark is cleared here; one cleared
        /// here is not brought back.
        func testAMarkRefusedAtTheLimitIsTakenOnceASlotFrees() throws {
            let manOverboard = ManOverboard(defaults: defaults)
            let full = (0..<ManOverboard.markLimit).map { mark(at: 900_000 + Double($0)) }
            XCTAssertTrue(manOverboard.applyMirrored(full, sessionID: UUID(), sequence: 1))
            XCTAssertEqual(manOverboard.marks.count, ManOverboard.markLimit)
            var haptics: [Haptics.Event] = []
            let link = UUID()
            let pressed = mark(at: 1_000_000)
            let kept = mark(at: 1_000_050)
            XCTAssertFalse(
                WatchManOverboardReceiver.receive(
                    .init(link: link, sequence: 1, marks: [pressed], cleared: []), manOverboard: manOverboard,
                    defaults: defaults, playHaptic: { haptics.append($0) }))
            XCTAssertFalse(manOverboard.marks.contains { $0.id == pressed.id })
            XCTAssertFalse(
                WatchManOverboardReceiver.retry(
                    manOverboard: manOverboard, playHaptic: { haptics.append($0) }),
                "still full")

            manOverboard.clear(confirmed: .mark(try XCTUnwrap(full.first?.id)))
            XCTAssertTrue(
                WatchManOverboardReceiver.retry(
                    manOverboard: manOverboard, playHaptic: { haptics.append($0) }))
            XCTAssertTrue(manOverboard.marks.contains { $0.id == pressed.id && $0.origin == .watch })
            XCTAssertEqual(haptics, [.manOverboard])

            // Cleared here, a watch mark stays cleared however often the snapshot is taken again.
            manOverboard.clear(confirmed: .mark(try XCTUnwrap(full.last?.id)))
            XCTAssertTrue(
                WatchManOverboardReceiver.receive(
                    .init(link: link, sequence: 2, marks: [pressed, kept], cleared: []), manOverboard: manOverboard,
                    defaults: defaults, playHaptic: { haptics.append($0) }))
            manOverboard.clear(confirmed: .mark(try XCTUnwrap(pressed.id)))
            XCTAssertFalse(
                WatchManOverboardReceiver.retry(
                    manOverboard: manOverboard, playHaptic: { haptics.append($0) }))
            XCTAssertFalse(manOverboard.marks.contains { $0.id == pressed.id })
            XCTAssertTrue(manOverboard.marks.contains { $0.id == kept.id })
        }

        /// #126 re-check: a mark refused at the limit that the watch clears meanwhile, as
        /// only its mirrored session says, is not taken once a slot frees.
        func testARefusedMarkTheWatchClearedMeanwhileIsNotTaken() throws {
            let manOverboard = ManOverboard(defaults: defaults)
            let full = (0..<ManOverboard.markLimit).map { mark(at: 900_000 + Double($0)) }
            XCTAssertTrue(manOverboard.applyMirrored(full, sessionID: UUID(), sequence: 1))
            let link = UUID()
            let pressed = mark(at: 1_000_000)
            XCTAssertFalse(
                WatchManOverboardReceiver.receive(
                    .init(link: link, sequence: 1, marks: [pressed], cleared: []), manOverboard: manOverboard,
                    defaults: defaults, playHaptic: { _ in }))
            // The workout mirror says the watch cleared it; the link's own clear is still queued.
            manOverboard.applyMirrored([], clearedByWatch: [try XCTUnwrap(pressed.id)], sessionID: UUID(), sequence: 7)

            manOverboard.clear(confirmed: .mark(try XCTUnwrap(full.first?.id)))
            var haptics: [Haptics.Event] = []
            XCTAssertFalse(
                WatchManOverboardReceiver.retry(
                    manOverboard: manOverboard, playHaptic: { haptics.append($0) }))
            XCTAssertFalse(manOverboard.marks.contains { $0.id == pressed.id })
            XCTAssertEqual(haptics, [])
            // Nor by a mirrored snapshot from before the clear.
            XCTAssertFalse(manOverboard.applyMirrored([pressed], sessionID: UUID(), sequence: 1))
        }

        /// #126 re-check 2: a refused mark the watch cleared is dropped as the clear arrives,
        /// so it stays dropped after the clear memory has moved on.
        func testARefusedMarkOutlivesNoClear() throws {
            let manOverboard = ManOverboard(defaults: defaults)
            let full = (0..<ManOverboard.markLimit).map { mark(at: 900_000 + Double($0)) }
            XCTAssertTrue(manOverboard.applyMirrored(full, sessionID: UUID(), sequence: 1))
            let pressed = mark(at: 1_000_000)
            XCTAssertFalse(
                WatchManOverboardReceiver.receive(
                    .init(link: UUID(), sequence: 1, marks: [pressed], cleared: []), manOverboard: manOverboard,
                    defaults: defaults, playHaptic: { _ in }))
            let mirror = UUID()
            manOverboard.applyMirrored([], clearedByWatch: [try XCTUnwrap(pressed.id)], sessionID: mirror, sequence: 2)
            for sequence in UInt64(3)...6 {
                let others = (0..<(2 * ManOverboard.memoryLimit)).map { _ in UUID() }
                manOverboard.applyMirrored([], clearedByWatch: others, sessionID: mirror, sequence: sequence)
            }

            manOverboard.clear(confirmed: .mark(try XCTUnwrap(full.first?.id)))
            // A fresh instance reads what was kept, as after a relaunch.
            let relaunched = ManOverboard(defaults: defaults)
            XCTAssertFalse(WatchManOverboardReceiver.retry(manOverboard: relaunched, playHaptic: { _ in }))
            XCTAssertFalse(relaunched.marks.contains { $0.id == pressed.id })
        }

        func testMarksDuringTheVoyageGoInItsLog() throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            var store = try VoyageStore(root: root)
            let voyage = try store.createVoyage(named: "Passage")
            XCTAssertEqual(
                VoyageManOverboardLog.changes(
                    for: [mark(at: 1_000_100)], in: try XCTUnwrap(store.voyages.first), logged: []),
                .init(), "no leg yet: nothing is the voyage's")
            _ = try store.startLeg(in: voyage.id, at: 1_000_000)

            var watchMark = mark(at: 1_000_100)
            watchMark.origin = .watch
            watchMark.isApproximate = true
            let before = mark(at: 999_000)
            let changes = VoyageManOverboardLog.changes(
                for: [before, watchMark], in: try XCTUnwrap(store.voyages.first), logged: [])
            XCTAssertEqual(changes.update, [])
            let entry = try XCTUnwrap(changes.add.first)
            XCTAssertEqual(changes.add.count, 1, "a mark from before the voyage isn't its")
            XCTAssertEqual(entry.id, watchMark.id)
            XCTAssertEqual(entry.time, 1_000_100)
            XCTAssertEqual(entry.text, "Man overboard (Apple Watch), approximate position")
            XCTAssertEqual(entry.position?.latitude, 10)
            XCTAssertEqual(entry.position?.timestamp, 1_000_098)
            XCTAssertEqual(entry.position?.horizontalAccuracy, 8)
            try store.addLogEntry(entry, to: voyage.id)

            // The pin refined toward the press: the entry moves with it, nothing is added.
            var refined = watchMark
            refined.latitude = 10.001
            refined.isApproximate = false
            let moved = VoyageManOverboardLog.changes(
                for: [refined], in: try XCTUnwrap(store.voyages.first), logged: [entry.id])
            XCTAssertEqual(moved.add, [])
            XCTAssertEqual(moved.update.map(\.id), [entry.id])
            XCTAssertEqual(moved.update.first?.position?.latitude, 10.001)
            XCTAssertEqual(moved.update.first?.text, "Man overboard (Apple Watch)", "no longer approximate")

            // A text the user rewrote stays theirs.
            var rewritten = entry
            rewritten.text = "Crew recovered after 4 minutes"
            try store.updateLogEntry(rewritten, in: voyage.id)
            XCTAssertEqual(
                VoyageManOverboardLog.changes(
                    for: [refined], in: try XCTUnwrap(store.voyages.first), logged: [entry.id]
                ).update.first?.text, rewritten.text)

            // Deleted by the user: not logged again.
            try store.deleteLogEntry(entry.id, in: voyage.id)
            XCTAssertEqual(
                VoyageManOverboardLog.changes(
                    for: [refined], in: try XCTUnwrap(store.voyages.first), logged: [entry.id]),
                .init())
        }
    }
#endif
