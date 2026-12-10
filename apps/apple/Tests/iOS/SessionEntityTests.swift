import CoreSpotlight
import WaterKit
import XCTest

@testable import MadeGood

/// Sessions for Siri, Shortcuts and Spotlight (#293): the queries over History, the spoken
/// totals, and what Spotlight is given.
final class SessionEntityTests: XCTestCase {
    /// Fixed zone and first weekday, so the tests don't depend on the machine's settings.
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        calendar.firstWeekday = 2  // Monday
        return calendar
    }

    private var root: URL!
    private var history: URL!
    private var deleted: RecentlyDeleted!
    /// Distance (m) per synthetic session, standing in for the analysis.
    private var distances: [UUID: Double] = [:]

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "SessionEntity-" + UUID().uuidString, isDirectory: true)
        history = root.appendingPathComponent("Recordings", isDirectory: true)
        deleted = RecentlyDeleted(directory: root.appendingPathComponent("RecentlyDeleted", isDirectory: true))
        try FileManager.default.createDirectory(at: history, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 10) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    /// A finished synthetic recording in History.
    @discardableResult
    private func recording(_ sport: Sport, at start: Date, distance: Double = 1000) throws -> UUID {
        let id = UUID()
        let begin = start.timeIntervalSince1970
        let meta = RawFormat.Meta(
            sessionId: id, sport: sport, startedAt: begin, endedAt: begin + 3600,
            device: .init(kind: "phone", model: "iPhone0,0", os: "iOS 26.0"), app: .init(version: "0", build: "0"))
        let folder = history.appendingPathComponent(id.uuidString.lowercased(), isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(count: 10).write(to: folder.appendingPathComponent("gps.ndjson.gz"))
        try RawFormat.encodeMeta(meta).write(to: folder.appendingPathComponent(RawFormat.metaFileName))
        distances[id] = distance
        return id
    }

    /// History in the temporary folder; each session's digest is its meta and set distance.
    private var catalog: SessionCatalog {
        let history = history!
        let distances = distances
        return SessionCatalog(
            entries: { RecordingStore.list(in: history) },
            digest: { entry in
                guard let meta = entry.meta, let distance = distances[meta.sessionId] else { return nil }
                return SessionDigest(
                    id: meta.sessionId, sport: meta.sport, startedAt: Date(timeIntervalSince1970: meta.startedAt),
                    distance: distance, duration: 3600, movingTime: 3000)
            },
            membership: Self.membership(of: history))
    }

    /// The session IDs in a test History folder.
    private static func membership(of history: URL) -> @Sendable () -> Set<UUID> {
        { Set(RecordingStore.list(in: history).compactMap { $0.meta?.sessionId }) }
    }

    private func folder(_ id: UUID) -> URL {
        history.appendingPathComponent(id.uuidString.lowercased(), isDirectory: true)
    }

    // MARK: Queries

    func testSessionsAreNewestFirstAndFilterBySportDateAndLimit() throws {
        let oldSail = try recording(.sailing, at: date(2026, 11, 2))
        let kayak = try recording(.kayak, at: date(2026, 11, 20))
        let newSail = try recording(.sailing, at: date(2026, 11, 25))
        let sup = try recording(.sup, at: date(2026, 12, 1))

        XCTAssertEqual(catalog.sessions().map(\.id), [sup, newSail, kayak, oldSail])
        XCTAssertEqual(catalog.sessions(matching: SessionFilter(sports: [.sailing])).map(\.id), [newSail, oldSail])
        XCTAssertEqual(catalog.sessions(limit: 2).map(\.id), [sup, newSail])
        XCTAssertEqual(
            catalog.sessions(matching: SessionFilter(range: date(2026, 11, 20, 0)..<date(2026, 11, 26, 0))).map(\.id),
            [newSail, kayak])
        XCTAssertEqual(catalog.latest(matching: SessionFilter(sports: ActivityOption.paddling.sports))?.id, sup)
        XCTAssertEqual(catalog.latest(matching: SessionFilter(sports: [.sailing]))?.id, newSail)
        XCTAssertNil(catalog.latest(matching: SessionFilter(sports: [.motorboating])))
        XCTAssertEqual(catalog.sessions(ids: [oldSail, sup]).map(\.id), [oldSail, sup], "in the order asked")
    }

    func testDeletedSessionsAreNeverFoundAndRecoveredOnesAre() throws {
        let kept = try recording(.kayak, at: date(2026, 11, 20))
        let gone = try recording(.kayak, at: date(2026, 11, 25))
        let entry = try deleted.moveIn(folder(gone))

        XCTAssertEqual(catalog.sessions().map(\.id), [kept])
        XCTAssertEqual(catalog.sessions(ids: [gone, kept]).map(\.id), [kept])
        XCTAssertEqual(catalog.latest()?.id, kept)
        XCTAssertEqual(catalog.totals(matching: SessionFilter()).count, 1)

        _ = try deleted.restore(entry, to: history)
        XCTAssertEqual(catalog.sessions().map(\.id), [gone, kept])
    }

    func testTheEntityQueryLeavesOutDeletedSessions() async throws {
        let kept = try recording(.kayak, at: date(2026, 11, 20))
        let gone = try recording(.sup, at: date(2026, 11, 25))
        try deleted.moveIn(folder(gone))
        let query = SessionEntityQuery(catalog: catalog)

        let byId = try await query.entities(for: [gone, kept]).map(\.id)
        XCTAssertEqual(byId, [kept])
        let suggested = try await query.suggestedEntities().map(\.id)
        XCTAssertEqual(suggested, [kept])
        let paddling = try await query.entities(matching: "paddle").map(\.id)
        XCTAssertEqual(paddling, [kept])
    }

    /// A synthetic 10-minute motorboat run at 2 m/s that History can replay.
    private func replayableRecording(_ id: UUID = UUID(), startedAt: Double = 946_684_800) throws -> URL {
        let folder = folder(id)
        let meta = RawFormat.Meta(
            sessionId: id, sport: .motorboating, startedAt: startedAt, endedAt: startedAt + 600,
            device: .init(kind: "phone", model: "iPhone0,0", os: "iOS 26.0"), app: .init(version: "0", build: "0"))
        let fixes = (0...600).map { second in
            let point = Geo.destination(lat: 10, lon: -30, bearing: 90, distance: Double(second) * 2)
            return GPSFix(
                t: Double(second), latitude: point.lat, longitude: point.lon, horizontalAccuracy: 5, speed: 2,
                course: 90)
        }
        try RawSessionWriter.write(RawSession(meta: meta, gps: fixes, motion: [], hr: [], events: []), to: folder)
        return folder
    }

    /// The live digest replays the recording as History does, and reuses the result.
    func testTheLiveDigestIsHistorysAnalysis() throws {
        let id = UUID()
        let folder = try replayableRecording(id)
        let entry = RecordingStore.entry(in: folder)
        let cache = DigestCache()

        let digest = try XCTUnwrap(cache.digest(for: entry))
        XCTAssertEqual(digest.id, id)
        XCTAssertEqual(digest.sport, .motorboating)
        XCTAssertEqual(digest.startedAt, Date(timeIntervalSince1970: 946_684_800))
        XCTAssertEqual(digest.distance, 1200, accuracy: 5)
        XCTAssertEqual(digest.movingTime, 600, accuracy: 1)
        XCTAssertEqual(digest.duration, 600, accuracy: 1)

        // Unchanged files: the cached digest, even with the recording unreadable.
        try FileManager.default.removeItem(at: folder.appendingPathComponent("gps.ndjson.gz"))
        XCTAssertEqual(cache.digest(for: entry), digest)
    }

    /// History in the temporary folder, where analyzing `trigger` deletes `victim` (moves it to
    /// Recently Deleted), as a delete on screen can while a question is being answered.
    private func catalog(deleting victim: UUID, whileAnalyzing trigger: UUID) -> SessionCatalog {
        let history = history!
        let deleted = deleted!
        let victimFolder = folder(victim)
        return SessionCatalog(
            entries: { RecordingStore.list(in: history) },
            digest: { entry in
                guard let meta = entry.meta else { return nil }
                if meta.sessionId == trigger, FileManager.default.fileExists(atPath: victimFolder.path) {
                    _ = try? deleted.moveIn(victimFolder)
                }
                return SessionDigest(
                    id: meta.sessionId, sport: meta.sport, startedAt: Date(timeIntervalSince1970: meta.startedAt),
                    distance: 1000, duration: 3600, movingTime: 3000)
            },
            membership: Self.membership(of: history))
    }

    /// Second re-check of #298: the final check went session by session, so the newest could
    /// pass, be deleted while the next one was checked, and still be returned. History is now
    /// read once for the whole answer: every session returned is in that one reading.
    func testTheAnswerChecksHistoryOnceSoADeleteCantLandBetweenChecks() throws {
        let older = try recording(.kayak, at: date(2026, 11, 20))
        let newer = try recording(.kayak, at: date(2026, 11, 25))
        let history = history!
        let deleted = deleted!
        let newerFolder = folder(newer)
        let checks = Counter()
        let readings = Counter()
        let membership = Self.membership(of: history)
        var interleaving = catalog
        // A delete of the newer session that lands during a second check of the older one.
        interleaving.isInHistory = { entry in
            if entry.meta?.sessionId == older, checks.increment() == 2 { _ = try? deleted.moveIn(newerFolder) }
            return SessionCatalog.isStillInHistory(entry)
        }
        interleaving.membership = {
            readings.increment()
            return membership()
        }

        // Each answer is checked as it is given: a later question's delete is not this one's.
        let all = interleaving.sessions().map(\.id)
        XCTAssertTrue(Set(all).isSubset(of: membership()), "returned a session deleted while checking")
        let byID = interleaving.sessions(ids: [newer, older]).map(\.id)
        XCTAssertTrue(Set(byID).isSubset(of: membership()), "returned a session deleted while checking")
        XCTAssertEqual(byID, [older])
        XCTAssertEqual(readings.value, 2, "History read once per answer")
    }

    /// Review of #298: a question lists a session, History moves it to Recently Deleted while
    /// the question is analyzing it, and the (cached) digest still came back, so all-time
    /// totals counted a deleted session.
    func testASessionDeletedWhileAQuestionAnalyzesItIsLeftOut() throws {
        let kept = try recording(.kayak, at: date(2026, 11, 20))
        let gone = try recording(.kayak, at: date(2026, 11, 25))

        XCTAssertEqual(catalog(deleting: gone, whileAnalyzing: gone).totals(matching: SessionFilter()).count, 1)
        XCTAssertEqual(deleted.list().map(\.folderName), [folder(gone).lastPathComponent], "deleted mid-question")
    }

    /// Re-check of #298: the newest session passed its check and was kept, then was deleted
    /// while an older one was analyzed, and still counted.
    func testASessionDeletedWhileALaterOneIsAnalyzedIsLeftOut() throws {
        let older = try recording(.kayak, at: date(2026, 11, 20))
        let newer = try recording(.kayak, at: date(2026, 11, 25))

        let totals = catalog(deleting: newer, whileAnalyzing: older).totals(matching: SessionFilter())
        XCTAssertEqual(deleted.list().map(\.folderName), [folder(newer).lastPathComponent], "deleted mid-question")
        XCTAssertEqual(totals.count, 1)
        XCTAssertEqual(totals.distance, 1000)
    }

    /// The same races for a lookup by IDs: the session asked for first is deleted while the
    /// second is analyzed, and a session is deleted during its own analysis.
    func testALookupByIDLeavesOutSessionsDeletedDuringIt() throws {
        let first = try recording(.sup, at: date(2026, 11, 20))
        let second = try recording(.sup, at: date(2026, 11, 25))
        let third = try recording(.sup, at: date(2026, 11, 27))

        let found = catalog(deleting: first, whileAnalyzing: second).sessions(ids: [first, second, third])
        XCTAssertEqual(found.map(\.id), [second, third])
        XCTAssertEqual(
            catalog(deleting: third, whileAnalyzing: third).sessions(ids: [second, third]).map(\.id), [second])
        XCTAssertEqual(Set(deleted.list().map(\.folderName)), Set([first, third].map { folder($0).lastPathComponent }))
    }

    /// Review of #298: a recording started at 11:55 p.m. Monday and trimmed to start at 12:05
    /// a.m. Tuesday was filtered as Monday's (the recording start) but labeled Tuesday (the
    /// trimmed start). Both now use the recording start, which History shows.
    func testATrimIntoTheNextDayKeepsTheDateHistoryShows() throws {
        let monday = date(2026, 12, 7, 23).addingTimeInterval(55 * 60)
        let entry = RecordingStore.entry(in: try replayableRecording(startedAt: monday.timeIntervalSince1970))
        let source = try XCTUnwrap(SessionLibrary.source(for: entry))
        let loaded = try XCTUnwrap(source.analyze())
        var summary = SessionLibrary.Summary(selection: loaded.selection, isTrimmed: true)
        summary.startedAt = monday.addingTimeInterval(10 * 60)  // 12:05 a.m. Tuesday
        let trimmed = summary

        let digest = try XCTUnwrap(SessionDigest(entry: entry, summary: trimmed))
        XCTAssertEqual(digest.startedAt, monday)
        let history = history!
        let trimmedCatalog = SessionCatalog(
            entries: { RecordingStore.list(in: history) }, digest: { SessionDigest(entry: $0, summary: trimmed) },
            membership: Self.membership(of: history))
        let mondays = trimmedCatalog.sessions(
            matching: SessionFilter(range: date(2026, 12, 7, 0)..<date(2026, 12, 8, 0)))
        XCTAssertEqual(mondays.map(\.id), [digest.id])
        XCTAssertEqual(
            trimmedCatalog.sessions(matching: SessionFilter(range: date(2026, 12, 8, 0)..<date(2026, 12, 9, 0))), [])
        let entity = SessionEntity(
            try XCTUnwrap(mondays.first), display: display(.motorboating), calendar: calendar,
            locale: Locale(identifier: "en_US"))
        XCTAssertEqual(entity.date, "Dec 7, 2026")
    }

    func testRecordingsStillArrivingAreLeftOut() throws {
        let done = try recording(.sailing, at: date(2026, 11, 20))
        // A folder with no readable meta yet, as a watch transfer in progress.
        let arriving = history.appendingPathComponent(UUID().uuidString.lowercased(), isDirectory: true)
        try FileManager.default.createDirectory(at: arriving, withIntermediateDirectories: true)
        try Data(count: 10).write(to: arriving.appendingPathComponent("gps.ndjson.gz"))

        XCTAssertEqual(catalog.sessions().map(\.id), [done])
    }

    func testSportWordsNameTheirSports() {
        XCTAssertEqual(ActivityOption.sports(matching: "Paddle"), [.kayak, .canoe, .sup])
        XCTAssertEqual(ActivityOption.sports(matching: " kayak "), [.kayak])
        XCTAssertEqual(ActivityOption.sports(matching: "sail"), [.sailing])
        XCTAssertEqual(ActivityOption.sports(matching: "paddleboard"), [.sup])
        XCTAssertNil(ActivityOption.sports(matching: "golf"))
        XCTAssertNil(ActivityOption.sports(matching: ""))
    }

    // MARK: Periods

    func testPeriodsAreLocalCalendarPeriods() {
        // Wednesday 9 December 2026.
        let now = date(2026, 12, 9, 15)
        XCTAssertEqual(
            SessionPeriod.today.range(on: now, calendar: calendar), date(2026, 12, 9, 0)..<date(2026, 12, 10, 0))
        XCTAssertEqual(
            SessionPeriod.thisWeek.range(on: now, calendar: calendar), date(2026, 12, 7, 0)..<date(2026, 12, 14, 0))
        XCTAssertEqual(
            SessionPeriod.lastWeek.range(on: now, calendar: calendar), date(2026, 11, 30, 0)..<date(2026, 12, 7, 0))
        XCTAssertEqual(
            SessionPeriod.lastMonth.range(on: now, calendar: calendar), date(2026, 11, 1, 0)..<date(2026, 12, 1, 0))
        XCTAssertEqual(
            SessionPeriod.last7Days.range(on: now, calendar: calendar), date(2026, 12, 3, 0)..<date(2026, 12, 10, 0))
        XCTAssertNil(SessionPeriod.allTime.range(on: now, calendar: calendar))
    }

    func testFindSessionsDatesIncludeBothDays() {
        let range = FindSessionsIntent.days(
            from: date(2026, 12, 1, 18), through: date(2026, 12, 3, 6), calendar: calendar)
        XCTAssertEqual(range, date(2026, 12, 1, 0)..<date(2026, 12, 4, 0))
        XCTAssertNil(FindSessionsIntent.days(from: nil, through: nil, calendar: calendar))
        XCTAssertEqual(
            FindSessionsIntent.days(from: nil, through: date(2026, 12, 3), calendar: calendar)?.upperBound,
            date(2026, 12, 4, 0))
    }

    // MARK: Totals

    private func display(_ sport: Sport) -> LiveDisplay { .standard(for: sport) }

    func testTotalsAreSpokenInTheSportsDisplayUnits() throws {
        try recording(.sailing, at: date(2026, 12, 8), distance: 1852 * 2)
        try recording(.sailing, at: date(2026, 12, 9), distance: 1852 * 1.5)
        try recording(.kayak, at: date(2026, 12, 9), distance: 12_400)
        try recording(.sailing, at: date(2026, 11, 30), distance: 99_999)  // last week
        let week = SessionPeriod.thisWeek.range(on: date(2026, 12, 9, 15), calendar: calendar)

        let sailing = catalog.totals(matching: SessionFilter(sports: ActivityOption.sailing.sports, range: week))
        XCTAssertEqual(sailing.count, 2)
        XCTAssertEqual(sailing.distance, 1852 * 3.5, accuracy: 1e-9)
        XCTAssertEqual(
            SessionAnswers.totals(sailing, activity: .sailing, period: .thisWeek, display: display),
            "Sailing this week: 3.50 nm in 2 sessions, 1 h 40 min moving.")
        let sailed = SessionAnswers.measurement(sailing.distance, unit: .nauticalMiles)
        XCTAssertEqual(sailed.unit, .nauticalMiles)
        XCTAssertEqual(sailed.value, 3.5, accuracy: 1e-9)

        let paddling = catalog.totals(matching: SessionFilter(sports: ActivityOption.paddling.sports, range: week))
        XCTAssertEqual(
            SessionAnswers.totals(paddling, activity: .paddling, period: .thisWeek, display: display),
            "Paddling this week: 12.4 km in 1 session, 50 min moving.")

        // Every sport: the unit most of the sessions use, as History's totals card.
        let all = catalog.totals(matching: SessionFilter(range: week))
        XCTAssertEqual(
            SessionAnswers.totals(all, activity: nil, period: .thisWeek, display: display),
            "On the water this week: 10.2 nm in 3 sessions, 2 h 30 min moving.")
    }

    func testNoSessionsSaySo() {
        XCTAssertEqual(
            SessionAnswers.totals(SessionTotals(), activity: .kayak, period: .lastWeek, display: display),
            "No kayak sessions last week.")
        XCTAssertEqual(
            SessionAnswers.totals(SessionTotals(), activity: .sup, period: .today, display: display),
            "No SUP sessions today.")
        XCTAssertEqual(SessionAnswers.last(nil, activity: nil), "No sessions in History yet.")
    }

    // MARK: Entity and Spotlight

    private let digest = SessionDigest(
        id: UUID(), sport: .sailing, startedAt: Date(timeIntervalSince1970: 1_796_000_000), distance: 1852 * 12.4,
        duration: 5400, movingTime: 4500, maxSpeed10s: 4)

    private func entity() -> SessionEntity {
        SessionEntity(digest, display: display(.sailing), calendar: calendar, locale: Locale(identifier: "en_US"))
    }

    func testTheEntityHoldsTheSummaryInSIWithTheDateOnly() {
        let entity = entity()
        XCTAssertEqual(entity.id, digest.id)
        XCTAssertEqual(entity.sport, .sailing)
        XCTAssertEqual(entity.date, "Nov 29, 2026")
        XCTAssertEqual(entity.distance, Measurement(value: 1852 * 12.4, unit: .meters))
        XCTAssertEqual(entity.duration, Measurement(value: 5400, unit: .seconds))
        XCTAssertEqual(entity.movingTime, Measurement(value: 4500, unit: .seconds))
        XCTAssertEqual(entity.distanceText, "12.4 nm")
        XCTAssertEqual(
            SessionAnswers.last(entity, activity: .sailing),
            "Your last sailing session, Nov 29, 2026: 12.4 nm in 1 h 15 min moving.")
    }

    func testSpotlightGetsTheSportDateAndDistanceAndNoPosition() {
        let attributes = entity().attributeSet
        XCTAssertEqual(attributes.title, "Sailing")
        XCTAssertEqual(attributes.contentDescription, "Nov 29, 2026 · 12.4 nm")
        XCTAssertEqual(attributes.keywords, ["Sailing", "sail", "sailed"])
        XCTAssertNil(attributes.latitude)
        XCTAssertNil(attributes.longitude)
        XCTAssertNil(attributes.altitude)
        XCTAssertNil(attributes.namedLocation)
        XCTAssertNil(attributes.city)
        XCTAssertNil(attributes.stateOrProvince)
        XCTAssertNil(attributes.country)
        XCTAssertNil(attributes.thoroughfare)
        XCTAssertNil(attributes.fullyFormattedAddress)
        XCTAssertNil(attributes.postalCode)
        // Nothing indexed carries the time of day.
        let text = [attributes.title, attributes.displayName, attributes.contentDescription]
            .compactMap { $0 }.joined(separator: " ")
        XCTAssertFalse(text.contains(":"), text)
    }

    // MARK: Spotlight updates

    private func session(_ id: UUID = UUID(), distance: Double = 1000) -> SessionDigest {
        SessionDigest(
            id: id, sport: .kayak, startedAt: date(2026, 12, 1), distance: distance, duration: 3600, movingTime: 3000)
    }

    private var manifestURL: URL { root.appendingPathComponent("Spotlight/ids.json") }

    /// A Spotlight sync over a History whose membership the test sets; retries are immediate.
    @MainActor
    private func spotlight(
        _ index: FakeSpotlightIndex, history: Membership, background: FakeBackgroundActivity? = nil,
        retryDelay: @escaping @Sendable (Int) -> Duration = { _ in .zero }
    ) -> SessionSpotlight {
        SessionSpotlight(
            index: index, manifest: SpotlightManifest(url: manifestURL), membership: { history.ids },
            retryDelay: retryDelay, background: background)
    }

    private func setPermissions(_ url: URL, _ mode: Int) {
        try? FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    private func savedIDs() -> SpotlightManifest.Contents {
        SpotlightManifest(url: manifestURL).load()
    }

    @MainActor
    func testSpotlightFollowsDeletesRecoveriesAndTrims() async throws {
        let fake = FakeSpotlightIndex()
        let a = session()
        let b = session()
        let history = Membership([a.id, b.id])
        let sync = spotlight(fake, history: history)

        sync.update(analyzed: [a, b], listed: [a.id, b.id])
        await sync.settled()
        history.ids = [a.id]
        sync.update(analyzed: [a], listed: [a.id])
        await sync.settled()
        history.ids = [a.id, b.id]
        sync.update(analyzed: [a, b], listed: [a.id, b.id])
        await sync.settled()
        var trimmed = a
        trimmed.distance = 100
        sync.update(analyzed: [trimmed, b], listed: [a.id, b.id])
        await sync.settled()
        // Between analyses: nothing to do.
        sync.update(analyzed: [b], listed: [a.id, b.id])
        await sync.settled()

        let indexed = await fake.indexed
        let removals = await fake.removals
        XCTAssertEqual(indexed.map(Set.init), [[a.id, b.id], [b.id], [a.id]])
        XCTAssertEqual(removals, [[b.id]])
        let removedAll = await fake.removeAllCount
        XCTAssertEqual(removedAll, 1, "first launch: no list yet")
        XCTAssertEqual(savedIDs(), .ids([a.id, b.id]))
    }

    /// Re-check of #298: a failed removal waited for the next History change, so a deleted
    /// session stayed searchable while the screen stayed put. It is now retried with backoff.
    @MainActor
    func testAFailedRemovalIsRetriedWithoutAHistoryChange() async throws {
        let fake = FakeSpotlightIndex()
        let kept = session()
        let gone = session()
        let history = Membership([kept.id, gone.id])
        let sync = spotlight(fake, history: history)
        sync.update(analyzed: [kept, gone], listed: [kept.id, gone.id])
        await sync.settled()

        await fake.failNextRemovals(2)
        history.ids = [kept.id]
        sync.update(analyzed: [kept], listed: [kept.id])
        await sync.settled()

        let removals = await fake.removals
        XCTAssertEqual(removals, [[gone.id], [gone.id], [gone.id]], "two failures, then removed")
        XCTAssertEqual(savedIDs(), .ids([kept.id]))
        XCTAssertEqual(SessionSpotlight.backoff(attempt: 1), .seconds(5))
        XCTAssertEqual(SessionSpotlight.backoff(attempt: 3), .seconds(20))
        XCTAssertEqual(SessionSpotlight.backoff(attempt: 40), .seconds(600))
    }

    /// Re-check of #298: the app stopped after Spotlight accepted a new session but before
    /// the session's ID was saved, and the session was deleted; after relaunch nothing named
    /// it, so it stayed in Spotlight. The ID is now saved before Spotlight is asked.
    @MainActor
    func testASessionIndexedJustBeforeTheAppStopsIsRemovedAfterRelaunch() async throws {
        let first = FakeSpotlightIndex()
        let gone = session()
        let history = Membership([gone.id])
        let launch = spotlight(first, history: history)
        await first.holdNextIndex()
        launch.update(analyzed: [gone], listed: [gone.id])
        await first.waitForHeldIndex()
        // Spotlight has the session; the app stops here. Later, the session is deleted.
        history.ids = []

        let second = FakeSpotlightIndex()
        let relaunch = spotlight(second, history: history)
        relaunch.requestPass()
        await relaunch.settled()

        let removals = await second.removals
        XCTAssertEqual(removals, [[gone.id]])
        let removedAll = await second.removeAllCount
        XCTAssertEqual(removedAll, 0)
        XCTAssertEqual(savedIDs(), .ids([]))
        await first.release()
    }

    /// Re-check of #298: an unreadable list (or none) meant "nothing indexed", stranding
    /// whatever Spotlight held. Now Spotlight is cleared of the app's sessions and History is
    /// indexed afresh.
    @MainActor
    func testAnUnreadableOrMissingListClearsSpotlightAndIndexesHistoryAgain() async throws {
        let kept = session()
        try FileManager.default.createDirectory(
            at: manifestURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not a list".utf8).write(to: manifestURL)

        for _ in 0..<2 {
            let fake = FakeSpotlightIndex()
            let sync = spotlight(fake, history: Membership([kept.id]))
            sync.update(analyzed: [kept], listed: [kept.id])
            await sync.settled()
            let removedAll = await fake.removeAllCount
            let indexed = await fake.indexed
            XCTAssertEqual(removedAll, 1)
            XCTAssertEqual(indexed, [[kept.id]])
            XCTAssertEqual(savedIDs(), .ids([kept.id]))
            try FileManager.default.removeItem(at: manifestURL)  // missing, the second time
        }
    }

    /// Re-check of #298: an update queued behind a slow one still indexed a session from its
    /// older snapshot after the session was deleted. Each pass now reads History as it is.
    @MainActor
    func testAQueuedUpdateNeverIndexesASessionDeletedSince() async throws {
        let fake = FakeSpotlightIndex()
        let slow = session()
        let gone = session()
        let history = Membership([slow.id, gone.id])
        let sync = spotlight(fake, history: history)

        await fake.holdNextIndex()
        sync.update(analyzed: [slow], listed: [slow.id, gone.id])
        await fake.waitForHeldIndex()
        sync.update(analyzed: [slow, gone], listed: [slow.id, gone.id])  // queued
        // Deleted before the queued update runs, and before History's own update arrives.
        history.ids = [slow.id]
        await fake.release()
        await sync.settled()

        var indexed = await fake.indexed
        XCTAssertEqual(indexed, [[slow.id]])
        XCTAssertEqual(savedIDs(), .ids([slow.id]))

        sync.update(analyzed: [slow], listed: [slow.id])
        await sync.settled()
        indexed = await fake.indexed
        XCTAssertEqual(indexed, [[slow.id]])
    }

    /// Second re-check of #298: Spotlight work stopped when the app left the screen, so a retry
    /// just after a failure waited for the next launch. A background task now covers a running
    /// pass and a waiting retry, and ends as soon as they do.
    @MainActor
    func testABackgroundTaskCoversAPassAndItsRetryAndEndsAfter() async throws {
        let fake = FakeSpotlightIndex()
        let background = FakeBackgroundActivity()
        let kept = session()
        let gone = session()
        let history = Membership([kept.id, gone.id])
        let sync = spotlight(fake, history: history, background: background)

        await fake.holdNextIndex()
        sync.update(analyzed: [kept, gone], listed: [kept.id, gone.id])
        await fake.waitForHeldIndex()
        XCTAssertEqual(background.active, 1, "held while the pass runs")
        await fake.release()
        await sync.settled()
        XCTAssertEqual(background.active, 0, "ended once the pass is done")

        await fake.failNextRemovals(1)
        history.ids = [kept.id]
        sync.update(analyzed: [kept], listed: [kept.id])
        await sync.settled()
        let removals = await fake.removals
        XCTAssertEqual(removals, [[gone.id], [gone.id]])
        XCTAssertEqual(background.begun, 2, "one for each burst of work, the retry included")
        XCTAssertEqual(background.active, 0)
    }

    /// Second re-check of #298: a list that was there but unreadable for now (file protection
    /// before the first unlock) was taken for a missing one, clearing Spotlight. Now the pass
    /// waits for it.
    @MainActor
    func testAListUnreadableForNowIsWaitedForNotReset() async throws {
        let fake = FakeSpotlightIndex()
        let kept = session()
        let gone = session()
        try SpotlightManifest(url: manifestURL).save([kept.id, gone.id])
        let manifest = manifestURL
        setPermissions(manifest, 0o000)
        defer { setPermissions(manifest, 0o644) }
        XCTAssertEqual(SpotlightManifest(url: manifest).load(), .unavailable)
        let sync = spotlight(
            fake, history: Membership([kept.id]),
            retryDelay: { attempt in
                if attempt >= 2 {
                    try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: manifest.path)
                }
                return .zero
            })

        sync.update(analyzed: [kept], listed: [kept.id])
        await sync.settled()

        let removedAll = await fake.removeAllCount
        let removals = await fake.removals
        XCTAssertEqual(removedAll, 0)
        XCTAssertEqual(removals, [[gone.id]])
        XCTAssertEqual(savedIDs(), .ids([kept.id]))
    }

    /// Second re-check of #298: when Spotlight was cleared but the new list couldn't be
    /// written, every retry cleared Spotlight again. It is cleared once; retries write the list.
    @MainActor
    func testSpotlightIsClearedOnceWhileItsNewListWaitsToBeWritten() async throws {
        let fake = FakeSpotlightIndex()
        let kept = session()
        let folder = manifestURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        setPermissions(folder, 0o555)
        defer { setPermissions(folder, 0o755) }
        let sync = spotlight(
            fake, history: Membership([kept.id]),
            retryDelay: { attempt in
                if attempt >= 3 {
                    try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
                }
                return .zero
            })

        sync.update(analyzed: [kept], listed: [kept.id])
        await sync.settled()

        let removedAll = await fake.removeAllCount
        let indexed = await fake.indexed
        XCTAssertEqual(removedAll, 1)
        XCTAssertEqual(indexed, [[kept.id]])
        XCTAssertEqual(savedIDs(), .ids([kept.id]))
    }

    func testTheListIsNotBackedUp() throws {
        try SpotlightManifest(url: manifestURL).save([UUID()])
        XCTAssertEqual(try manifestURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int { lock.withLock { count } }

    @discardableResult
    func increment() -> Int {
        lock.withLock {
            count += 1
            return count
        }
    }
}

/// Background tasks begun and ended, on the main actor as UIKit's are.
@MainActor
private final class FakeBackgroundActivity: BackgroundActivity {
    private(set) var begun = 0
    private(set) var active = 0

    func begin(expired: @escaping @MainActor @Sendable () -> Void) -> Int {
        begun += 1
        active += 1
        return begun
    }

    func end(_ id: Int) {
        active -= 1
    }
}

/// History's session IDs, which a test changes between Spotlight passes.
private final class Membership: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Set<UUID>

    init(_ ids: Set<UUID>) { stored = ids }

    var ids: Set<UUID> {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

/// Records what the app sends Spotlight. Removals can be made to fail, and an index call can
/// be held mid-flight (Spotlight has the sessions; the call hasn't returned).
private actor FakeSpotlightIndex: SessionSpotlightIndex {
    private(set) var indexed: [[UUID]] = []
    private(set) var removals: [[UUID]] = []
    private(set) var removeAllCount = 0
    private var failingRemovals = 0
    private var holdsNextIndex = false
    private var held: CheckedContinuation<Void, Never>?
    private var heldWaiters: [CheckedContinuation<Void, Never>] = []

    func failNextRemovals(_ count: Int) { failingRemovals = count }

    func holdNextIndex() { holdsNextIndex = true }

    func waitForHeldIndex() async {
        if held != nil { return }
        await withCheckedContinuation { heldWaiters.append($0) }
    }

    func release() {
        held?.resume()
        held = nil
    }

    func index(_ sessions: [SessionEntity]) async throws {
        indexed.append(sessions.map(\.id))
        if holdsNextIndex {
            holdsNextIndex = false
            await withCheckedContinuation { continuation in
                held = continuation
                heldWaiters.forEach { $0.resume() }
                heldWaiters = []
            }
        }
    }

    func remove(_ ids: [UUID]) async throws {
        removals.append(ids)
        if failingRemovals > 0 {
            failingRemovals -= 1
            throw CocoaError(.fileWriteUnknown)
        }
    }

    func removeAll() async throws {
        removeAllCount += 1
    }
}
