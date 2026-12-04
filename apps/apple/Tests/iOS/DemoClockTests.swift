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
            let offset = DemoClock.offset(launch: launch)
            let shown = DemoClock.shown(launch, offset: offset)
            let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: shown)
            XCTAssertEqual([parts.year, parts.month, parts.day, parts.hour, parts.minute], [2025, 6, 16, 12, 0], run)
            // Ninety minutes later on the real clock is ninety minutes later on screen: no jump
            // at the real midnight.
            let later = DemoClock.shown(launch.addingTimeInterval(5_400), offset: offset)
            XCTAssertEqual(later.timeIntervalSince(shown), 5_400, accuracy: 0.001)
        }
    }

    /// Regression (review of #239): the pinned day was built in the device calendar, so a
    /// phone set to the Buddhist calendar pinned year 2025 BE, which is 1482 CE.
    func testPinnedDayIsTheSameInstantWhateverTheDeviceCalendar() {
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = TimeZone(identifier: "UTC")!
        let parts = gregorian.dateComponents([.year, .month, .day, .hour], from: DemoClock.pinnedDate)
        XCTAssertEqual([parts.year, parts.month, parts.day, parts.hour], [2025, 6, 16, 12])
        var buddhist = Calendar(identifier: .buddhist)
        buddhist.timeZone = TimeZone(identifier: "UTC")!
        // Read on a Buddhist-calendar device, the pinned instant is BE 2568: 2025 CE.
        XCTAssertEqual(buddhist.component(.year, from: DemoClock.pinnedDate), 2568)
        XCTAssertEqual(DemoClock.offset(launch: DemoClock.pinnedDate), 0)
        // What the old code did on such a device: year 2025 in that calendar is 1482 CE.
        let old = buddhist.date(from: DateComponents(year: 2025, month: 6, day: 16, hour: 12))!
        XCTAssertEqual(gregorian.component(.year, from: old), 1482)
        XCTAssertNotEqual(old, DemoClock.pinnedDate)
    }

    func testPinnedDayIsInWeatherKitsHistoricalRange() {
        // Sessions days before the pinned day must stay fetchable as historical wind.
        XCTAssertGreaterThan(DemoClock.pinnedDate, Date(timeIntervalSince1970: 1_627_776_000 + 60 * 86_400))
        XCTAssertLessThan(DemoClock.pinnedDate, Date())
    }

    func testLastSessionDayCountsFromThePinnedDay() throws {
        let calendar = Calendar.current
        let pinned = DemoClock.pinnedDate
        let twoDaysBefore = try XCTUnwrap(calendar.date(byAdding: .day, value: -2, to: pinned))
        XCTAssertEqual(LastSessionText.day(pinned, now: pinned), "Today")
        XCTAssertEqual(
            LastSessionText.day(twoDaysBefore, now: pinned),
            twoDaysBefore.formatted(.dateTime.weekday(.abbreviated)))
    }
}

/// Regression (review of #239): `-demoHistory` alone seeded demo sessions into the real
/// library, where sync and Upload Earlier Sessions could pick them up.
final class DemoHistorySeedingTests: XCTestCase {
    func testSeedsOnlyIntoAnIsolatedDemoLibrary() throws {
        let namespace = UUID()
        let isolated = ["MadeGood", "-demoHistory", "-demoHistoryNamespace", namespace.uuidString]
        XCTAssertTrue(DemoHistory.seeds(arguments: isolated))
        XCTAssertTrue(DemoHistory.seeds(arguments: ["MadeGood", "-demoSession"] + isolated.dropFirst()))
        XCTAssertTrue(
            DemoHistory.seeds(arguments: ["MadeGood", "-demoMoments", "-demoHistoryNamespace", namespace.uuidString]))
        XCTAssertEqual(RecordingStore.demoNamespace(arguments: isolated), namespace)

        // Without a namespace the store would be the real library: no seeding, with or
        // without -demoSession.
        for arguments in [
            ["MadeGood", "-demoHistory"],
            ["MadeGood", "-demoSession", "-demoHistory"],
            ["MadeGood", "-demoMoments"],
            ["MadeGood", "-demoHistory", "-demoHistoryNamespace"],
            ["MadeGood", "-demoHistory", "-demoHistoryNamespace", "not-a-uuid"],
            ["MadeGood", "-demoHistoryNamespace", namespace.uuidString],
            ["MadeGood"],
        ] {
            XCTAssertFalse(DemoHistory.seeds(arguments: arguments), "\(arguments)")
            XCTAssertNil(RecordingStore.demoNamespace(arguments: arguments), "\(arguments)")
        }
    }

    func testTheUnitTestRunSeedsNothing() {
        // The test host launches without demo arguments: its store is the real library and
        // seeding is off.
        XCTAssertFalse(DemoHistory.seeds(arguments: ProcessInfo.processInfo.arguments))
        XCTAssertNil(RecordingStore.demoNamespace)
    }
}
