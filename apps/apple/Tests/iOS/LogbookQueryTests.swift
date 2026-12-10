import WaterKit
import XCTest

@testable import MadeGood

/// The logbook's query check, executor and chips (docs/on-device-ai.md). No model here: the
/// model's only output is a `LogbookQueryDraft`, and these drafts stand in for it.
final class LogbookQueryTests: XCTestCase {
    /// Fixed zone, locale and first weekday, so nothing depends on the machine's settings.
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        calendar.locale = Locale(identifier: "en_US")
        calendar.firstWeekday = 2
        return calendar
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 10) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    private let metric = LiveDisplay(speed: .knots, distance: .metric)

    private func session(
        _ sport: Sport, _ startedAt: Date, distance: Double = 1000, movingTime: Double = 600,
        max10s: Double? = 3, tacks: Int? = nil
    ) -> LogbookSession {
        var metrics = SessionEngine(sport: sport).snapshot
        metrics.distance = distance
        metrics.movingTime = movingTime
        metrics.elapsed = movingTime + 60
        metrics.maxSpeed10s = max10s
        if let tacks { metrics.sailing = LiveSailing(tacks: tacks) }
        let id = UUID()
        return LogbookSession(
            id: URL(fileURLWithPath: "/tmp/\(id.uuidString)"), sessionId: id, sport: sport, startedAt: startedAt,
            metrics: metrics, totalTime: metrics.elapsed)
    }

    private func answer(_ query: LogbookQuery, _ sessions: [LogbookSession], now: Date? = nil) -> LogbookAnswer {
        LogbookExecutor().answer(query, sessions: sessions, now: now ?? date(2026, 12, 10), calendar: calendar)
    }

    // MARK: Draft check

    private func draft(
        sport: String = "any", metric: String = "distance", aggregation: String = "total", period: String = "all"
    ) -> LogbookQueryDraft {
        LogbookQueryDraft(answerable: true, sport: sport, metric: metric, aggregation: aggregation, period: period)
    }

    func testAWellFormedDraftBecomesAQuery() throws {
        var autumn = draft(sport: "sup", metric: "maxSpeed10s", aggregation: "best", period: "months")
        autumn.fromMonth = 9
        autumn.throughMonth = 11
        autumn.minimumDistance = 2
        autumn.distanceUnit = "nm"
        autumn.minimumMinutes = 30
        XCTAssertEqual(
            try LogbookQuery(draft: autumn, latestYear: 2026),
            LogbookQuery(
                sport: .sport(.sup), metric: .maxSpeed10s, aggregation: .best,
                period: .months(from: 9, through: 11, year: nil),
                filters: LogbookFilters(minimumDistance: 3704, minimumMovingTime: 1800)))
    }

    func testTheModelDecliningIsNotAnswerable() {
        var declined = draft()
        declined.answerable = false
        XCTAssertThrowsError(try LogbookQuery(draft: declined, latestYear: 2026)) {
            XCTAssertEqual($0 as? LogbookQueryError, .notAnswerable)
        }
    }

    func testMalformedFieldsAreRejected() {
        var lastDays = draft(period: "lastDays")
        lastDays.days = 0
        var months = draft(period: "months")
        months.fromMonth = 13
        months.throughMonth = 2
        var year = draft(period: "months")
        year.fromMonth = 1
        year.throughMonth = 2
        year.year = 26
        var unit = draft()
        unit.minimumDistance = 5
        unit.distanceUnit = "furlong"
        var negative = draft()
        negative.minimumMinutes = -1
        var infinite = draft()
        infinite.minimumDistance = .infinity
        let cases: [(LogbookQueryDraft, String)] = [
            (draft(sport: "surfing"), "sport"), (draft(metric: "vmg"), "metric"),
            (draft(aggregation: "average"), "aggregation"), (draft(period: "autumn"), "period"),
            (lastDays, "days"), (months, "months"), (year, "year"), (unit, "distanceUnit"),
            (negative, "minimumMinutes"), (infinite, "minimumDistance"),
        ]
        for (draft, field) in cases {
            XCTAssertThrowsError(try LogbookQuery(draft: draft, latestYear: 2026), field) {
                XCTAssertEqual($0 as? LogbookQueryError, .malformed(field))
            }
        }
    }

    func testCombinationsThatMeanNothingAreUnsupported() {
        for draft in [
            draft(metric: "maxSpeed10s", aggregation: "total"), draft(metric: "heartRateMax", aggregation: "total"),
            draft(metric: "sessions", aggregation: "best"), draft(metric: "distance", aggregation: "count"),
            draft(metric: "sessions", aggregation: "total"),
        ] {
            XCTAssertThrowsError(
                try LogbookQuery(draft: draft, latestYear: 2026), "\(draft.metric) \(draft.aggregation)"
            ) {
                XCTAssertEqual($0 as? LogbookQueryError, .unsupportedCombination)
            }
        }
    }

    /// "How many tacks" reads as a count of tacks: a total.
    func testACountOfManeuversIsTheirTotal() throws {
        XCTAssertEqual(
            try LogbookQuery(draft: draft(sport: "sailing", metric: "tacks", aggregation: "count"), latestYear: 2026),
            LogbookQuery(sport: .sport(.sailing), metric: .tacks, aggregation: .total))
    }

    // MARK: Periods

    func testPeriodsResolveAgainstTheLocalCalendar() {
        let now = date(2026, 12, 10, 15)
        func range(_ period: LogbookPeriod) -> Range<Date>? { period.range(now: now, calendar: calendar) }
        XCTAssertNil(range(.allTime))
        XCTAssertEqual(range(.lastDays(7)), date(2026, 12, 4, 0)..<date(2026, 12, 11, 0))
        XCTAssertEqual(range(.lastDays(1)), date(2026, 12, 10, 0)..<date(2026, 12, 11, 0))
        XCTAssertEqual(range(.thisWeek), date(2026, 12, 7, 0)..<date(2026, 12, 14, 0))
        XCTAssertEqual(range(.thisMonth), date(2026, 12, 1, 0)..<date(2027, 1, 1, 0))
        XCTAssertEqual(range(.lastMonth), date(2026, 11, 1, 0)..<date(2026, 12, 1, 0))
        XCTAssertEqual(range(.thisYear), date(2026, 1, 1, 0)..<date(2027, 1, 1, 0))
        XCTAssertEqual(range(.lastYear), date(2025, 1, 1, 0)..<date(2026, 1, 1, 0))
        XCTAssertEqual(range(.months(from: 9, through: 11, year: nil)), date(2026, 9, 1, 0)..<date(2026, 12, 1, 0))
        XCTAssertEqual(range(.months(from: 9, through: 11, year: 2024)), date(2024, 9, 1, 0)..<date(2024, 12, 1, 0))
        XCTAssertEqual(range(.months(from: 3, through: 3, year: nil)), date(2026, 3, 1, 0)..<date(2026, 4, 1, 0))
    }

    /// Without a year, the latest span that has begun: in February, "autumn" is last year's,
    /// and "winter" (December to February) is the one going on, begun last December.
    func testMonthsWithoutAYearAreTheLatestThatHasBegun() {
        let february = date(2027, 2, 14)
        XCTAssertEqual(
            LogbookPeriod.months(from: 9, through: 11, year: nil).range(now: february, calendar: calendar),
            date(2026, 9, 1, 0)..<date(2026, 12, 1, 0))
        XCTAssertEqual(
            LogbookPeriod.months(from: 12, through: 2, year: nil).range(now: february, calendar: calendar),
            date(2026, 12, 1, 0)..<date(2027, 3, 1, 0))
    }

    // MARK: Executor

    func testBestIsTheHighestWithItsSession() {
        let slow = session(.sup, date(2026, 10, 1), max10s: 2.5)
        let fast = session(.sup, date(2026, 9, 3), max10s: 3.4)
        let otherSport = session(.kayak, date(2026, 10, 2), max10s: 5)
        let outside = session(.sup, date(2026, 8, 31), max10s: 9)
        let query = LogbookQuery(
            sport: .sport(.sup), metric: .maxSpeed10s, aggregation: .best,
            period: .months(from: 9, through: 11, year: nil))
        XCTAssertEqual(answer(query, [slow, fast, otherSport, outside]), .best(value: 3.4, sessions: [fast]))
    }

    /// Exact ties share the best, newest first.
    func testTiesShareTheBest() {
        let older = session(.kayak, date(2026, 5, 1), distance: 8000)
        let newer = session(.kayak, date(2026, 6, 1), distance: 8000)
        let shorter = session(.kayak, date(2026, 7, 1), distance: 7999)
        XCTAssertEqual(
            answer(LogbookQuery(metric: .distance, aggregation: .best), [older, shorter, newer]),
            .best(value: 8000, sessions: [newer, older]))
    }

    func testTotalAndCountOverPaddlingThisMonth() {
        let kayak = session(.kayak, date(2026, 12, 2), distance: 5000)
        let sup = session(.sup, date(2026, 12, 9), distance: 3000)
        let sailing = session(.sailing, date(2026, 12, 3), distance: 20000)
        let lastMonth = session(.canoe, date(2026, 11, 30, 23), distance: 4000)
        let sessions = [kayak, sup, sailing, lastMonth]
        XCTAssertEqual(
            answer(
                LogbookQuery(sport: .paddling, metric: .distance, aggregation: .total, period: .thisMonth), sessions),
            .total(value: 8000, sessions: [sup, kayak]))
        XCTAssertEqual(
            answer(
                LogbookQuery(sport: .paddling, metric: .sessions, aggregation: .count, period: .thisMonth), sessions),
            .count(sessions: [sup, kayak]))
    }

    func testListIsHighestFirstWithTiesNewestFirst() {
        let a = session(.sailing, date(2026, 1, 1), movingTime: 600)
        let b = session(.sailing, date(2026, 2, 1), movingTime: 1200)
        let c = session(.sailing, date(2026, 3, 1), movingTime: 600)
        XCTAssertEqual(
            answer(LogbookQuery(metric: .movingTime, aggregation: .list), [a, b, c]),
            .list([.init(session: b, value: 1200), .init(session: c, value: 600), .init(session: a, value: 600)]))
        XCTAssertEqual(
            answer(LogbookQuery(metric: .sessions, aggregation: .list), [a, b, c]),
            .list([.init(session: c, value: 1), .init(session: b, value: 1), .init(session: a, value: 1)]))
    }

    /// Filters are SI: a 5 km minimum keeps 5000 m and drops 4999 m.
    func testFiltersAreInclusiveAndSI() {
        let long = session(.kayak, date(2026, 6, 1), distance: 5000, movingTime: 1800)
        let short = session(.kayak, date(2026, 6, 2), distance: 4999, movingTime: 3600)
        let brief = session(.kayak, date(2026, 6, 3), distance: 9000, movingTime: 1799)
        let query = LogbookQuery(
            metric: .sessions, aggregation: .count,
            filters: LogbookFilters(minimumDistance: 5000, minimumMovingTime: 1800))
        XCTAssertEqual(answer(query, [long, short, brief]), .count(sessions: [long]))
    }

    /// Sessions without the metric (no sailing data, no top speed) aren't counted as zero.
    func testSessionsWithoutTheMetricAreLeftOut() {
        let sailing = session(.sailing, date(2026, 6, 1), tacks: 4)
        let otherSailing = session(.sailing, date(2026, 6, 2), tacks: 7)
        let kayak = session(.kayak, date(2026, 6, 3), max10s: nil)
        XCTAssertEqual(
            answer(LogbookQuery(metric: .tacks, aggregation: .total), [sailing, otherSailing, kayak]),
            .total(value: 11, sessions: [otherSailing, sailing]))
        XCTAssertEqual(
            answer(LogbookQuery(sport: .sport(.kayak), metric: .maxSpeed10s, aggregation: .best), [kayak]), .noSessions)
    }

    func testNoMatchingSessions() {
        XCTAssertEqual(answer(LogbookQuery(metric: .distance, aggregation: .total, period: .thisWeek), []), .noSessions)
    }

    /// The hook for #249: a record metric is unavailable until a records source provides it,
    /// then answers from it.
    func testRecordMetricsWaitForTheRecordsStore() {
        let sup = session(.sup, date(2026, 10, 1))
        let query = LogbookQuery(sport: .sport(.sup), metric: .best1km, aggregation: .best)
        XCTAssertEqual(answer(query, [sup]), .unavailableMetric(.best1km))

        struct Records: LogbookRecordValues {
            let values: [UUID: Double]
            var metrics: Set<LogbookMetric> { [.best1km] }
            func value(_ metric: LogbookMetric, sessionId: UUID) -> Double? { values[sessionId] }
        }
        let executor = LogbookExecutor(records: Records(values: [sup.sessionId: 2.8]))
        XCTAssertEqual(
            executor.answer(query, sessions: [sup], now: date(2026, 12, 10), calendar: calendar),
            .best(value: 2.8, sessions: [sup]))
    }

    // MARK: Chips

    func testChipsReadTheQueryBack() {
        let query = LogbookQuery(
            sport: .sport(.sup), metric: .maxSpeed10s, aggregation: .best,
            period: .months(from: 9, through: 11, year: nil))
        XCTAssertEqual(
            LogbookText.summary(of: query, display: metric, calendar: calendar), "SUP · fastest 10 s · Sep–Nov")
        XCTAssertEqual(
            LogbookText.chips(for: query, display: metric, calendar: calendar).map(\.kind), [.sport, .measure, .period])
    }

    func testChipWording() {
        func summary(_ query: LogbookQuery, display: LiveDisplay? = nil) -> String {
            LogbookText.summary(of: query, display: display ?? metric, calendar: calendar)
        }
        XCTAssertEqual(
            summary(LogbookQuery(sport: .paddling, metric: .distance, aggregation: .total, period: .thisMonth)),
            "Paddling · total distance · This month")
        XCTAssertEqual(
            summary(LogbookQuery(metric: .sessions, aggregation: .count, period: .lastDays(30))),
            "All sports · number of sessions · Last 30 days")
        XCTAssertEqual(
            summary(LogbookQuery(sport: .sport(.kayak), metric: .elapsed, aggregation: .best, period: .lastYear)),
            "Kayak · longest session · Last year")
        XCTAssertEqual(
            summary(
                LogbookQuery(metric: .distance, aggregation: .list, period: .months(from: 6, through: 6, year: 2025))),
            "All sports · sessions by distance · June 2025")
        XCTAssertEqual(
            summary(
                LogbookQuery(metric: .tacks, aggregation: .best, period: .months(from: 12, through: 2, year: 2025))),
            "All sports · most tacks · Dec 2025–Feb 2026")
        XCTAssertEqual(
            summary(
                LogbookQuery(
                    sport: .sport(.sup), metric: .best1km, aggregation: .best,
                    period: .months(from: 9, through: 11, year: nil))),
            "SUP · fastest 1 km · Sep–Nov")
    }

    /// Filters show in the display units: 3,704 m as 2 nm for a sailor.
    func testFilterChipsUseDisplayUnits() {
        let query = LogbookQuery(
            metric: .sessions, aggregation: .count,
            filters: LogbookFilters(minimumDistance: 3704, minimumMovingTime: 5400))
        let nautical = LiveDisplay(speed: .knots, distance: .nauticalMiles)
        let chips = LogbookText.chips(for: query, display: nautical, calendar: calendar)
        XCTAssertEqual(chips.map(\.kind), [.sport, .measure, .period, .minimumDistance, .minimumMovingTime])
        XCTAssertEqual(chips[3].title, "at least \(nautical.distance(3704))")
        XCTAssertTrue(chips[3].title.contains("nm"), chips[3].title)
        XCTAssertEqual(chips[4].title, "at least 1 h 30 min moving")
    }

    func testAnswerValuesUseDisplayUnits() {
        XCTAssertEqual(LogbookText.value(3, metric: .sessions, display: metric), "3 sessions")
        XCTAssertEqual(LogbookText.value(1, metric: .sessions, display: metric), "1 session")
        XCTAssertEqual(LogbookText.value(1, metric: .tacks, display: metric), "1 tack")
        XCTAssertEqual(LogbookText.value(12, metric: .gybes, display: metric), "12 gybes")
        XCTAssertEqual(LogbookText.value(3900, metric: .movingTime, display: metric), "1 h 5 min")
        XCTAssertEqual(LogbookText.value(151.4, metric: .heartRateMax, display: metric), "151 bpm")
        XCTAssertEqual(LogbookText.value(12_400, metric: .distance, display: metric), metric.distance(12_400))
        XCTAssertEqual(LogbookText.value(5, metric: .maxSpeed10s, display: metric), metric.speed(5))
    }

    // MARK: Editing a chip

    func testChangingTheAggregationKeepsTheQueryMeaningful() {
        let fastest = LogbookQuery(metric: .maxSpeed10s, aggregation: .best)
        XCTAssertEqual(fastest.with(aggregation: .total).metric, .distance)
        XCTAssertEqual(fastest.with(aggregation: .count).metric, .sessions)
        XCTAssertEqual(fastest.with(aggregation: .list).metric, .maxSpeed10s)
        let count = LogbookQuery(metric: .sessions, aggregation: .count)
        XCTAssertEqual(count.with(aggregation: .best).metric, .distance)
        XCTAssertEqual(count.with(metric: .tacks).aggregation, .best)
        XCTAssertEqual(
            LogbookQuery(metric: .distance, aggregation: .total).with(metric: .averageSpeed).aggregation, .best)
    }

    // MARK: Gate

    func testTheSettingIsOffUnlessTurnedOnAndHiddenWithoutTheModel() {
        let defaults = UserDefaults(suiteName: "LogbookQueryTests-\(UUID().uuidString)")!
        XCTAssertFalse(LogbookQuestions.isEnabled(in: defaults), "absent means off")
        defaults.set(true, forKey: UserSettings.Key.logbookQuestions)
        XCTAssertTrue(LogbookQuestions.isEnabled(in: defaults))
        defaults.set(false, forKey: UserSettings.Key.logbookQuestions)
        XCTAssertFalse(LogbookQuestions.isEnabled(in: defaults))

        XCTAssertTrue(LogbookQuestions.showsField(enabled: true, availability: .available))
        XCTAssertFalse(LogbookQuestions.showsField(enabled: false, availability: .available))
        for reason in [
            OnDeviceModelAvailability.Reason.deviceNotEligible, .appleIntelligenceNotEnabled, .modelNotReady,
            .unsupportedLocale, .unknown,
        ] {
            XCTAssertFalse(LogbookQuestions.showsSetting(.unavailable(reason)))
            XCTAssertFalse(LogbookQuestions.showsField(enabled: true, availability: .unavailable(reason)))
        }
    }

    func testTheSystemModelsLanguageCheckMakesItUnavailable() {
        XCTAssertEqual(OnDeviceModelAvailability(.available, supportsLocale: true), .available)
        XCTAssertEqual(OnDeviceModelAvailability(.available, supportsLocale: false), .unavailable(.unsupportedLocale))
        XCTAssertEqual(
            OnDeviceModelAvailability(.unavailable(.appleIntelligenceNotEnabled), supportsLocale: true),
            .unavailable(.appleIntelligenceNotEnabled))
    }

    /// The fake behind the UI tests: known questions only; anything else isn't answerable.
    func testTheFakeModelIsDeterministic() async throws {
        let model = FakeLogbookModel.demo
        let draft = try await model.interpret("  How far did I paddle?  ")
        XCTAssertEqual(
            try LogbookQuery(draft: draft, latestYear: 2026),
            LogbookQuery(sport: .paddling, metric: .distance, aggregation: .total))
        let other = try await model.interpret("Which sail is best?")
        XCTAssertThrowsError(try LogbookQuery(draft: other, latestYear: 2026)) {
            XCTAssertEqual($0 as? LogbookQueryError, .notAnswerable)
        }
    }

    // MARK: Review fixes (#307)

    private func zoned(_ identifier: String, _ calendarIdentifier: Calendar.Identifier = .gregorian) -> Calendar {
        var calendar = Calendar(identifier: calendarIdentifier)
        calendar.timeZone = TimeZone(identifier: identifier)!
        calendar.locale = Locale(identifier: "en_US")
        return calendar
    }

    private func local(
        _ calendar: Calendar, _ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0
    ) -> Date {
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        return gregorian.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    /// In Asunción, daylight saving began at midnight on 1 October 2023, so that day started at
    /// 01:00. October must still end at midnight on 1 November, not at 01:00: a session at
    /// 00:30 on 1 November is November's.
    func testAMonthEndsAtTheNextMonthsMidnightAcrossDaylightSaving() {
        let asuncion = zoned("America/Asuncion")
        let october = LogbookQuery(
            metric: .sessions, aggregation: .list, period: .months(from: 10, through: 10, year: 2023))
        let november = session(.kayak, local(asuncion, 2023, 11, 1, 0, 30))
        let lastOfOctober = session(.kayak, local(asuncion, 2023, 10, 31, 23, 30))
        let firstOfOctober = session(.kayak, local(asuncion, 2023, 10, 1, 1, 30))
        let matching = LogbookExecutor().matching(
            october, sessions: [november, lastOfOctober, firstOfOctober], now: local(asuncion, 2023, 12, 1, 12),
            calendar: asuncion)
        XCTAssertEqual(matching.map(\.sessionId), [lastOfOctober.sessionId, firstOfOctober.sessionId])
        XCTAssertEqual(
            october.period.range(now: local(asuncion, 2023, 12, 1, 12), calendar: asuncion),
            local(asuncion, 2023, 10, 1, 1)..<local(asuncion, 2023, 11, 1, 0))
    }

    /// In São Paulo, daylight saving began at midnight on 4 November 2018. "Last 30 days" on
    /// that day starts at midnight on 6 October, as History's "Last 30 Days" does, so a session
    /// at 00:30 that day counts.
    func testLastDaysStartAtMidnightAcrossDaylightSavingAsHistoryDoes() {
        let saoPaulo = zoned("America/Sao_Paulo")
        let now = local(saoPaulo, 2018, 11, 4, 12)
        let range = LogbookPeriod.lastDays(30).range(now: now, calendar: saoPaulo)
        XCTAssertEqual(range, local(saoPaulo, 2018, 10, 6, 0)..<local(saoPaulo, 2018, 11, 5, 0))
        XCTAssertEqual(range, HistoryDates.lastMonth.range(on: now, calendar: saoPaulo))
        XCTAssertEqual(
            LogbookPeriod.lastDays(7).range(now: now, calendar: saoPaulo),
            HistoryDates.lastWeek.range(on: now, calendar: saoPaulo))
        let early = session(.kayak, local(saoPaulo, 2018, 10, 6, 0, 30))
        let query = LogbookQuery(metric: .sessions, aggregation: .count, period: .lastDays(30))
        XCTAssertEqual(
            LogbookExecutor().matching(query, sessions: [early], now: now, calendar: saoPaulo).map(\.sessionId),
            [early.sessionId])
    }

    /// The period chip can say what the model misread: "the last 60 days" read as 30, and
    /// "this autumn" read as this year. It also takes a named month in a year, and custom days.
    func testThePeriodEditorCorrectsMisreadPeriods() {
        let now = date(2026, 12, 10, 15)
        func text(_ period: LogbookPeriod?) -> String? { period.map { LogbookText.period($0, calendar: calendar) } }
        var sixty = LogbookPeriodEditor(period: .lastDays(30), now: now, calendar: calendar)
        XCTAssertEqual(sixty.fields.mode, .lastDays)
        XCTAssertEqual(sixty.fields.daysText, "30")
        sixty.fields.daysText = "60"
        XCTAssertEqual(sixty.period, .lastDays(60))
        XCTAssertEqual(text(sixty.period), "Last 60 days")

        var autumn = LogbookPeriodEditor(period: .thisYear, now: now, calendar: calendar)
        XCTAssertEqual(autumn.fields.mode, .months)
        XCTAssertNil(autumn.season)
        autumn.season = .autumn
        XCTAssertEqual(autumn.period, .months(from: 9, through: 11, year: nil))
        XCTAssertEqual(text(autumn.period), "Sep–Nov")
        autumn.season = .winter
        autumn.fields.year = 2025
        XCTAssertEqual(text(autumn.period), "Dec 2025–Feb 2026")
        autumn.fields.fromMonth = 9
        autumn.fields.throughMonth = 9
        XCTAssertEqual(text(autumn.period), "September 2025")

        var custom = LogbookPeriodEditor(period: .thisWeek, now: now, calendar: calendar)
        XCTAssertEqual(custom.fields.mode, .dates)
        custom.fields.start = date(2026, 10, 3, 18)
        custom.fields.end = date(2026, 10, 5, 7)
        XCTAssertNil(custom.problem)
        XCTAssertEqual(custom.period?.range(now: now, calendar: calendar), date(2026, 10, 3, 0)..<date(2026, 10, 6, 0))
        XCTAssertEqual(text(custom.period), "Oct 3, 2026 – Oct 5, 2026")
        custom.fields.end = date(2026, 10, 2)
        XCTAssertNil(custom.period)
        XCTAssertEqual(custom.problem, "Through must be on or after From.")
    }

    /// Apply without a change keeps the period the sheet opened on, in every calendar: in the
    /// Hebrew calendar "This year" began in September (on 12 September 2026), and stays that
    /// year, not January to December 2026. Each preset's range is the same as before the sheet
    /// opened, in each calendar and the iPhone's time zone.
    func testThePeriodEditorKeepsEveryPresetUnchanged() {
        let calendars: [Calendar] = [
            calendar, zoned("Asia/Jerusalem", .hebrew), zoned("Asia/Bangkok", .buddhist),
            zoned("Asia/Riyadh", .islamicUmmAlQura),
        ]
        for calendar in calendars {
            let now = local(calendar, 2026, 12, 10, 15)
            // All time applies nothing until a change: testAllTimeAppliesNothingUntilAnEdit.
            let periods =
                LogbookPeriod.presets.filter { $0 != .allTime } + [
                    .lastDays(60), .months(from: 9, through: 11, year: 2025),
                ]
            for period in periods {
                var editor = LogbookPeriodEditor(period: period, now: now, calendar: calendar)
                let label = "\(calendar.identifier) \(period)"
                XCTAssertEqual(editor.period, period, label)
                XCTAssertEqual(
                    editor.period?.range(now: now, calendar: calendar), period.range(now: now, calendar: calendar),
                    label)
                // Switching kind and back is no change either.
                let mode = editor.fields.mode
                editor.fields.mode = mode == .dates ? .months : .dates
                editor.fields.mode = mode
                XCTAssertEqual(editor.period, period, label)
            }
        }
        let jerusalem = zoned("Asia/Jerusalem", .hebrew)
        let hebrewYear = LogbookPeriod.thisYear.range(now: local(jerusalem, 2026, 12, 10, 15), calendar: jerusalem)
        XCTAssertEqual(hebrewYear?.lowerBound, local(jerusalem, 2026, 9, 12, 0))
    }

    /// Only the days shown apply: 0, more than the limit, nothing, or not a number turn Apply
    /// off with a reason, rather than applying the count from before.
    func testTheDaysFieldAppliesOnlyWhatItShows() {
        let now = date(2026, 12, 10, 15)
        var editor = LogbookPeriodEditor(period: .lastDays(30), now: now, calendar: calendar)
        for text in ["0", "99999", "", "  ", "abc", "6O", "-5", "1.5", "٣٠", "3661"] {
            editor.fields.daysText = text
            XCTAssertNil(editor.period, "\"\(text)\"")
            XCTAssertNotNil(editor.problem, "\"\(text)\"")
        }
        for (text, days) in [("1", 1), ("60", 60), (" 90 ", 90), ("3660", 3660), ("030", 30)] {
            editor.fields.daysText = text
            XCTAssertNil(editor.problem, text)
            // "030" is still the 30 days it opened on.
            XCTAssertEqual(editor.period, .lastDays(days), text)
        }
    }

    /// Apply uses only the kind on screen. Opened on "This year" in the Hebrew calendar, an
    /// edit under Dates and a switch back to Months leaves the months untouched, so Apply keeps
    /// the Hebrew year (from 12 September 2026): a session on 15 June 2026 doesn't count, as in
    /// History and Siri.
    func testApplyUsesOnlyTheVisibleKind() {
        let jerusalem = zoned("Asia/Jerusalem", .hebrew)
        let now = local(jerusalem, 2026, 12, 10, 15)
        var editor = LogbookPeriodEditor(period: .thisYear, now: now, calendar: jerusalem)
        editor.fields.mode = .dates
        editor.fields.end = local(jerusalem, 2026, 12, 31, 12)
        editor.fields.mode = .months
        XCTAssertEqual(editor.period, .thisYear)
        let range = editor.period?.range(now: now, calendar: jerusalem)
        XCTAssertEqual(range, LogbookPeriod.thisYear.range(now: now, calendar: jerusalem))
        XCTAssertEqual(range.map { $0.contains(local(jerusalem, 2026, 6, 15, 10)) }, false)
        XCTAssertEqual(range.map { $0.contains(local(jerusalem, 2026, 10, 1, 10)) }, true)

        // The Dates kind on screen applies its own fields, including the edit.
        editor.fields.mode = .dates
        XCTAssertEqual(editor.period, .dates(start: editor.fields.start, end: local(jerusalem, 2026, 12, 31, 12)))

        // An edit under Months doesn't reach Last Days, back on screen untouched.
        var days = LogbookPeriodEditor(period: .lastDays(30), now: now, calendar: jerusalem)
        days.fields.mode = .months
        days.season = .autumn
        days.fields.mode = .lastDays
        XCTAssertEqual(days.period, .lastDays(30))
        // Nor does an invalid day count reach Months.
        var months = LogbookPeriodEditor(
            period: .months(from: 9, through: 11, year: 2025), now: now, calendar: calendar)
        months.fields.mode = .lastDays
        months.fields.daysText = "0"
        months.fields.mode = .months
        XCTAssertNil(months.problem)
        XCTAssertEqual(months.period, .months(from: 9, through: 11, year: 2025))
    }

    /// All time has no fields to show, so the sheet doesn't pretend to show 30 days: the days
    /// field starts empty, with no error, and Apply waits for an edit. What is then shown
    /// applies.
    func testAllTimeAppliesNothingUntilAnEdit() {
        let now = date(2026, 12, 10, 15)
        var editor = LogbookPeriodEditor(period: .allTime, now: now, calendar: calendar)
        XCTAssertEqual(editor.fields.mode, .lastDays)
        XCTAssertEqual(editor.fields.daysText, "")
        XCTAssertTrue(editor.isAllTimeUnchanged)
        XCTAssertNil(editor.problem)
        XCTAssertNil(editor.period)
        editor.fields.daysText = "30"
        XCTAssertFalse(editor.isAllTimeUnchanged)
        XCTAssertEqual(editor.period, .lastDays(30))
        XCTAssertEqual(
            editor.period?.range(now: now, calendar: calendar).map { $0.contains(date(2026, 11, 9)) }, false,
            "a session 31 days ago is out")
        editor.fields.daysText = "x"
        XCTAssertNil(editor.period)
        XCTAssertNotNil(editor.problem)
        editor.fields.daysText = ""
        XCTAssertNil(editor.period)
        // Months on screen apply what they show.
        editor.fields.mode = .months
        XCTAssertEqual(editor.period, .months(from: 12, through: 12, year: nil))
    }

    /// Around 1 January 2000 the latest year can be 1999: a year is then rejected, never
    /// checked against an inverted range, and the editor offers none.
    func testYearBoundsAtTheTurnOf2000() {
        func months(year: Int) -> LogbookQueryDraft {
            var months = draft(period: "months")
            months.fromMonth = 9
            months.throughMonth = 9
            months.year = year
            return months
        }
        let eve = date(1999, 12, 31, 23)
        let dawn = date(2000, 1, 1, 0)
        XCTAssertEqual(LogbookQuery.latestYear(now: eve, calendar: calendar), 1999)
        XCTAssertEqual(LogbookQuery.latestYear(now: dawn, calendar: calendar), 2000)
        for year in [1999, 2000, 2001] {
            XCTAssertThrowsError(try LogbookQuery(draft: months(year: year), latestYear: 1999), "\(year)") {
                XCTAssertEqual($0 as? LogbookQueryError, .malformed("year"))
            }
        }
        XCTAssertNoThrow(try LogbookQuery(draft: months(year: 2000), latestYear: 2000))
        XCTAssertThrowsError(try LogbookQuery(draft: months(year: 2001), latestYear: 2000))
        XCTAssertNoThrow(try LogbookQuery(draft: months(year: 0), latestYear: 1999), "no year still applies")
        XCTAssertEqual(LogbookPeriodEditor.years(now: eve, calendar: calendar), [])
        XCTAssertEqual(LogbookPeriodEditor.years(now: dawn, calendar: calendar), [2000])
        XCTAssertEqual(LogbookQuery.latestYear(now: eve, calendar: zoned("Asia/Bangkok", .buddhist)), 2000)
    }

    /// The model's years and the editor's agree: 2000 through this year. A later year, such as
    /// September 2027 asked in December 2026, is malformed rather than unpickable.
    func testYearsRunFrom2000ThroughThisYear() {
        let now = date(2026, 12, 10, 15)
        XCTAssertEqual(LogbookQuery.latestYear(now: now, calendar: calendar), 2026)
        let years = LogbookPeriodEditor.years(now: now, calendar: calendar)
        XCTAssertEqual(years.first, 2026)
        XCTAssertEqual(years.last, 2000)
        XCTAssertEqual(LogbookPeriodEditor.years(now: now, calendar: zoned("Asia/Bangkok", .buddhist)).first, 2026)
        func months(year: Int) -> LogbookQueryDraft {
            var months = draft(period: "months")
            months.fromMonth = 9
            months.throughMonth = 9
            months.year = year
            return months
        }
        for year in years {
            XCTAssertNoThrow(try LogbookQuery(draft: months(year: year), latestYear: 2026), "\(year)")
        }
        for year in [1999, 2027, 2200] {
            XCTAssertThrowsError(try LogbookQuery(draft: months(year: year), latestYear: 2026), "\(year)") {
                XCTAssertEqual($0 as? LogbookQueryError, .malformed("year"))
            }
        }
    }

    /// Guided generation keeps each number in range, but the check doesn't rely on it: a draft
    /// from anywhere with a number past its range is malformed, never an infinite filter for
    /// the duration formatter to trap on.
    func testNumbersOutsideTheirGuidedRangesAreMalformed() {
        var minutes = draft()
        minutes.minimumMinutes = .greatestFiniteMagnitude
        var notANumber = draft()
        notANumber.minimumMinutes = .nan
        var distance = draft()
        distance.minimumDistance = 100_001
        var days = draft(period: "lastDays")
        days.days = LogbookQuery.maximumDays + 1
        var unusedDays = draft()
        unusedDays.days = -1
        var year = draft(period: "months")
        year.fromMonth = 9
        year.throughMonth = 9
        year.year = 2201
        let cases: [(LogbookQueryDraft, String)] = [
            (minutes, "minimumMinutes"), (notANumber, "minimumMinutes"), (distance, "minimumDistance"),
            (days, "days"), (unusedDays, "days"), (year, "year"),
        ]
        for (draft, field) in cases {
            XCTAssertThrowsError(try LogbookQuery(draft: draft, latestYear: 2026), field) {
                XCTAssertEqual($0 as? LogbookQueryError, .malformed(field))
            }
        }
        // The largest a draft may give shows as a duration.
        var longest = draft()
        longest.minimumMinutes = LogbookQueryDraft.Limits.minimumMinutes.upperBound
        let query = try? LogbookQuery(draft: longest, latestYear: 2026)
        XCTAssertEqual(query?.filters.minimumMovingTime, 600_000)
        let chips = query.map { LogbookText.chips(for: $0, display: metric, calendar: calendar) } ?? []
        XCTAssertEqual(chips.last?.kind, .minimumMovingTime)
    }

    /// Model years and months are Gregorian whatever the iPhone's calendar: in the Buddhist
    /// calendar, "September 2025" is September 2025 CE (not 1482 CE), shown as 2568.
    func testModelYearsAreGregorianAndShownInTheIPhonesCalendar() throws {
        let buddhist = zoned("America/New_York", .buddhist)
        var september = draft(period: "months")
        september.fromMonth = 9
        september.throughMonth = 9
        september.year = 2025
        let period = try LogbookQuery(draft: september, latestYear: 2026).period
        let now = date(2026, 12, 10)
        XCTAssertEqual(period.range(now: now, calendar: buddhist), date(2025, 9, 1, 0)..<date(2025, 10, 1, 0))
        XCTAssertEqual(LogbookText.period(period, calendar: buddhist), "September 2568")
        XCTAssertEqual(
            LogbookText.period(.months(from: 12, through: 2, year: 2025), calendar: buddhist), "Dec 2568–Feb 2569")
        XCTAssertEqual(
            LogbookPeriod.months(from: 9, through: 11, year: nil).range(now: now, calendar: buddhist),
            date(2026, 9, 1, 0)..<date(2026, 12, 1, 0))
        XCTAssertEqual(LogbookPeriodEditor.years(now: now, calendar: buddhist).first, 2026)
        XCTAssertEqual(LogbookText.year(2026, calendar: buddhist), "2569")
    }

    /// Units come from the sessions that answer, as History's totals do: sailing last year and
    /// a kayak trip this month, asked about this month, read in the kayaker's units.
    func testAnswerUnitsFollowTheSessionsThatMatch() {
        let nautical = LiveDisplay(speed: .knots, distance: .nauticalMiles)
        let kilometers = LiveDisplay(speed: .kilometresPerHour, distance: .metric)
        func display(_ sport: Sport) -> LiveDisplay { sport == .sailing ? nautical : kilometers }
        let sessions = [
            session(.sailing, date(2025, 6, 1)), session(.sailing, date(2025, 7, 1)),
            session(.kayak, date(2026, 12, 3)),
        ]
        let now = date(2026, 12, 10)
        let thisMonth = LogbookQuery(metric: .distance, aggregation: .total, period: .thisMonth)
        let matching = LogbookExecutor().matching(thisMonth, sessions: sessions, now: now, calendar: calendar)
        XCTAssertEqual(matching.map(\.sport), [.kayak])
        XCTAssertEqual(LogbookText.display(for: thisMonth, matching: matching, display: display).distance, .metric)
        let allTime = LogbookQuery(metric: .distance, aggregation: .total)
        let all = LogbookExecutor().matching(allTime, sessions: sessions, now: now, calendar: calendar)
        XCTAssertEqual(LogbookText.display(for: allTime, matching: all, display: display).distance, .nauticalMiles)
    }
}
