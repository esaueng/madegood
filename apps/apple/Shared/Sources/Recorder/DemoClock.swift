import Foundation

/// "Now" for the dates the screens show. Demo runs (`-demoSession` or `-demoHistory` in a
/// Debug build: the UI tests and the App Store and website screenshots) move it to a fixed,
/// made-up day, so a capture never reveals the day it was made: the demo sessions' dates,
/// the start screen's date and History's relative dates and periods all count from it.
/// Recording, timers and the weather caches keep the real clock. Release builds always use
/// the real date.
enum DemoClock {
    /// The pinned launch time: Monday 16 June 2025 at noon UTC (16 June in every time zone
    /// from UTC-11 to UTC+11). Synthetic, and in the past so the demo sessions stay inside
    /// WeatherKit's historical range (from August 2021). Built in the Gregorian calendar, not
    /// the device's: in the Buddhist calendar, year 2025 is 1482 CE.
    static let pinnedDate: Date = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar.date(from: DateComponents(year: 2025, month: 6, day: 16, hour: 12))!
    }()

    /// Whether a launch with these arguments pins the date (always false in Release).
    static func isPinned(arguments: [String]) -> Bool {
        #if DEBUG
            arguments.contains(DemoFeed.launchArgument) || arguments.contains("-demoHistory")
        #else
            false
        #endif
    }

    /// How far demo time is from the real clock, fixed at the first use so demo time runs on
    /// steadily (no jump at midnight); nil when nothing is pinned.
    private static let launchOffset: TimeInterval? =
        isPinned(arguments: ProcessInfo.processInfo.arguments) ? offset(launch: Date()) : nil

    /// The date to show for `real` (default: the current time).
    static func date(_ real: Date = Date()) -> Date {
        shown(real, offset: launchOffset)
    }

    /// `real` moved by `offset`, or `real` itself when nothing is pinned.
    static func shown(_ real: Date, offset: TimeInterval?) -> Date {
        guard let offset else { return real }
        return real.addingTimeInterval(offset)
    }

    /// The offset that puts `launch` at the pinned time.
    static func offset(launch: Date) -> TimeInterval {
        pinnedDate.timeIntervalSince(launch)
    }

    /// Now in the screens' terms.
    static var now: Date { date() }
}
