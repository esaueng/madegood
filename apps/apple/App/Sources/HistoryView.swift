import SwiftUI
import WaterKit

/// Sessions on this phone, newest first, grouped by month with totals for the current filters.
struct HistoryView: View {
    let library: SessionLibrary
    @Environment(\.calendar) private var calendar
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var sport: Sport?
    @State private var dates: HistoryDates = .all
    @State private var choosingDates = false
    @State private var deleteFailed = false
    /// The session a swipe asked to delete, until the confirmation is answered.
    @State private var pendingDelete: SessionLibrary.Item?
    @State private var navigator = SessionNavigator.shared
    @AppStorage(UserSettings.Key.logbookQuestions) private var logbookQuestions = false
    /// The question being typed in the logbook field.
    @State private var question = ""
    /// Sessions, logbook answers and `HistoryPage`s (Personal records) pushed by value, so a
    /// session opened from one goes on top of it.
    @State private var path = NavigationPath()

    private var isFiltered: Bool { sport != nil || dates != .all }

    /// The units for totals over `items`: the filtered sport's, or else the units most of
    /// those sessions show on their own cards, so a month of one sailing session reads in
    /// nautical miles above its card. The totals card and each month header use this rule.
    static func display(for items: [SessionLibrary.Item], sport: Sport?) -> LiveDisplay {
        if let sport { return UserSettings.display(for: sport) }
        let sports = items.compactMap { $0.summary?.sport ?? $0.entry.meta?.sport }
        return Self.sharedDisplay(sports: sports, display: UserSettings.display(for:))
    }

    /// The display of the distance unit most of `sports` (newest first) use; on a tie, the
    /// newest session's. With no sessions, kayak's, as before.
    nonisolated static func sharedDisplay(sports: [Sport], display: (Sport) -> LiveDisplay) -> LiveDisplay {
        let displays = sports.map(display)
        var counts: [DistanceUnit: Int] = [:]
        for shown in displays { counts[shown.distance, default: 0] += 1 }
        let most = counts.values.max() ?? 0
        return displays.first { counts[$0.distance] == most } ?? display(.kayak)
    }

    private func delete(_ item: SessionLibrary.Item) {
        do {
            try library.delete(item)
        } catch {
            deleteFailed = true
        }
    }

