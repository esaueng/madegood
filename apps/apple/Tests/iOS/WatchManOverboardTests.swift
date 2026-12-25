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

        // MARK: The app ending between two writes (#402)

        /// What `change` leaves saved if the app ends before it, after each of its writes, and
        /// after it: `change` runs on a relaunch from `saved`.
        private func states(
            from saved: [String: Any], writesExpected: Bool = true,
            during change: (ManOverboard, UserDefaults) throws -> Void
        ) throws -> [[String: Any]] {
            let steps = try XCTUnwrap(StepDefaults(suiteName: "\(suite!).steps"))
            defer { steps.removePersistentDomain(forName: "\(suite!).steps") }
            for (key, value) in saved { steps.set(value, forKey: key) }
            steps.states = [steps.manOverboardState]
            try change(ManOverboard(defaults: steps), steps)
            if writesExpected {
                XCTAssertGreaterThan(steps.states.count, 2, "more than one write, or there is nothing to test")
            }
            return steps.states
        }

        /// The app launched again with `saved`.
        private func relaunch(_ saved: [String: Any]) -> ManOverboard {
            defaults.removePersistentDomain(forName: suite)
            for (key, value) in saved { defaults.set(value, forKey: key) }
            return ManOverboard(defaults: defaults)
        }

        @discardableResult
        private func receive(
            _ snapshot: WatchManOverboardMarks, _ manOverboard: ManOverboard, _ defaults: UserDefaults
        ) -> Bool {
            WatchManOverboardReceiver.receive(
                snapshot, manOverboard: manOverboard, defaults: defaults, playHaptic: { _ in })
        }

        @discardableResult
        private func finish(_ manOverboard: ManOverboard, _ defaults: UserDefaults) -> Bool {
            WatchManOverboardReceiver.finish(manOverboard: manOverboard, defaults: defaults, playHaptic: { _ in })
        }

        /// A phone at the mark limit that refused `pressed` from the watch.
        private func fullPhone(refusing pressed: [ManOverboard.Mark]) throws -> (
            full: [ManOverboard.Mark], saved: [String: Any]
        ) {
            let full = (0..<ManOverboard.markLimit).map { mark(at: 900_000 + Double($0)) }
            let last = try XCTUnwrap(
                states(from: [:]) { manOverboard, defaults in
                    XCTAssertTrue(manOverboard.applyMirrored(full, sessionID: UUID(), sequence: 1))
                    receive(.init(link: UUID(), sequence: 1, marks: pressed, cleared: []), manOverboard, defaults)
                }.last)
            return (full, last)
        }

        /// Wherever the app ends while the refused marks are offered again, each one is still
        /// held or offered later, once; one cleared since isn't brought back.
        func testOfferingRefusedMarksAgainLosesNoneIfTheAppEnds() throws {
            let pressed = (0..<3).map { mark(at: 1_000_000 + Double($0)) }
            let phone = try fullPhone(refusing: pressed)
            let freed = relaunch(phone.saved)
            for mark in phone.full.prefix(2) { freed.clear(confirmed: .mark(mark.identity)) }
            let states = try states(from: defaults.manOverboardState) { manOverboard, _ in
                XCTAssertTrue(WatchManOverboardReceiver.retry(manOverboard: manOverboard, playHaptic: { _ in }))
                XCTAssertEqual(manOverboard.marks.suffix(2).map(\.id), pressed.prefix(2).map(\.id))
            }
            for (step, saved) in states.enumerated() {
                let manOverboard = relaunch(saved)
                for mark in phone.full { manOverboard.clear(confirmed: .mark(mark.identity)) }
                WatchManOverboardReceiver.retry(manOverboard: manOverboard, playHaptic: { _ in })
                XCTAssertEqual(manOverboard.marks.map(\.id), pressed.map(\.id), "ended after write \(step)")

                let cleared = relaunch(saved)
                let held = cleared.marks.filter { mark in pressed.contains { $0.id == mark.id } }
                for mark in held + phone.full { cleared.clear(confirmed: .mark(mark.identity)) }
                WatchManOverboardReceiver.retry(manOverboard: cleared, playHaptic: { _ in })
                XCTAssertEqual(
                    cleared.marks.map(\.id), pressed.map(\.id).filter { id in !held.contains { $0.id == id } },
                    "cleared, ended after write \(step)")
            }
        }

        /// Wherever the app ends while it takes a snapshot, the same snapshot delivered again
        /// completes it: each mark once, none the watch or the user cleared, also when an
        /// older snapshot comes first.
        func testASnapshotDeliveredAgainAfterTheAppEndedIsCompleted() throws {
            let link = UUID()
            let earlier = mark(at: 1_000_000)
            let neverSeen = mark(at: 1_000_010)
            let new = [mark(at: 1_000_020), mark(at: 1_000_030)]
            let first = try XCTUnwrap(
                states(from: [:]) {
                    receive(.init(link: link, sequence: 1, marks: [earlier], cleared: []), $0, $1)
                }.last)
            let older = WatchManOverboardMarks(link: link, sequence: 2, marks: [earlier, neverSeen], cleared: [])
            let snapshot = WatchManOverboardMarks(
                link: link, sequence: 3, marks: new, cleared: [earlier.identity, neverSeen.identity])
            let states = try states(from: first) { XCTAssertTrue(receive(snapshot, $0, $1)) }
            for (step, saved) in states.enumerated() {
                let again = relaunch(saved)
                receive(snapshot, again, defaults)
                XCTAssertEqual(again.marks.map(\.id), new.map(\.id), "ended after write \(step)")
                XCTAssertFalse(receive(snapshot, again, defaults), "taken once")
                XCTAssertEqual(relaunch(defaults.manOverboardState).marks, again.marks)

                let late = relaunch(saved)
                receive(older, late, defaults)
                receive(snapshot, late, defaults)
                XCTAssertEqual(late.marks.map(\.id), new.map(\.id), "older first, ended after write \(step)")

                let cleared = relaunch(saved)
                let held = cleared.marks.filter { $0.id != earlier.id }.map(\.id)
                for mark in cleared.marks { cleared.clear(confirmed: .mark(mark.identity)) }
                receive(snapshot, cleared, defaults)
                XCTAssertEqual(
                    cleared.marks.map(\.id), new.map(\.id).filter { !held.contains($0) },
                    "cleared, ended after write \(step)")
            }
        }

        /// The same at the mark limit, where the snapshot's marks are kept for later.
        func testARefusedSnapshotDeliveredAgainAfterTheAppEndedIsKept() throws {
            let phone = try fullPhone(refusing: [])
            let snapshot = WatchManOverboardMarks(
                link: UUID(), sequence: 1, marks: [mark(at: 1_000_000)], cleared: [])
            for (step, saved) in try states(from: phone.saved, during: { receive(snapshot, $0, $1) }).enumerated() {
                let manOverboard = relaunch(saved)
                receive(snapshot, manOverboard, defaults)
                manOverboard.clear(confirmed: .mark(phone.full[0].identity))
                WatchManOverboardReceiver.retry(manOverboard: manOverboard, playHaptic: { _ in })
                XCTAssertEqual(manOverboard.marks.last?.id, snapshot.marks[0].id, "ended after write \(step)")
            }
        }

        /// Review of #437: the app ended while it took a snapshot. An older one that arrives
        /// first is refused, so it can't bring back a mark whose clear the watch no longer
        /// lists (it sends the last 50).
        func testAnOlderSnapshotCantBringBackAMarkAfterTheAppEnded() throws {
            let link = UUID()
            let forgotten = mark(at: 1_000_000)
            let new = mark(at: 1_000_020)
            let older = WatchManOverboardMarks(link: link, sequence: 1, marks: [forgotten], cleared: [])
            let newer = WatchManOverboardMarks(
                link: link, sequence: 2, marks: [new], cleared: (0..<ManOverboard.memoryLimit).map { _ in UUID() })
            let states = try states(from: [:]) { XCTAssertTrue(receive(newer, $0, $1)) }
            // Before the first write nothing is accepted yet, and the older one is in order.
            for (step, saved) in states.enumerated().dropFirst() {
                let manOverboard = relaunch(saved)
                XCTAssertFalse(receive(older, manOverboard, defaults), "ended after write \(step)")
                XCTAssertEqual(manOverboard.marks.map(\.id), [new.id], "ended after write \(step)")
            }
        }

        /// Review of #437: nor can it put a mark refused at the limit behind a newer one.
        func testAnOlderSnapshotCantReorderTheRefusedMarksAfterTheAppEnded() throws {
            let phone = try fullPhone(refusing: [])
            let link = UUID()
            let pressed = [mark(at: 1_000_000), mark(at: 1_000_020)]
            let older = WatchManOverboardMarks(link: link, sequence: 1, marks: [pressed[0]], cleared: [])
            let newer = WatchManOverboardMarks(link: link, sequence: 2, marks: pressed, cleared: [])
            let states = try states(from: phone.saved) { receive(newer, $0, $1) }
            for (step, saved) in states.enumerated().dropFirst() {
                let manOverboard = relaunch(saved)
                receive(older, manOverboard, defaults)
                for (index, mark) in pressed.enumerated() {
                    manOverboard.clear(confirmed: .mark(phone.full[index].identity))
                    WatchManOverboardReceiver.retry(manOverboard: manOverboard, playHaptic: { _ in })
                    XCTAssertEqual(manOverboard.marks.last?.id, mark.id, "ended after write \(step)")
                }
            }
        }

        /// An accepted snapshot is completed at launch with no other delivery, also when the
        /// app ends again while completing it, whatever comes next.
        func testAnAcceptedSnapshotIsCompletedWhereverTheAppEnds() throws {
            let link = UUID()
            let earlier = mark(at: 1_000_000)
            let forgotten = mark(at: 1_000_010)
            let new = [mark(at: 1_000_020), mark(at: 1_000_030)]
            let last = mark(at: 1_000_040)
            let first = try XCTUnwrap(
                states(from: [:]) {
                    receive(.init(link: link, sequence: 1, marks: [earlier], cleared: []), $0, $1)
                }.last)
            let older = WatchManOverboardMarks(link: link, sequence: 2, marks: [earlier, forgotten], cleared: [])
            let snapshot = WatchManOverboardMarks(link: link, sequence: 3, marks: new, cleared: [earlier.identity])
            let newer = WatchManOverboardMarks(
                link: link, sequence: 4, marks: [new[1], last], cleared: [earlier.identity, new[0].identity])

            let ended = try states(from: first) { XCTAssertTrue(receive(snapshot, $0, $1)) }
            for (step, once) in ended.enumerated().dropFirst() {
                let endedAgain = try states(from: once, writesExpected: false) { finish($0, $1) }
                for (again, saved) in endedAgain.enumerated() {
                    let at = "ended after write \(step), then \(again)"
                    let launched = relaunch(saved)
                    finish(launched, defaults)
                    XCTAssertEqual(launched.marks.map(\.id), new.map(\.id), at)
                    XCTAssertNil(defaults.object(forKey: ManOverboard.unfinishedWatchSnapshotKey), at)
                    XCTAssertFalse(finish(launched, defaults), at)
                    XCTAssertFalse(receive(snapshot, launched, defaults), at)
                    XCTAssertEqual(relaunch(defaults.manOverboardState).marks, launched.marks, at)

                    for next in [older, snapshot] {
                        let manOverboard = relaunch(saved)
                        receive(next, manOverboard, defaults)
                        XCTAssertEqual(
                            manOverboard.marks.map(\.id), new.map(\.id), "\(at), sequence \(next.sequence) first")
                    }
                    let followed = relaunch(saved)
                    receive(newer, followed, defaults)
                    XCTAssertEqual(followed.marks.map(\.id), [new[1].id, last.id], "\(at), a newer one first")

                    let cleared = relaunch(saved)
                    let held = cleared.marks.filter { $0.id != earlier.id }.map(\.id)
                    for mark in cleared.marks { cleared.clear(confirmed: .mark(mark.identity)) }
                    finish(cleared, defaults)
                    XCTAssertEqual(
                        cleared.marks.map(\.id), new.map(\.id).filter { !held.contains($0) }, "\(at), cleared")
                }
            }
        }

        func testLaunchingCompletesAnAcceptedSnapshot() throws {
            let snapshot = WatchManOverboardMarks(
                link: UUID(), sequence: 1, marks: [mark(at: 1_000_000)], cleared: [])
            let states = try states(from: [:]) { receive(snapshot, $0, $1) }
            // Ended right after the snapshot was saved, before its sequence.
            let relaunched = relaunch(states[1])
            XCTAssertTrue(relaunched.marks.isEmpty)
            VoyageRecorder().openLibrary(relaunched, defaults: defaults)
            XCTAssertEqual(relaunched.marks.map(\.id), snapshot.marks.map(\.id))
        }

        /// One that can't be read, or that a build without it left behind newer ones, goes
        /// without a trace and holds up nothing.
        func testAnUnfinishedSnapshotThatIsUnreadableOrOutdatedIsDropped() throws {
            let link = UUID()
            let outdated = WatchManOverboardMarks(link: link, sequence: 1, marks: [mark(at: 1_000_000)], cleared: [])
            let key = ManOverboard.unfinishedWatchSnapshotKey
            for unfinished: Any in [Data("no snapshot".utf8), "no data", try JSONEncoder().encode(outdated)] {
                let manOverboard = relaunch([
                    key: unfinished, WatchManOverboardReceiver.defaultsKey: [[link.uuidString, "2"]],
                ])
                XCTAssertFalse(finish(manOverboard, defaults))
                XCTAssertNil(defaults.object(forKey: key))
                XCTAssertTrue(manOverboard.marks.isEmpty)
                let next = WatchManOverboardMarks(link: link, sequence: 3, marks: [mark(at: 1_000_100)], cleared: [])
                XCTAssertTrue(receive(next, manOverboard, defaults))
                XCTAssertEqual(manOverboard.marks.map(\.id), next.marks.map(\.id))
            }
        }

        /// Second review of #437: a phone at the mark limit whose oldest mark's record was
        /// dropped, as builds that kept 50 in all did, and whose next record is `next`'s.
        private func phoneMissingARecord(link: UUID) throws -> (
            oldest: ManOverboard.Mark, next: ManOverboard.Mark, manOverboard: ManOverboard
        ) {
            let taken = (0...ManOverboard.markLimit).map { mark(at: 900_000 + Double($0)) }
            let before = relaunch([:])
            receive(.init(link: link, sequence: 1, marks: Array(taken.dropLast()), cleared: []), before, defaults)
            before.clear(confirmed: .mark(taken[ManOverboard.markLimit - 1].identity))
            receive(
                .init(link: link, sequence: 2, marks: [taken[ManOverboard.markLimit]], cleared: []), before, defaults)
            let key = "manOverboard.adopted"
            let records = try JSONDecoder().decode(
                [ManOverboard.Adopted].self, from: XCTUnwrap(defaults.data(forKey: key)))
            let kept = Array(records.suffix(ManOverboard.memoryLimit))
            XCTAssertEqual(kept.first?.markID, taken[1].id)
            defaults.set(try JSONEncoder().encode(kept), forKey: key)
            let manOverboard = ManOverboard(defaults: defaults)
            XCTAssertEqual(manOverboard.marks.count, ManOverboard.markLimit)
            return (taken[0], taken[1], manOverboard)
        }

        /// Adding a missing record back doesn't cost another held mark its own, so the watch
        /// clearing that one is followed, in the same snapshot and in a later one.
        func testAddingARecordBackKeepsTheOtherHeldMarksRecords() throws {
            let link = UUID()
            let same = try phoneMissingARecord(link: link)
            receive(
                .init(link: link, sequence: 3, marks: [same.oldest], cleared: [same.next.identity]),
                same.manOverboard, defaults)
            XCTAssertFalse(same.manOverboard.marks.contains { $0.id == same.next.id }, "in the same snapshot")
            XCTAssertTrue(same.manOverboard.marks.contains { $0.id == same.oldest.id })

            let later = try phoneMissingARecord(link: link)
            receive(
                .init(link: link, sequence: 3, marks: [later.next, later.oldest], cleared: []),
                later.manOverboard, defaults)
            receive(
                .init(link: link, sequence: 4, marks: [], cleared: [later.next.identity, later.oldest.identity]),
                later.manOverboard, defaults)
            XCTAssertFalse(later.manOverboard.marks.contains { $0.id == later.next.id }, "in a later one")
            XCTAssertFalse(later.manOverboard.marks.contains { $0.id == later.oldest.id }, "the record added back")
        }

        /// The held marks' records don't push out that of a mark cleared here either: the watch
        /// still sends it, and `cleared` forgets it after 50 more.
        func testAMarkClearedHereLongAgoIsNotTakenAgain() throws {
            let link = UUID()
            let taken = (0..<ManOverboard.markLimit).map { mark(at: 900_000 + Double($0)) }
            let extra = mark(at: 1_000_000)
            let manOverboard = relaunch([:])
            manOverboard.lastKnownPosition = { nil }
            receive(.init(link: link, sequence: 1, marks: taken, cleared: []), manOverboard, defaults)
            let clearedHere = taken[10]
            manOverboard.clear(confirmed: .mark(clearedHere.identity))
            manOverboard.update(.init(latitude: 10, longitude: -30, at: Date()))
            for _ in 0..<ManOverboard.memoryLimit {
                manOverboard.clear(confirmed: .mark(try XCTUnwrap(manOverboard.markNow()).identity))
            }
            XCTAssertFalse(manOverboard.clearedMarkIDs.contains(clearedHere.identity))
            receive(.init(link: link, sequence: 2, marks: taken + [extra], cleared: []), manOverboard, defaults)
            XCTAssertTrue(manOverboard.marks.contains { $0.id == extra.id })
            manOverboard.clear(confirmed: .mark(taken[0].identity))
            receive(.init(link: link, sequence: 3, marks: taken + [extra], cleared: []), manOverboard, defaults)
            XCTAssertFalse(manOverboard.marks.contains { $0.id == clearedHere.id })
        }

        /// Second review of #437: the app ended while it took the watch's clear of a refused
        /// mark. Completing it drops the mark for good, however many clears follow.
        func testARefusedMarkTheWatchClearedStaysDroppedAfterTheAppEnded() throws {
            let pressed = mark(at: 1_000_000)
            let phone = try fullPhone(refusing: [pressed])
            let clear = WatchManOverboardMarks(link: UUID(), sequence: 1, marks: [], cleared: [pressed.identity])
            let states = try states(from: phone.saved) { receive(clear, $0, $1) }
            for (step, saved) in states.enumerated().dropFirst() {
                let manOverboard = relaunch(saved)
                finish(manOverboard, defaults)
                let mirror = UUID()
                for sequence in UInt64(1)...4 {
                    let others = (0..<ManOverboard.memoryLimit).map { _ in UUID() }
                    manOverboard.applyMirrored([], clearedByWatch: others, sessionID: mirror, sequence: sequence)
                }
                manOverboard.clear(confirmed: .mark(phone.full[0].identity))
                XCTAssertFalse(
                    WatchManOverboardReceiver.retry(manOverboard: manOverboard, playHaptic: { _ in }),
                    "ended after write \(step)")
                XCTAssertFalse(manOverboard.marks.contains { $0.id == pressed.id }, "ended after write \(step)")
            }
        }

        /// The app ended after a mark was cleared and before the refused one was offered: no
        /// mark changes after the relaunch, so launching offers it.
        func testLaunchingOffersARefusedMarkAgain() throws {
            let pressed = mark(at: 1_000_000)
            let phone = try fullPhone(refusing: [pressed])
            relaunch(phone.saved).clear(confirmed: .mark(phone.full[0].identity))
            let relaunched = ManOverboard(defaults: defaults)
            XCTAssertFalse(relaunched.marks.contains { $0.id == pressed.id })
            VoyageRecorder().openLibrary(relaunched, defaults: defaults)
            XCTAssertTrue(relaunched.marks.contains { $0.id == pressed.id })
        }

        /// A mark saved by a build before marks were a list stays while the list that takes
        /// its place is saved.
        func testAMarkInTheEarlierFormatStaysIfTheAppEndsWhileAnotherIsTaken() throws {
            let saved = mark(at: 900_000)
            let states = try states(from: ["manOverboard.mark": JSONEncoder().encode(saved)]) {
                receive(.init(link: UUID(), sequence: 1, marks: [mark(at: 1_000_000)], cleared: []), $0, $1)
            }
            for (step, state) in states.enumerated() {
                XCTAssertEqual(relaunch(state).marks.first?.id, saved.id, "ended after write \(step)")
            }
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

    /// Keeps what is saved after each write, as a relaunch would find it if the app ended there.
    private final class StepDefaults: UserDefaults, @unchecked Sendable {
        var states: [[String: Any]] = []

        override func set(_ value: Any?, forKey defaultName: String) {
            super.set(value, forKey: defaultName)
            states.append(manOverboardState)
        }

        override func removeObject(forKey defaultName: String) {
            super.removeObject(forKey: defaultName)
            states.append(manOverboardState)
        }
    }

    extension UserDefaults {
        fileprivate var manOverboardState: [String: Any] {
            dictionaryRepresentation().filter { $0.key.hasPrefix("manOverboard.") }
        }
    }
#endif
