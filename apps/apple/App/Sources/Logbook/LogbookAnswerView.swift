import SwiftUI
import WaterKit

/// A question asked in History's field. Each ask is new, so asking the same words again
/// interprets them again.
struct LogbookQuestion: Hashable, Identifiable {
    let id = UUID()
    let text: String
}

/// The answer to a logbook question: the query the model read from it, as chips the user can
/// change, and the result computed from History with links to its sessions.
struct LogbookAnswerView: View {
    let question: LogbookQuestion
    let library: SessionLibrary
    let model: any LogbookModel
    var executor = LogbookExecutor()
    @Environment(\.calendar) private var calendar
    @State private var phase = Phase.interpreting

    enum Phase: Equatable {
        case interpreting
        case interpreted(LogbookQuery)
        /// The model said no, or its draft didn't pass the check.
        case cantAnswer
        case failed(LogbookModelError)
    }

    var body: some View {
        ThemedList {
            Section {
                Text("“\(question.text)”")
                    .font(.title3.weight(.semibold))
                    .fontDesign(.rounded)
                    .accessibilityIdentifier("logbook.question")
                    .cardRow()
            }
            switch phase {
            case .interpreting:
                Section {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Reading your question…").foregroundStyle(.secondary)
                    }
                    .accessibilityIdentifier("logbook.interpreting")
                }
            case .interpreted(let query):
                interpreted(query)
            case .cantAnswer:
                cantAnswer(detail: nil)
            case .failed(let error):
                cantAnswer(detail: Self.message(for: error))
            }
        }
        .listSectionSpacing(8)
        .navigationTitle("Logbook")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: question) { await interpret() }
    }

    /// Asks the model once per question. The task runs again when the screen reappears
    /// (back from a session), and the query, with the user's changes, stays as it was.
    private func interpret() async {
        guard phase == .interpreting else { return }
        let result: Phase
        do {
            let draft = try await model.interpret(question.text)
            let latestYear = LogbookQuery.latestYear(now: DemoClock.now, calendar: calendar)
            result = (try? LogbookQuery(draft: draft, latestYear: latestYear)).map(Phase.interpreted) ?? .cantAnswer
        } catch {
            result = .failed(error)
        }
        // Left while the model was working: ask again when the screen is back.
        guard !Task.isCancelled else { return }
        phase = result
    }

    static func message(for error: LogbookModelError) -> String? {
        switch error {
        case .refused: nil
        case .tooLong: "Try a shorter question."
        case .unsupportedLanguage: "Apple’s on-device model doesn’t support this iPhone’s language yet."
        case .failed: "The on-device model couldn’t read that question. Try again in a moment."
        }
    }

    // MARK: Interpreted

    @ViewBuilder private func interpreted(_ query: LogbookQuery) -> some View {
        let (sessions, pending) = LogbookSession.sessions(in: library.items)
        let matching = executor.matching(query, sessions: sessions, now: DemoClock.now, calendar: calendar)
        let display = LogbookText.display(for: query, matching: matching, display: UserSettings.display(for:))
        let answer = executor.answer(query, sessions: sessions, now: DemoClock.now, calendar: calendar)
        Section {
            LogbookChips(
                query: query, display: display, metrics: LogbookMetric.allCases.filter(executor.canAnswer)
            ) { phase = .interpreted($0) }
            .cardRow()
        } footer: {
            Text("Read on this iPhone by Apple’s on-device model. Tap a part to change it.")
        }
        Section {
            LogbookAnswerCard(answer: answer, query: query, display: display, library: library)
        } footer: {
            if pending > 0 {
                Text("\(pending) awaiting metrics, not counted.")
            }
        }
    }

    // MARK: Can't answer

    @ViewBuilder private func cantAnswer(detail: String?) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Text("I can’t answer that yet.")
                    .font(.headline)
                    .accessibilityIdentifier("logbook.cantAnswer")
                if let detail { Text(detail).foregroundStyle(.secondary) }
            }
        }
        Section("Try asking") {
            ForEach(LogbookQuestions.examples, id: \.self) { Text($0) }
        }
    }
}

/// The interpreted query as tinted chips; each opens a menu to change that part.
private struct LogbookChips: View {
    let query: LogbookQuery
    let display: LiveDisplay
    /// The metrics the logbook can answer now.
    let metrics: [LogbookMetric]
    let change: (LogbookQuery) -> Void
    @Environment(\.calendar) private var calendar
    @State private var choosingDates = false

    var body: some View {
        let chips = LogbookText.chips(for: query, display: display, calendar: calendar)
        FlowLayout(spacing: 8) {
            ForEach(chips, id: \.kind) { chip in
                menu(for: chip)
                    .accessibilityIdentifier("logbook.chip.\(chip.kind.rawValue)")
            }
        }
        .buttonStyle(.borderless)
        .sheet(isPresented: $choosingDates) {
            LogbookPeriodSheet(period: query.period, now: DemoClock.now, calendar: calendar) { period in
                var changed = query
                changed.period = period
                change(changed)
            }
        }
    }

