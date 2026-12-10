import SwiftUI

/// The period chip's editor: every period a question can ask for, in one of three forms. Last
/// N days with any N, named seasons or Gregorian months (in a given year or the latest), and
/// custom From/Through days. It starts from the period read from the question, so a misread
/// ("Last 30 days" for "the last 60 days", "This year" for "this autumn") is one change away.
struct LogbookPeriodEditor: Hashable {
    enum Mode: String, CaseIterable, Hashable {
        case lastDays, months, dates

        var title: String {
            switch self {
            case .lastDays: "Last Days"
            case .months: "Months"
            case .dates: "Dates"
            }
        }
    }

    /// Meteorological seasons, as the model reads them (northern hemisphere months).
    enum Season: String, CaseIterable, Hashable {
        case spring, summer, autumn, winter

        var months: (from: Int, through: Int) {
            switch self {
            case .spring: (3, 5)
            case .summer: (6, 8)
            case .autumn: (9, 11)
            case .winter: (12, 2)
            }
        }

        var title: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }
    }

    static let days = 1...LogbookQuery.maximumDays
    /// The earliest Gregorian year offered, as the validator's.
    static let earliestYear = 2000

    var mode: Mode
    var days: Int
    /// Gregorian months, 1...12.
    var fromMonth: Int
    var throughMonth: Int
    /// A Gregorian year; nil is the latest such span that has begun.
    var year: Int?
    var start: Date
    var end: Date

    init(period: LogbookPeriod, now: Date, calendar: Calendar) {
        let gregorian = LogbookPeriod.gregorian(matching: calendar)
        let month = gregorian.component(.month, from: now)
        let year = gregorian.component(.year, from: now)
        mode = .lastDays
        days = 30
        fromMonth = month
        throughMonth = month
        self.year = nil
        // The days the period covers, or today; the range ends at the start of the next day.
        let range = period.range(now: now, calendar: calendar)
        start = range?.lowerBound ?? now
        end = range?.upperBound.addingTimeInterval(-1) ?? now

        switch period {
        case .allTime: break
        case .lastDays(let count): days = count
        case .thisWeek, .dates: mode = .dates
        case .thisMonth: mode = .months
        case .lastMonth:
            mode = .months
            let previous = gregorian.date(byAdding: .month, value: -1, to: now) ?? now
            fromMonth = gregorian.component(.month, from: previous)
            throughMonth = fromMonth
            self.year = gregorian.component(.year, from: previous)
        case .thisYear, .lastYear:
            mode = .months
            fromMonth = 1
            throughMonth = 12
            if period == .lastYear { self.year = year - 1 }
        case .months(let from, let through, let year):
            mode = .months
            fromMonth = from
            throughMonth = through
            self.year = year
        }
    }

    /// The named season the months make up, if any.
    var season: Season? {
        get { Season.allCases.first { $0.months == (fromMonth, throughMonth) } }
        set {
            guard let newValue else { return }
            (fromMonth, throughMonth) = newValue.months
        }
    }

    /// Whether Apply can make a period: custom dates must not run backward.
    func isValid(calendar: Calendar) -> Bool {
        mode != .dates || calendar.startOfDay(for: start) <= calendar.startOfDay(for: end)
    }

    var period: LogbookPeriod {
        switch mode {
        case .lastDays: .lastDays(min(max(days, Self.days.lowerBound), Self.days.upperBound))
        case .months: .months(from: fromMonth, through: throughMonth, year: year)
        case .dates: .dates(start: start, end: end)
        }
    }

    /// Gregorian years from this one back to `earliestYear`, newest first.
    static func years(now: Date, calendar: Calendar) -> [Int] {
        let latest = max(LogbookPeriod.gregorian(matching: calendar).component(.year, from: now), earliestYear)
        return Array((earliestYear...latest).reversed())
    }
}

/// The sheet behind the period chip's "Choose Dates…".
struct LogbookPeriodSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.calendar) private var calendar
    @State private var editor: LogbookPeriodEditor
    @State private var daysText: String
    let now: Date
    let apply: (LogbookPeriod) -> Void

    init(period: LogbookPeriod, now: Date, calendar: Calendar, apply: @escaping (LogbookPeriod) -> Void) {
        let editor = LogbookPeriodEditor(period: period, now: now, calendar: calendar)
        _editor = State(initialValue: editor)
        _daysText = State(initialValue: String(editor.days))
        self.now = now
        self.apply = apply
    }

    var body: some View {
        NavigationStack {
            Form {
                Picker("Kind", selection: $editor.mode) {
                    ForEach(LogbookPeriodEditor.Mode.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("logbook.period.mode")
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())

                switch editor.mode {
                case .lastDays: lastDays
                case .months: months
                case .dates: dates
                }
            }
            .navigationTitle("Choose Dates")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") {
                        apply(editor.period)
                        dismiss()
                    }
                    .disabled(!editor.isValid(calendar: calendar))
                    .accessibilityIdentifier("logbook.period.apply")
                }
            }
        }
    }

    private var lastDays: some View {
        Section {
            HStack {
                Text("Days")
                TextField("Days", text: $daysText)
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.trailing)
                    .accessibilityIdentifier("logbook.period.days")
                    .onChange(of: daysText) { _, text in
                        if let days = Int(text.filter(\.isNumber)), LogbookPeriodEditor.days.contains(days) {
                            editor.days = days
                        }
                    }
                Stepper("Days", value: $editor.days, in: LogbookPeriodEditor.days)
                    .labelsHidden()
                    .onChange(of: editor.days) { _, days in
                        if Int(daysText) != days { daysText = String(days) }
                    }
            }
        } footer: {
            Text("Today and the days before it.")
        }
    }

    private var months: some View {
        let gregorian = LogbookPeriod.gregorian(matching: calendar)
        return Section {
            Picker("Season", selection: $editor.season) {
                Text("Custom").tag(LogbookPeriodEditor.Season?.none)
                ForEach(LogbookPeriodEditor.Season.allCases, id: \.self) {
                    Text($0.title).tag(LogbookPeriodEditor.Season?.some($0))
                }
            }
            .accessibilityIdentifier("logbook.period.season")
            Picker("From", selection: $editor.fromMonth) {
                ForEach(1...12, id: \.self) { Text(gregorian.monthSymbols[$0 - 1]).tag($0) }
            }
            Picker("Through", selection: $editor.throughMonth) {
                ForEach(1...12, id: \.self) { Text(gregorian.monthSymbols[$0 - 1]).tag($0) }
            }
            Picker("Year", selection: $editor.year) {
                Text("Latest").tag(Int?.none)
                ForEach(LogbookPeriodEditor.years(now: now, calendar: calendar), id: \.self) {
                    Text(LogbookText.year($0, month: editor.fromMonth, calendar: calendar)).tag(Int?.some($0))
                }
            }
            .accessibilityIdentifier("logbook.period.year")
        } footer: {
            Text("Through a month before From runs into the next year. Latest is the most recent that has begun.")
        }
    }

    private var dates: some View {
        Section {
            DatePicker("From", selection: $editor.start, displayedComponents: .date)
            DatePicker("Through", selection: $editor.end, displayedComponents: .date)
        }
        .datePickerStyle(.compact)
    }
}