    var body: some View {
        let shown = filteredItems(on: DemoClock.now)
        let totalsDisplay = Self.display(for: shown, sport: sport)
        NavigationStack(path: $path) {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        filters
                        if case .custom(let start, let end) = dates {
                            Text(
                                "\(start.formatted(date: .abbreviated, time: .omitted)) – \(end.formatted(date: .abbreviated, time: .omitted))"
                            )
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        }
                    }
                    .cardRow()
                    if !shown.isEmpty {
                        HistorySummaryCard(items: shown, display: totalsDisplay)
                            .cardRow()
                    }
                }
                if shown.isEmpty {
                    emptyState
                }
                ForEach(months(in: shown), id: \.title) { month in
                    Section {
                        ForEach(month.items) { item in
                            NavigationLink(value: item) { SessionCard(item: item) }
                                .navigationLinkIndicatorVisibility(.hidden)
                                .accessibilityIdentifier("session.row")
                                .cardRow()
                                // Asks first, like the session's ⋯ menu. No full swipe, so a
                                // long swipe only shows the button.
                                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                    Button("Delete", systemImage: "trash") { pendingDelete = item }
                                        .tint(.red)
                                        .accessibilityIdentifier("session.row.delete")
                                }
                        }
                    } header: {
                        MonthHeader(title: month.title, items: month.items,
                            display: Self.display(for: month.items, sport: sport))
                    }
                }
                if !library.deleted.isEmpty {
                    Section {
                        NavigationLink {
                            RecentlyDeletedView(library: library)
                        } label: {
                            LabeledContent {
                                Text("\(library.deleted.count)")
                            } label: {
                                Label("Recently Deleted", systemImage: "trash")
                            }
                        }
                        .accessibilityIdentifier("history.recentlyDeleted")
                    }
                }
            }
            .listSectionSpacing(8)
            .scrollContentBackground(.hidden)
            .background(Theme.canvas)
            .navigationTitle("History")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    // A value link, like the sessions it opens: SwiftUI shows value-pushed pages
                    // before view-pushed ones, so a session opened from a view-pushed page
                    // would land under it.
                    NavigationLink(value: HistoryPage.records) {
                        Label("Personal records", systemImage: "trophy")
                    }
                    .accessibilityIdentifier("history.records")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink {
                        StatisticsView(library: library)
                    } label: {
                        Label("Statistics", systemImage: "chart.bar.xaxis")
                    }
                    .accessibilityIdentifier("history.statistics")
                }
            }
            .navigationDestination(for: SessionLibrary.Item.self) { item in
                SessionDetailView(item: item, library: library)
            }
            .navigationDestination(for: LogbookQuestion.self) { asked in
                LogbookAnswerView(question: asked, library: library, model: LogbookModels.shared)
            }
            .logbookField(
                isShown: LogbookQuestions.showsField(
                    enabled: logbookQuestions, availability: LogbookModels.shared.availability),
                text: $question
            ) {
                let text = question.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { path.append(LogbookQuestion(text: text)) }
            }
            .navigationDestination(for: HistoryPage.self) { page in
                switch page {
                case .records: RecordsView(library: library)
                }
            }
            .sheet(isPresented: $choosingDates) {
                HistoryDateRangePicker(range: dates.range(on: DemoClock.now, calendar: calendar)) { start, end in
                    dates = .custom(start: start, end: end)
                }
            }
            // Deletes the item as it was when Delete was tapped, so the library's revision
            // check refuses a recording that changed since (a watch transfer that completed
            // with the card open).
            .confirmationCard(item: $pendingDelete) { pending in
                ConfirmationCard.deleteSession(pending) { delete(pending) }
            }
            .alert("Couldn't delete the session.", isPresented: $deleteFailed) {
                Button("OK") {}
            }
            .onChange(of: navigator.request, initial: true) { openRequested() }
            .onChange(of: library.items) { openRequested() }
            .refreshable { library.reload() }
            // Settings such as auto-pause change the summaries; cached ones are reused.
            .onAppear { library.reload() }
            .onReceive(NotificationCenter.default.publisher(for: UserSettings.didChangeRemotely)) { _ in
                library.reload()
            }
        }
    }

    private var filters: some View {
        let layout =
            dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
        return layout {
            Menu {
                Picker("Sport", selection: $sport) {
                    Text("All Sports").tag(nil as Sport?)
                    ForEach(Sport.allCases, id: \.self) { sport in
                        Text(sport.displayName).tag(Optional(sport))
                    }
                }
            } label: {
                FilterPill(title: sport?.displayName ?? "All Sports", isActive: sport != nil)
            }
            .accessibilityIdentifier("history.sportFilter")

            Menu {
                Picker("Dates", selection: $dates) {
                    ForEach(HistoryDates.presets, id: \.self) { period in
                        Text(period.title).tag(period)
                    }
                    if case .custom = dates { Text(dates.title).tag(dates) }
                }
                Button("Choose Dates…") { choosingDates = true }
            } label: {
                FilterPill(title: dates.title, isActive: dates != .all)
            }
            .accessibilityIdentifier("history.dateFilter")
        }
        .buttonStyle(.borderless)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var emptyState: some View {
        if isFiltered {
            ContentUnavailableView {
                Label("No matching sessions", systemImage: "line.3.horizontal.decrease")
            } actions: {
                Button("Clear Filters") {
                    sport = nil
                    dates = .all
                }
            }
        } else {
            ContentUnavailableView(
                "No sessions yet", systemImage: "water.waves",
                description: Text("Sessions you record on the watch or this phone show up here."))
        }
    }

    /// Shows the session Spotlight, Siri or a shortcut asked for, once History has it. A
    /// session no longer in History (deleted since it was indexed) only ends the request.
    private func openRequested() {
        guard let request = navigator.request else { return }
        if let item = library.items.first(where: { $0.entry.meta?.sessionId == request.sessionId }) {
            path = NavigationPath([item])
            navigator.finish(request)
        } else if library.hasLoaded {
            navigator.finish(request)
        }
    }

    private func filteredItems(on now: Date) -> [SessionLibrary.Item] {
        let range = dates.range(on: now, calendar: calendar)
        return library.items.filter { item in
            if let sport, item.entry.meta?.sport != sport { return false }
            if let range {
                guard let start = item.entry.startedAt else { return false }
                return range.contains(start)
            }
            return true
        }
    }

    private func months(in items: [SessionLibrary.Item]) -> [(title: String, items: [SessionLibrary.Item])] {
        var groups: [(title: String, items: [SessionLibrary.Item])] = []
        for item in items {
            let title = item.entry.startedAt.map { $0.formatted(.dateTime.month(.wide).year()) } ?? "Receiving"
            if groups.last?.title == title {
                groups[groups.count - 1].items.append(item)
            } else {
                groups.append((title, [item]))
            }
        }
        return groups
    }
}

private struct MonthHeader: View {
    let title: String
    let items: [SessionLibrary.Item]
    let display: LiveDisplay

    var body: some View {
        // Title over totals, so long totals never squeeze the month onto two lines.
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.title3.weight(.bold))
                .fontDesign(.rounded)
                // Concrete colors: section headers dim hierarchical styles.
                .foregroundStyle(Color.primary)
            if title != "Receiving" {
                HistoryTotals(items: items, display: display)
                    .accessibilityIdentifier("month.totals")
            }
        }
        .textCase(nil)
        .padding(.bottom, 2)
    }
}

private struct HistoryTotals: View {
    let items: [SessionLibrary.Item]
    let display: LiveDisplay

