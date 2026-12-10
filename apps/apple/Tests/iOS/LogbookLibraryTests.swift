import WaterKit
import XCTest

@testable import MadeGood

/// The logbook answers from History as the library has it: a session moved to Recently
/// Deleted is no longer counted or linked, and counts again once recovered.
@MainActor
final class LogbookLibraryTests: XCTestCase {
    private var sessionId: UUID!

    override func setUp() {
        sessionId = UUID()
    }

    override func tearDown() {
        let library = SessionLibrary()
        library.reload()
        for item in library.items where item.entry.meta?.sessionId == sessionId {
            try? library.delete(item)
        }
        library.reload()
        for item in library.deleted where item.entry.meta?.sessionId == sessionId {
            try? library.deletePermanently(item)
        }
    }

    /// A short synthetic kayak session in History, around a fake origin in open water.
    @discardableResult
    private func record(startedAt start: Double, duration: Int = 180) throws -> RawSession {
        var gps: [GPSFix] = []
        var (lat, lon) = (10.0, -30.0)
        for second in 0...duration {
            gps.append(
                GPSFix(t: Double(second), latitude: lat, longitude: lon, horizontalAccuracy: 5, speed: 2, course: 90))
            (lat, lon) = Geo.destination(lat: lat, lon: lon, bearing: 90, distance: 2)
        }
        let meta = RawFormat.Meta(
            sessionId: sessionId, sport: .kayak, startedAt: start, endedAt: start + Double(duration),
            device: RawFormat.Device(kind: "phone", model: "Test", os: "iOS"),
            app: RawFormat.App(version: "0", build: "test"))
        let events = [SessionEvent(t: 0, type: .start), SessionEvent(t: Double(duration), type: .stop)]
        let session = RawSession(meta: meta, gps: gps, motion: [], hr: [], events: events)
        try RawSessionWriter.write(session, to: RecordingStore.folder(for: sessionId))
        return session
    }

    /// Reloads until the session's summary is in (the analysis runs in the background).
    private func waitForSummary(
        _ library: SessionLibrary, trimmed: Bool = false
    ) async throws -> SessionLibrary.Item {
        for _ in 0..<100 {
            library.reload()
            if let item = library.items.first(where: { $0.entry.meta?.sessionId == sessionId }),
                let summary = item.summary, summary.isTrimmed == trimmed
            {
                return item
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        struct NotAnalyzed: Error {}
        XCTFail("the session was not analyzed in time")
        throw NotAnalyzed()
    }

    private func logbookSessionIds(_ library: SessionLibrary) -> [UUID] {
        LogbookSession.sessions(in: library.items).sessions.map(\.sessionId)
    }

    func testADeletedSessionIsNotCountedUntilRecovered() async throws {
        // A date far from any real session, so the period holds only this one.
        let start = 946_684_800.0  // 2000-01-01
        try record(startedAt: start)
        let library = SessionLibrary()
        let item = try await waitForSummary(library)
        XCTAssertTrue(logbookSessionIds(library).contains(sessionId))

        let query = LogbookQuery(
            sport: .sport(.kayak), metric: .sessions, aggregation: .count,
            period: .months(from: 1, through: 1, year: 2000))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        func count() -> Int {
            let answer = LogbookExecutor().answer(
                query, sessions: LogbookSession.sessions(in: library.items).sessions, now: .now, calendar: calendar)
            if case .count(let sessions) = answer { return sessions.count }
            return 0
        }
        XCTAssertEqual(count(), 1)

        try library.delete(item)
        XCTAssertTrue(library.deleted.contains { $0.entry.meta?.sessionId == sessionId }, "in Recently Deleted")
        XCTAssertFalse(logbookSessionIds(library).contains(sessionId))
        XCTAssertEqual(count(), 0)

        let deleted = try XCTUnwrap(library.deleted.first { $0.entry.meta?.sessionId == sessionId })
        try library.recover(deleted)
        _ = try await waitForSummary(library)
        XCTAssertEqual(count(), 1)
    }

    /// #312: a ten-minute session with three minutes trimmed from the middle. History and
    /// session detail show 7:00; the logbook's session time must too, not the replay clock's
    /// 10:00, which still spans the removed interval.
    func testAnInteriorTrimIsLeftOutOfSessionTime() async throws {
        // February, so the deletion test's January count never sees it.
        let start = 949_363_200.0  // 2000-02-01
        let session = try record(startedAt: start, duration: 600)
        let library = SessionLibrary()
        let untrimmed = try await waitForSummary(library)

        // Save the trim as the trim editor does, with the summary session detail computes.
        let trim = try SessionTrim(start: 0, end: 600, removing: [240...420])
        let source = try XCTUnwrap(SessionLibrary.source(for: untrimmed.id))
        var trimmedSource = source
        trimmedSource.savedTrim = .trimmed(trim)
        let loaded = try XCTUnwrap(trimmedSource.analyze())
        _ = try library.updateTrim(
            trim, for: session, source: source,
            summary: SessionLibrary.Summary(selection: loaded.selection, isTrimmed: true))
        let item = try await waitForSummary(library, trimmed: true)
        let history = try XCTUnwrap(item.summary)
        XCTAssertEqual(history.totalTime, 420, accuracy: 1, "History shows 7:00")

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let sessions = LogbookSession.sessions(in: library.items).sessions.filter { $0.sessionId == sessionId }
        func answer(_ metric: LogbookMetric, _ aggregation: LogbookAggregation) -> Double? {
            let query = LogbookQuery(
                sport: .sport(.kayak), metric: metric, aggregation: aggregation,
                period: .months(from: 2, through: 2, year: 2000))
            switch LogbookExecutor().answer(query, sessions: sessions, now: .now, calendar: calendar) {
            case .total(let value, let sessions), .best(let value, let sessions):
                XCTAssertEqual(sessions.map(\.sessionId), [sessionId])
                return value
            default:
                XCTFail("no \(metric) answer")
                return nil
            }
        }

        XCTAssertEqual(answer(.elapsed, .total), history.totalTime)
        XCTAssertEqual(answer(.elapsed, .best), history.totalTime)
        // The other totals already leave the cut out; they stay History's numbers.
        XCTAssertEqual(answer(.distance, .total), history.metrics.distance)
        XCTAssertEqual(answer(.movingTime, .total), history.metrics.movingTime)
        XCTAssertEqual(answer(.maxSpeed2s, .best), history.metrics.maxSpeed2s)
        XCTAssertLessThan(history.metrics.movingTime, 421, "moving time leaves the cut out")
    }
}
