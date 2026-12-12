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

    /// What the sheet shows. Apply uses only the visible kind's fields: edits made under
    /// another kind are ignored. While the kind the sheet opened on is visible and untouched,
    /// Apply keeps the period it opened on, so a preset stays itself ("This year" is the
    /// iPhone's calendar year, which in the Hebrew calendar starts in September), never its
    /// Gregorian look-alike.
    struct Fields: Hashable {
        var mode: Mode
        /// As typed: only a whole number of days in `days` applies.
        var daysText: String
        /// Gregorian months, 1...12.
        var fromMonth: Int
        var throughMonth: Int
        /// A Gregorian year; nil is the latest such span that has begun.
        var year: Int?
        var start: Date
        var end: Date
    }

    let original: LogbookPeriod
    let calendar: Calendar
    private let opened: Fields
    var fields: Fields

    init(period: LogbookPeriod, now: Date, calendar: Calendar) {
        let gregorian = LogbookPeriod.gregorian(matching: calendar)
        let month = gregorian.component(.month, from: now)
        let year = gregorian.component(.year, from: now)
        // The days the period covers, or today; the range ends at the start of the next day.
        let range = period.range(now: now, calendar: calendar)
        var fields = Fields(
            mode: .lastDays, daysText: "30", fromMonth: month, throughMonth: month, year: nil,
            start: range?.lowerBound ?? now, end: range?.upperBound.addingTimeInterval(-1) ?? now)
        switch period {
        // No days are chosen: the field starts empty and Apply waits for an edit.
        case .allTime: fields.daysText = ""
        case .lastDays(let count): fields.daysText = String(count)
        case .thisWeek, .dates: fields.mode = .dates
        case .thisMonth: fields.mode = .months
        case .lastMonth:
            fields.mode = .months
            let previous = gregorian.date(byAdding: .month, value: -1, to: now) ?? now
            fields.fromMonth = gregorian.component(.month, from: previous)
            fields.throughMonth = fields.fromMonth
            fields.year = gregorian.component(.year, from: previous)
        case .thisYear, .lastYear:
            fields.mode = .months
            fields.fromMonth = 1
            fields.throughMonth = 12
            if period == .lastYear { fields.year = year - 1 }
        case .months(let from, let through, let year):
            fields.mode = .months
            fields.fromMonth = from
            fields.throughMonth = through
            fields.year = year
        }
        original = period
        self.calendar = calendar
        opened = fields
        self.fields = fields
    }

    /// The named season the months make up, if any.
    var season: Season? {
        get { Season.allCases.first { $0.months == (fields.fromMonth, fields.throughMonth) } }
        set {
            guard let newValue else { return }
            (fields.fromMonth, fields.throughMonth) = newValue.months
        }
    }

    /// The typed number of days, or nil unless it is a whole number in `days`.
    var days: Int? {
        let text = fields.daysText.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, text.allSatisfy(\.isASCII), text.allSatisfy(\.isNumber), text.count <= 6,
            let days = Int(text), Self.days.contains(days)
        else { return nil }
        return days
    }

    /// Whether the visible kind is the one the sheet opened on, with its fields untouched.
    /// Fields of the kinds not shown don't count.
    var isVisibleUnchanged: Bool {
        guard fields.mode == opened.mode else { return false }
        switch fields.mode {
        case .lastDays: return fields.daysText == opened.daysText
        case .months:
            return fields.fromMonth == opened.fromMonth && fields.throughMonth == opened.throughMonth
                && fields.year == opened.year
        case .dates: return fields.start == opened.start && fields.end == opened.end
        }
    }

    /// Opened on All time, which no field shows, and nothing visible chosen yet.
    var isAllTimeUnchanged: Bool { original == .allTime && isVisibleUnchanged }

    /// Why Apply is off, shown under the fields; nil when what they show can apply, or before
    /// a change.
    var problem: String? {
        if isVisibleUnchanged { return nil }
        switch fields.mode {
        case .lastDays:
            return days == nil
                ? "Enter a whole number of days from \(Self.days.lowerBound) to \(Self.days.upperBound.formatted())."
                : nil
        case .months: return nil
        case .dates:
            return calendar.startOfDay(for: fields.start) > calendar.startOfDay(for: fields.end)
                ? "Through must be on or after From." : nil
        }
    }

    /// The period the visible kind shows, or nil while it can't apply (see `problem`). The
    /// visible kind unchanged, the period the sheet opened on, except All time, which applies
    /// nothing until a change.
    var period: LogbookPeriod? {
        if isVisibleUnchanged { return original == .allTime ? nil : original }
        guard problem == nil else { return nil }
        switch fields.mode {
        case .lastDays: return days.map(LogbookPeriod.lastDays)
        case .months: return .months(from: fields.fromMonth, through: fields.throughMonth, year: fields.year)
        case .dates: return .dates(start: fields.start, end: fields.end)
        }
    }

    /// Gregorian years from this one back to `earliestYear`, newest first: the years the
    /// validator accepts from the model.
    static func years(now: Date, calendar: Calendar) -> [Int] {
        let latest = LogbookQuery.latestYear(now: now, calendar: calendar)
        // None while the clock is before 2000, as the validator accepts none.
        guard latest >= earliestYear else { return [] }
        return Array((earliestYear...latest).reversed())
    }
}