    @ViewBuilder private func menu(for chip: LogbookChip) -> some View {
        Menu {
            switch chip.kind {
            case .sport:
                Picker("Sport", selection: binding(\.sport)) {
                    ForEach(LogbookSport.choices, id: \.self) { Text(LogbookText.sport($0)).tag($0) }
                }
            case .measure:
                Picker(
                    "Answer",
                    selection: Binding(get: { query.aggregation }, set: { change(query.with(aggregation: $0)) })
                ) {
                    ForEach(LogbookAggregation.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                if query.aggregation != .count {
                    Picker("Metric", selection: Binding(get: { query.metric }, set: { change(query.with(metric: $0)) }))
                    {
                        ForEach(metrics.filter { LogbookQuery.supports(query.aggregation, of: $0) }, id: \.self) {
                            Text($0.title.prefix(1).uppercased() + $0.title.dropFirst()).tag($0)
                        }
                        // A record metric read from the question stays listed, though not answerable yet.
                        if !metrics.contains(query.metric) { Text(query.metric.title).tag(query.metric) }
                    }
                }
            case .period:
                Picker("Dates", selection: binding(\.period)) {
                    ForEach(LogbookPeriod.presets, id: \.self) {
                        Text(LogbookText.period($0, calendar: calendar)).tag($0)
                    }
                    if !LogbookPeriod.presets.contains(query.period) {
                        Text(LogbookText.period(query.period, calendar: calendar)).tag(query.period)
                    }
                }
                // Any other span: last N days, seasons and months, or custom dates.
                Button("Choose Dates…", systemImage: "calendar") { choosingDates = true }
            case .minimumDistance:
                Button("Remove", systemImage: "xmark") {
                    var changed = query
                    changed.filters.minimumDistance = nil
                    change(changed)
                }
            case .minimumMovingTime:
                Button("Remove", systemImage: "xmark") {
                    var changed = query
                    changed.filters.minimumMovingTime = nil
                    change(changed)
                }
            }
        } label: {
            FilterPill(title: chip.title, isActive: true)
        }
    }

    private func binding<Value>(_ keyPath: WritableKeyPath<LogbookQuery, Value>) -> Binding<Value> {
        Binding(
            get: { query[keyPath: keyPath] },
            set: { value in
                var changed = query
                changed[keyPath: keyPath] = value
                change(changed)
            })
    }
}

/// The result, then links to the sessions behind it.
private struct LogbookAnswerCard: View {
    let answer: LogbookAnswer
    let query: LogbookQuery
    let display: LiveDisplay
    let library: SessionLibrary

    var body: some View {
        switch answer {
        case .best(let value, let sessions):
            headline(
                LogbookText.value(value, metric: query.metric, display: display),
                detail: sessions.count > 1 ? "Tied: \(LogbookText.sessions(sessions.count))" : nil)
            links(sessions.map { ($0, nil) })
        case .total(let value, let sessions):
            headline(
                LogbookText.value(value, metric: query.metric, display: display),
                detail: "Across \(LogbookText.sessions(sessions.count))")
            links(sessions.map { ($0, nil) })
        case .count(let sessions):
            headline(LogbookText.sessions(sessions.count), detail: nil)
            links(sessions.map { ($0, nil) })
        case .list(let rows):
            headline(LogbookText.sessions(rows.count), detail: nil)
            links(rows.map { ($0.session, query.metric == .sessions ? nil : $0.value) })
        case .noSessions:
            Text("No matching sessions.")
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("logbook.noSessions")
        case .unavailableMetric(let metric):
            VStack(alignment: .leading, spacing: 6) {
                Text("I can’t answer that yet.")
                    .font(.headline)
                    .accessibilityIdentifier("logbook.cantAnswer")
                Text("Personal records such as the \(metric.title) aren’t kept yet.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func headline(_ value: String, detail: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(value)
                .font(.largeTitle.weight(.bold).monospacedDigit())
                .fontDesign(.rounded)
            if let detail { Text(detail).font(.subheadline).foregroundStyle(.secondary) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("logbook.answer")
    }

    @ViewBuilder private func links(_ rows: [(session: LogbookSession, value: Double?)]) -> some View {
        ForEach(rows, id: \.session.id) { row in
            // The History item behind the session; gone if it was deleted since.
            if let item = library.items.first(where: { $0.id == row.session.id }) {
                NavigationLink(value: item) {
                    LabeledContent {
                        if let value = row.value {
                            Text(LogbookText.value(value, metric: query.metric, display: display)).monospacedDigit()
                        }
                    } label: {
                        Text(item.title)
                        Text(row.session.startedAt.formatted(date: .abbreviated, time: .omitted))
                    }
                }
                .accessibilityIdentifier("logbook.session")
            }
        }
    }
}

/// Lays chips out in rows, wrapping to the next row when one doesn't fit.
private struct FlowLayout: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = rows(width: proposal.width ?? .infinity, subviews: subviews)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(rows.count - 1, 0))
        return CGSize(width: proposal.width ?? width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in rows(width: bounds.width, subviews: subviews) {
            var x = bounds.minX
            for index in row.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                let fitted = CGSize(width: min(size.width, bounds.width), height: size.height)
                subviews[index].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(fitted))
                x += fitted.width + spacing
            }
            y += row.height + spacing
        }
    }

    private struct Row {
        var indices: [Int] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func rows(width: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var current = Row()
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            let itemWidth = min(size.width, width)
            if !current.indices.isEmpty, current.width + spacing + itemWidth > width {
                rows.append(current)
                current = Row()
            }
            current.width += (current.indices.isEmpty ? 0 : spacing) + itemWidth
            current.height = max(current.height, size.height)
            current.indices.append(index)
        }
        if !current.indices.isEmpty { rows.append(current) }
        return rows
    }
}
