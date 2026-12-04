import XCTest

@testable import MadeGood

/// Regression (review of #239): demo dates counted back from the day the UI tests ran, so the
/// App Store and website screenshots revealed when they were captured.
final class DemoClockTests: XCTestCase {
    func testDemoLaunchesPinTheDateAndOthersDoNot() {
        XCTAssertTrue(DemoClock.isPinned(arguments: ["MadeGood", "-demoSession"]))
        XCTAssertTrue(DemoClock.isPinned(arguments: ["MadeGood", "-demoHistory"]))
        XCTAssertFalse(DemoClock.isPinned(arguments: ["MadeGood"]))
        // The unit tests launch without demo arguments, so they see the real date.
        let real = Date()
        XCTAssertEqual(DemoClock.date(real), real)
        XCTAssertEqual(DemoClock.shown(real, offset: nil), real)
    }

    func testEveryRunShowsTheSamePinnedDayAndTimeRunsOn() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let formatter = ISO8601DateFormatter()
        for run in ["2026-12-04T09:15:00Z", "2031-03-01T23:59:00Z"] {
            let launch = try XCTUnwrap(formatter.date(from: run))
            let offset = try XCTUnwrap(DemoClock.offset(launch: launch, calendar: calendar))
            let shown = DemoClock.shown(launch, offset: offset)
            let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: shown)
            XCTAssertEqual([parts.year, parts.month, parts.day, parts.hour, parts.minute], [2025, 6, 16, 12, 0], run)
            // Ninety minutes later on the real clock is ninety minutes later on screen: no jump
            // at the real midnight.
            let later = DemoClock.shown(launch.addingTimeInterval(5_400), offset: offset)
            XCTAssertEqual(later.timeIntervalSince(shown), 5_400, accuracy: 0.001)
        }
    }

    func testPinnedDayIsInWeatherKitsHistoricalRange() throws {
        // Sessions days before the pinned day must stay fetchable as historical wind.
        let pinned = try XCTUnwrap(Calendar.current.date(from: DemoClock.pinnedComponents))
        XCTAssertGreaterThan(pinned, Date(timeIntervalSince1970: 1_627_776_000 + 60 * 86_400))
        XCTAssertLessThan(pinned, Date())
    }

    func testLastSessionDayCountsFromThePinnedDay() throws {
        let calendar = Calendar.current
        let pinned = try XCTUnwrap(calendar.date(from: DemoClock.pinnedComponents))
        let twoDaysBefore = try XCTUnwrap(calendar.date(byAdding: .day, value: -2, to: pinned))
        XCTAssertEqual(LastSessionText.day(pinned, now: pinned), "Today")
        XCTAssertEqual(
            LastSessionText.day(twoDaysBefore, now: pinned),
            twoDaysBefore.formatted(.dateTime.weekday(.abbreviated)))
    }
}