/// The sheet behind the period chip's "Choose Dates…".
struct LogbookPeriodSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.calendar) private var calendar
    @State private var editor: LogbookPeriodEditor
    let now: Date
    let apply: (LogbookPeriod) -> Void

    init(period: LogbookPeriod, now: Date, calendar: Calendar, apply: @escaping (LogbookPeriod) -> Void) {
        _editor = State(initialValue: LogbookPeriodEditor(period: period, now: now, calendar: calendar))
        self.now = now
        self.apply = apply
    }

    var body: some View {
        NavigationStack {
            ThemedForm {
                Picker("Kind", selection: $editor.fields.mode) {
                    ForEach(LogbookPeriodEditor.Mode.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("logbook.period.mode")
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())

                switch editor.fields.mode {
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
                        guard let period = editor.period else { return }
                        apply(period)
                        dismiss()
                    }
                    .disabled(editor.period == nil)
                    .accessibilityIdentifier("logbook.period.apply")
                }
            }
        }
    }

    /// The reason Apply is off, under the fields it concerns.
    @ViewBuilder private var problem: some View {
        if let problem = editor.problem {
            Text(problem)
                .foregroundStyle(.red)
                .accessibilityIdentifier("logbook.period.problem")
        }
    }

    private var lastDays: some View {
        Section {
            HStack {
                Text("Days")
                TextField("Days", text: $editor.fields.daysText)
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.trailing)
                    .accessibilityIdentifier("logbook.period.days")
                Stepper(
                    "Days",
                    value: Binding(
                        get: { editor.days ?? LogbookPeriodEditor.days.lowerBound },
                        set: { editor.fields.daysText = String($0) }),
                    in: LogbookPeriodEditor.days
                )
                .labelsHidden()
            }
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                problem
                if editor.isAllTimeUnchanged {
                    Text("All time is chosen. Enter a number of days, or choose months or dates.")
                        .accessibilityIdentifier("logbook.period.allTime")
                } else {
                    Text("Today and the days before it.")
                }
            }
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
            Picker("From", selection: $editor.fields.fromMonth) {
                ForEach(1...12, id: \.self) { Text(gregorian.monthSymbols[$0 - 1]).tag($0) }
            }
            Picker("Through", selection: $editor.fields.throughMonth) {
                ForEach(1...12, id: \.self) { Text(gregorian.monthSymbols[$0 - 1]).tag($0) }
            }
            Picker("Year", selection: $editor.fields.year) {
                Text("Latest").tag(Int?.none)
                ForEach(LogbookPeriodEditor.years(now: now, calendar: calendar), id: \.self) {
                    Text(LogbookText.year($0, month: editor.fields.fromMonth, calendar: calendar)).tag(Int?.some($0))
                }
            }
            .accessibilityIdentifier("logbook.period.year")
        } footer: {
            Text("Through a month before From runs into the next year. Latest is the most recent that has begun.")
        }
    }

    private var dates: some View {
        Section {
            DatePicker("From", selection: $editor.fields.start, displayedComponents: .date)
            DatePicker("Through", selection: $editor.fields.end, displayedComponents: .date)
        } footer: {
            problem
        }
        .datePickerStyle(.compact)
    }
}