    var body: some View {
        // Wraps between metrics at large text sizes, never between a value and its unit.
        Text(Self.line(items: items, display: display))
            .font(.footnote.weight(.medium).monospacedDigit())
            .foregroundStyle(Color.secondary)
    }

    /// "3 sessions · 24.2 km · 1 h 46 min", plus any sessions still being analyzed.
    static func line(items: [SessionLibrary.Item], display: LiveDisplay) -> String {
        let totals = SessionLibrary.totals(items)
        let pending = items.count - totals.count
        var parts = ["\(items.count) \(items.count == 1 ? "session" : "sessions")"]
        if totals.count > 0 {
            parts += [display.distance(totals.distance), Formatting.duration(totals.movingTime)]
        }
        if pending > 0 { parts.append("\(pending) awaiting metrics") }
        return Formatting.metricLine(parts)
    }
}

/// The totals for the current filters: distance, moving time, sessions and the fastest
/// 10 s. VoiceOver reads it as one line, the same as each month's totals.
private struct HistorySummaryCard: View {
    let items: [SessionLibrary.Item]
    let display: LiveDisplay
    @Environment(\.calendar) private var calendar
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let summaries = items.compactMap(\.summary)
        let totals = SessionLibrary.totals(items)
        let fastest = summaries.compactMap(\.metrics.maxSpeed10s).max()
        // Recording start, as the date filters and rows use (a trim can move the track's start).
        let days = Set(items.compactMap { $0.entry.startedAt.map(calendar.startOfDay) }).count
        let pending = items.count - totals.count
        // No totals until at least one session is analyzed, as in the month lines.
        let analyzed = totals.count > 0
        VStack(alignment: .leading, spacing: 0) {
            let distance = MetricValue(
                title: "Distance", value: analyzed ? display.distance(totals.distance) : "–",
                color: Theme.Metric.distance)
            let moving = MetricValue(
                title: "Moving time", value: analyzed ? Formatting.duration(totals.movingTime) : "–",
                color: Theme.Metric.time)
            let speed = MetricValue(
                title: "Fastest 10 s", value: display.speed(fastest), color: Theme.Metric.speed, size: .medium)
            let sessions = MetricValue(title: "Sessions", value: "\(items.count)", size: .medium)
            Group {
                // One column at accessibility sizes, so no caption is cut short.
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 14) {
                        distance
                        moving
                        speed
                        sessions
                    }
                } else {
                    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 14) {
                        GridRow {
                            distance
                            moving
                        }
                        GridRow {
                            speed
                            sessions
                        }
                    }
                }
            }
            .padding(16)
            Divider().padding(.leading, 16)
            Text(footer(days: days, pending: pending))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
        }
        .background(Theme.card)
        .clipShape(.rect(cornerRadius: 20, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(HistoryTotals.line(items: items, display: display))
        .accessibilityValue(accessibilityValue(days: days, fastest: fastest))
        .accessibilityIdentifier("history.totals")
    }

    /// What the card shows beyond the shared totals line: the days and the fastest 10 s.
    private func accessibilityValue(days: Int, fastest: Double?) -> String {
        var parts = ["on \(days) \(days == 1 ? "day" : "days")"]
        if let fastest { parts.append("fastest 10 seconds \(display.speed(fastest))") }
        return parts.joined(separator: ", ")
    }

    private func footer(days: Int, pending: Int) -> String {
        var parts = ["On \(days) \(days == 1 ? "day" : "days")"]
        if pending > 0 { parts.append("\(pending) awaiting metrics") }
        return Formatting.metricLine(parts)
    }
}

/// A History filter as a capsule; tinted while it narrows the list.
struct FilterPill: View {
    let title: String
    let isActive: Bool

    var body: some View {
        HStack(spacing: 4) {
            Text(title)
            Image(systemName: "chevron.down").font(.caption2.weight(.bold)).accessibilityHidden(true)
        }
        .font(.subheadline.weight(.semibold))
        // System background on the accent: white on petrol, black on the dark-mode bright petrol.
        .foregroundStyle(isActive ? Color(.systemBackground) : Color.primary)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(
            isActive ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(Theme.card),
            in: .capsule
        )
        .contentShape(.capsule)
    }
}

extension View {
    /// History's "Ask your logbook" field, while the on-device setting is on and the model
    /// can run (docs/on-device-ai.md); `submit` runs on Return.
    @ViewBuilder
    fileprivate func logbookField(isShown: Bool, text: Binding<String>, submit: @escaping () -> Void) -> some View {
        if isShown {
            searchable(text: text, placement: .navigationBarDrawer(displayMode: .always), prompt: "Ask your logbook")
                .onSubmit(of: .search, submit)
        } else {
            self
        }
    }

    /// A list row that draws its own card: no row background, separator or insets.
    func cardRow() -> some View {
        listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
    }
}

/// Pages History opens by value, so sessions they open stack above them.
enum HistoryPage: Hashable {
    case records
}
