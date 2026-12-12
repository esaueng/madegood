import SwiftUI
import WaterKit

/// Each sport's personal records over History (docs/metrics.md "Personal records"): the
/// best value of each kind and the session that set it, which opens from its row. Opened
/// from History's toolbar.
struct RecordsView: View {
    let library: SessionLibrary
    /// Nil until chosen: the newest session's sport.
    @State private var chosenSport: Sport?

    var body: some View {
        let sessions = SessionLibrary.recordSessions(library.items)
        let records = PersonalRecords(sessions)
        let sport = chosenSport ?? Self.defaultSport(library.items)
        let display = UserSettings.display(for: sport)
        let items = Dictionary(
            library.items.compactMap { item in item.entry.meta.map { ($0.sessionId, item) } },
            uniquingKeysWith: { first, _ in first })
        let pending = library.items.filter { $0.summary == nil && $0.entry.meta != nil }.count
        let counted = sessions.filter { $0.sport == sport }.count
        List {
            Section {
                // The pill keeps its own width at the row's leading edge, as in History.
                HStack {
                    Menu {
                        Picker("Sport", selection: Binding(get: { sport }, set: { chosenSport = $0 })) {
                            ForEach(Sport.allCases, id: \.self) { sport in
                                Text(sport.displayName).tag(sport)
                            }
                        }
                    } label: {
                        FilterPill(title: sport.displayName, isActive: true)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("records.sportFilter")
                    Spacer(minLength: 0)
                }
                .cardRow()
            } footer: {
                // A footer, not part of the clear row: the section's rounded corner clips a
                // wrapped line there.
                VStack(alignment: .leading, spacing: 4) {
                    Text(Self.caption(sessions: counted))
                        .accessibilityIdentifier("records.caption")
                    if pending > 0 {
                        // As History says: a recording that can't be analyzed also waits here.
                        Text("\(pending) awaiting metrics, not counted.")
                    }
                }
            }
            ForEach(Self.groups(for: sport), id: \.title) { group in
                Section {
                    ForEach(group.kinds, id: \.self) { kind in
                        row(kind, record: records.record(kind, sport: sport), items: items, display: display)
                    }
                } header: {
                    Text(group.title)
                } footer: {
                    Text(group.footer)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.canvas)
        .navigationTitle("Personal records")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { library.reload() }
    }

    @ViewBuilder
    private func row(
        _ kind: PersonalRecordKind, record: PersonalRecord?, items: [UUID: SessionLibrary.Item], display: LiveDisplay
    ) -> some View {
        if let record, let item = items[record.sessionId] {
            NavigationLink(value: item) {
                RecordRow(
                    title: kind.title, value: kind.valueText(record.value, display: display),
                    detail: Self.detail(record, item: item))
            }
            .accessibilityIdentifier("records.row.\(kind.rawValue)")
        } else {
            RecordRow(title: kind.title, value: "–", detail: "No record yet")
                .accessibilityIdentifier("records.row.\(kind.rawValue)")
        }
    }

    /// The session's name (if the user gave one) and date.
    private static func detail(_ record: PersonalRecord, item: SessionLibrary.Item) -> String {
        let date = Date(timeIntervalSince1970: record.startedAt).formatted(date: .abbreviated, time: .omitted)
        return item.details.name.isEmpty ? date : "\(item.details.name) · \(date)"
    }

    /// The sport of the newest analyzed session, else kayak.
    static func defaultSport(_ items: [SessionLibrary.Item]) -> Sport {
        items.lazy.compactMap { $0.summary?.sport }.first ?? .kayak
    }

    static func caption(sessions: Int) -> String {
        let counted = sessions == 1 ? "1 session" : "\(sessions) sessions"
        return "Personal bests from \(counted) in History on this iPhone. Not certified records."
    }

    struct Group {
        var title: String
        var kinds: [PersonalRecordKind]
        var footer: String
    }

    /// The sport's records in sections: its own first, then the longest sessions.
    static func groups(for sport: Sport) -> [Group] {
        let sessions = Group(
            title: "Sessions", kinds: [.longestTime, .longestDistance],
            footer: "Moving time and distance, as session detail shows them.")
        switch sport {
        case .kayak, .canoe, .sup:
            return [
                Group(
                    title: "Fastest distances", kinds: [.paddle500m, .paddle1km, .paddle5km],
                    footer: "The shortest time to cover each distance without a pause, a stop or a GPS gap."),
                sessions,
            ]
        case .windsurfing:
            return [
                Group(
                    title: "Speed",
                    kinds: [.speed2s, .speed10s, .speed5x10s, .speed100m, .speed500m, .speedNauticalMile, .speed1h, .alpha500],
                    footer: "Doppler speed, as session detail shows it. Not certified GPS speedsurfing records."),
                sessions,
            ]
        case .sailing:
            return [
                Group(
                    title: "VMG", kinds: [.upwindVMG],
                    footer: "A session's mean VMG upwind. Only sessions with a wind direction you entered count: the estimate alone can't tell upwind from downwind."),
                sessions,
            ]
        case .motorboating:
            return [sessions]
        }
    }
}

private struct RecordRow: View {
    let title: String
    let value: String
    let detail: String

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline) {
                labels
                Spacer(minLength: 12)
                valueText
            }
            // Large text: the value under the name rather than squeezed beside it.
            VStack(alignment: .leading, spacing: 4) {
                labels
                valueText
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var labels: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            Text(detail)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private var valueText: some View {
        Text(value)
            .font(.title3.weight(.semibold).monospacedDigit())
            .fontDesign(.rounded)
    }
}
