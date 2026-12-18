#if MADEGOOD_VOYAGES
    import WaterKit
    import XCTest

    @testable import MadeGood

    /// One-tap log entries from the watch (#126): the message and how the iPhone saves one.
    @MainActor
    final class VoyageQuickEntryTests: XCTestCase {
        private var root: URL!

        override func setUpWithError() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        }

        override func tearDownWithError() throws {
            try? FileManager.default.removeItem(at: root)
        }

        private func position(_ time: Double, speed: Double? = 3, course: Double? = 225) -> VoyagePosition {
            VoyagePosition(
                timestamp: time, latitude: 10, longitude: -30, horizontalAccuracy: 5, speed: speed, course: course)
        }

        private func request(_ kind: VoyageLogKind = .reef, voyage: UUID, at time: Double) -> VoyageQuickEntry {
            VoyageQuickEntry(id: UUID(), voyageID: voyage, kind: kind, time: time)
        }

        func testTheMessageRoundTripsAndRefusesWhatTheWatchCantMake() throws {
            let entry = request(voyage: UUID(), at: 1_000_000)
            XCTAssertEqual(VoyageQuickEntry.read(entry.message), entry)
            XCTAssertNil(VoyageQuickEntry.read([:]))
            XCTAssertNil(VoyageQuickEntry.read(request(.hourly, voyage: UUID(), at: 1_000_000).message), "the phone's own")
            XCTAssertNil(VoyageQuickEntry.read(request(voyage: UUID(), at: -1).message))
            XCTAssertNil(VoyageQuickEntry.read(request(voyage: UUID(), at: 2e10).message))
            XCTAssertNil(VoyageQuickEntry.read([VoyageQuickEntry.messageKey: Data(count: 2048)]))

            XCTAssertEqual(VoyageQuickEntry.outcome(of: VoyageQuickEntry.reply(error: nil)), .saved)
            XCTAssertEqual(VoyageQuickEntry.outcome(of: VoyageQuickEntry.reply(error: "No.")), .refused("No."))
            XCTAssertNil(VoyageQuickEntry.outcome(of: [:]), "an iPhone build that doesn't take entries")
        }

        func testTheWatchOffersTheEngineAsTheLogLastGaveIt() {
            XCTAssertEqual(
                VoyageQuickEntry.kinds(engineRunning: false),
                [.engineOn, .reef, .shakeOutReef, .sailChange, .waypointPassed, .watchChange])
            XCTAssertEqual(VoyageQuickEntry.kinds(engineRunning: true).first, .engineOff)
        }

        func testTheGlanceSaysWhetherTheEngineRuns() throws {
            var store = try VoyageStore(root: root)
            let voyage = try store.createVoyage(named: "Passage")
            let leg = try store.startLeg(in: voyage.id, at: 1_000_000)
            func glance() throws -> VoyageGlance? {
                VoyageGlance.make(
                    voyage: try XCTUnwrap(store.activeVoyage), leg: leg, watching: nil, status: nil, lastFix: nil,
                    legDistance: nil, problem: nil)
            }
            XCTAssertEqual(try glance()?.engineRunning, false)
            try store.addLogEntry(VoyageLogEntry(time: 1_000_010, kind: .engineOn), to: voyage.id)
            XCTAssertEqual(try glance()?.engineRunning, true)
        }

        /// The entry is timed at the tap, with the fixes before it, under the watch's ID.
        func testTheEntryIsTheTapsWithItsPositionCourseAndSpeed() throws {
            var store = try VoyageStore(root: root)
            let voyage = try store.createVoyage(named: "Passage")
            _ = try store.startLeg(in: voyage.id, at: 1_000_000)
            try store.addLogEntry(
                VoyageLogEntry(time: 1_000_010, fields: VoyageLogFields(reefs: 1), kind: .reef), to: voyage.id)
            let tap = request(voyage: voyage.id, at: 1_000_100)
            let fixes = [position(1_000_090), position(1_000_100, speed: 4), position(1_000_110, speed: 9)]
            let entry = try XCTUnwrap(
                tap.logEntry(
                    in: store.voyages.first, fixes: fixes,
                    barometer: .init(pressure: 101_300, time: 1_000_050), now: 1_000_130))
            XCTAssertEqual(entry.id, tap.id)
            XCTAssertEqual(entry.time, 1_000_100)
            XCTAssertEqual(entry.kind, .reef)
            XCTAssertEqual(entry.fields.reefs, 2, "counted from the log")
            XCTAssertEqual(entry.position?.timestamp, 1_000_100, "the fix at the tap, not after it")
            XCTAssertEqual(try XCTUnwrap(entry.fields.speed), 3.5, accuracy: 1e-9)
            XCTAssertEqual(try XCTUnwrap(entry.fields.course), 225, accuracy: 1e-9)
            XCTAssertEqual(entry.fields.barometer, 101_300)
        }

        /// Review of #400: an entry saved before isn't logged again when it arrives a second
        /// time, even once deleted; a queued one that couldn't be saved is kept to try again.
        func testTheInboxRemembersSavedEntriesAndKeepsQueuedOnesToRetry() throws {
            let suite = "VoyageQuickEntryTests.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            var inbox = WatchEntryInbox.load(from: defaults)
            XCTAssertEqual(inbox, WatchEntryInbox())

            let first = request(voyage: UUID(), at: 1_000_000)
            let second = request(.engineOn, voyage: UUID(), at: 1_000_010)
            inbox.hold(first)
            inbox.hold(first)
            inbox.hold(second)
            XCTAssertEqual(inbox.pending, [first, second], "oldest first, once each")
            inbox.saved(first.id)
            XCTAssertTrue(inbox.hasSaved(first.id))
            XCTAssertEqual(inbox.pending, [second])
            inbox.hold(first)
            XCTAssertEqual(inbox.pending, [second], "saved before: not held again")
            inbox.drop(second.id)
            XCTAssertEqual(inbox.pending, [])

            inbox.hold(second)
            inbox.save(to: defaults)
            XCTAssertEqual(WatchEntryInbox.load(from: defaults), inbox, "kept across launches")

            for _ in 0..<WatchEntryInbox.savedKept { inbox.saved(UUID()) }
            XCTAssertFalse(inbox.hasSaved(first.id), "the oldest forgotten past the limit")
            XCTAssertEqual(inbox.saved.count, WatchEntryInbox.savedKept)
        }

        /// Re-check 2 of #400: the tap is saved from the library as it stands in the edit, so
        /// a count sync gave a later entry a moment ago stands, and a recount that would touch
        /// an entry not chosen beforehand is refused, to be tried again.
        func testTheTapIsSavedFromTheLibraryAsItStandsInTheEdit() throws {
            var store = try VoyageStore(root: root)
            let voyage = try store.createVoyage(named: "Passage")
            try store.addLogEntry(VoyageLogEntry(time: 10, fields: VoyageLogFields(reefs: 0)), to: voyage.id)
            let phoneReef = VoyageQuickLog.entry(.reef, at: 30, recent: [], log: try XCTUnwrap(store.voyages.first).log, barometer: nil)
            try store.addLogEntry(phoneReef, to: voyage.id)
            let cached = store.voyages.first
            let tap = request(voyage: voyage.id, at: 20)
            let records = tap.records(in: cached, fixes: [], barometer: nil, now: 100)
            XCTAssertEqual(records, [tap.id, phoneReef.id])

            // Sync: the later reef's count given by hand on another device.
            var synced = phoneReef
            synced.fields.reefs = 3
            try store.updateLogEntry(synced, in: voyage.id)
            XCTAssertTrue(try tap.save(in: &store, fixes: [], barometer: nil, now: 100, records: records))
            let log = try XCTUnwrap(store.voyages.first).log
            XCTAssertEqual(log.map(\.id), [log[0].id, tap.id, phoneReef.id])
            XCTAssertEqual(log.map(\.fields.reefs), [0, 1, 3], "the synced count stands")
            XCTAssertFalse(try tap.save(in: &store, fixes: [], barometer: nil, now: 100, records: records), "saved before")

            // A later reef synced in after the records were chosen: refused, to try again.
            let early = request(voyage: voyage.id, at: 15)
            let chosen = early.records(in: store.voyages.first, fixes: [], barometer: nil, now: 100)
            let syncedReef = VoyageQuickLog.entry(.reef, at: 17, recent: [], log: log, barometer: nil)
            try store.addLogEntry(syncedReef, to: voyage.id)
            XCTAssertThrowsError(try early.save(in: &store, fixes: [], barometer: nil, now: 100, records: chosen)) {
                XCTAssertEqual($0 as? VoyageQuickEntry.Refusal, .changedMeanwhile)
            }
            XCTAssertFalse(try XCTUnwrap(store.voyages.first).log.contains { $0.id == early.id }, "nothing written")
            let again = early.records(in: store.voyages.first, fixes: [], barometer: nil, now: 100)
            XCTAssertTrue(try early.save(in: &store, fixes: [], barometer: nil, now: 100, records: again))
        }

        func testAnEntrySentTwiceIsLoggedOnceAndOneForAnotherVoyageIsRefused() throws {
            var store = try VoyageStore(root: root)
            let voyage = try store.createVoyage(named: "Passage")
            let tap = request(.watchChange, voyage: voyage.id, at: 1_000_000)
            let entry = try XCTUnwrap(tap.logEntry(in: store.voyages.first, fixes: [], barometer: nil, now: 1_000_000))
            XCTAssertNil(entry.position)
            try store.addLogEntry(entry, to: voyage.id)
            XCTAssertNil(
                try tap.logEntry(in: store.voyages.first, fixes: [], barometer: nil, now: 1_000_100), "already logged")

            XCTAssertThrowsError(try tap.logEntry(in: nil, fixes: [], barometer: nil, now: 1_000_000)) {
                XCTAssertEqual($0 as? VoyageQuickEntry.Refusal, .unknownVoyage)
            }
            let other = request(voyage: UUID(), at: 1_000_000)
            XCTAssertThrowsError(try other.logEntry(in: store.voyages.first, fixes: [], barometer: nil, now: 1_000_000))
            let ahead = request(voyage: voyage.id, at: 1_000_000 + VoyageQuickEntry.maxAhead + 1)
            XCTAssertThrowsError(try ahead.logEntry(in: store.voyages.first, fixes: [], barometer: nil, now: 1_000_000)) {
                XCTAssertEqual($0 as? VoyageQuickEntry.Refusal, .clockAhead)
            }
            // A tap queued while the phone was out of reach is still taken, late.
            let late = request(voyage: voyage.id, at: 900_000)
            XCTAssertNotNil(try late.logEntry(in: store.voyages.first, fixes: [], barometer: nil, now: 1_000_000))
        }
    }
#endif
