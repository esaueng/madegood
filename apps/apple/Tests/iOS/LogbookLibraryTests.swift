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
    private func record(startedAt start: Double) throws {
        var gps: [GPSFix] = []
        var (lat, lon) = (10.0, -30.0)
        for second in 0...180 {
            gps.append(
                GPSFix(t: Double(second), latitude: lat, longitude: lon, horizontalAccuracy: 5, speed: 2, course: 90))
            (lat, lon) = Geo.destination(lat: lat, lon: lon, bearing: 90, distance: 2)
        }
        let meta = RawFormat.Meta(
            sessionId: sessionId, sport: .kayak, startedAt: start, endedAt: start + 180,
            device: RawFormat.Device(kind: "phone", model: "Test", os: "iOS"),
            app: RawFormat.App(version: "0", build: "test"))
        let events = [SessionEvent(t: 0, type: .start), SessionEvent(t: 180, type: .stop)]
        try RawSessionWriter.write(
            RawSession(meta: meta, gps: gps, motion: [], hr: [], events: events),
            to: RecordingStore.folder(for: sessionId))
    }

    /// Reloads until the session's summary is in (the analysis runs in the background).
    private func waitForSummary(_ library: SessionLibrary) async throws -> SessionLibrary.Item {
        for _ in 0..<100 {
            library.reload()
            if let item = library.items.first(where: { $0.entry.meta?.sessionId == sessionId }), item.summary != nil {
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
}
