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
            })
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

    /// The live digest replays the recording as History does, and reuses the result.
    func testTheLiveDigestIsHistorysAnalysis() throws {
        let id = UUID()
        let folder = folder(id)
        let meta = RawFormat.Meta(
            sessionId: id, sport: .motorboating, startedAt: 946_684_800, endedAt: 946_684_800 + 600,
            device: .init(kind: "phone", model: "iPhone0,0", os: "iOS 26.0"), app: .init(version: "0", build: "0"))
        let fixes = (0...600).map { second in
            let point = Geo.destination(lat: 10, lon: -30, bearing: 90, distance: Double(second) * 2)
            return GPSFix(
                t: Double(second), latitude: point.lat, longitude: point.lon, horizontalAccuracy: 5, speed: 2,
                course: 90)
        }
        try RawSessionWriter.write(RawSession(meta: meta, gps: fixes, motion: [], hr: [], events: []), to: folder)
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

    func testSpotlightRemovesDeletedSessionsAndIndexesRecoveredOnes() {
        let kept = digest
        var gone = digest
        gone.id = UUID()
        let indexed = [kept.id: kept, gone.id: gone]

        // Deleted: out of History.
        let afterDelete = SessionSpotlight.changes(indexed: indexed, inHistory: [kept.id], analyzed: [kept])
        XCTAssertEqual(afterDelete, SessionSpotlight.Changes(index: [], remove: [gone.id]))

        // Recovered and analyzed again: indexed again.
        let afterRecover = SessionSpotlight.changes(
            indexed: [kept.id: kept], inHistory: [kept.id, gone.id], analyzed: [kept, gone])
        XCTAssertEqual(afterRecover, SessionSpotlight.Changes(index: [gone], remove: []))

        // Back in History but not analyzed yet, or between analyses: nothing to do yet.
        XCTAssertEqual(
            SessionSpotlight.changes(indexed: [kept.id: kept], inHistory: [kept.id, gone.id], analyzed: [kept]),
            SessionSpotlight.Changes())

        // A trim changes the numbers: indexed again.
        var trimmed = kept
        trimmed.distance = 100
        XCTAssertEqual(
            SessionSpotlight.changes(indexed: [kept.id: kept], inHistory: [kept.id], analyzed: [trimmed]),
            SessionSpotlight.Changes(index: [trimmed], remove: []))
    }
}
