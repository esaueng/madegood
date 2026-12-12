import SwiftUI
import WaterKit

/// The Record screen's top card. Choosing a layout never opts the user into location access.
enum StartHeaderStyle: String, CaseIterable, Identifiable {
    case horizon, wind, lastOuting, minimal

    var id: Self { self }

    var title: String {
        switch self {
        case .horizon: "Horizon"
        case .wind: "Wind"
        case .lastOuting: "Last Outing"
        case .minimal: "Minimal"
        }
    }

    var symbol: String {
        switch self {
        case .horizon: "sun.horizon"
        case .wind: "wind"
        case .lastOuting: "map"
        case .minimal: "rectangle.compress.vertical"
        }
    }

    var detail: String {
        switch self {
        case .horizon: "An illustrated sky and sea that follow local weather and daylight."
        case .wind: "Wind speed, gusts and the direction the wind comes from."
        case .lastOuting: "The latest session on this iPhone, with its route when available."
        case .minimal: "Temperature and wind in a compact strip."
        }
    }
}

struct StartHeaderPicker: View {
    @Binding var style: StartHeaderStyle

    var body: some View {
        Picker("Start screen header", selection: $style) {
            ForEach(StartHeaderStyle.allCases) { option in
                Label(option.title, systemImage: option.symbol).tag(option)
            }
        }
    }
}

struct StartHeaderMenu: View {
    @AppStorage(UserSettings.Key.startHeader) private var style: StartHeaderStyle = .horizon

    var body: some View {
        Section("Start screen header") {
            ForEach(StartHeaderStyle.allCases) { option in
                Button(option.title, systemImage: style == option ? "checkmark" : option.symbol) {
                    style = option
                }
            }
        }
    }
}

/// Uses the same local, trimmed route and display units as History.
struct LastOutingHeader: View {
    let item: SessionLibrary.Item?

    var body: some View {
        Group {
            if let item {
                NavigationLink(value: item) {
                    VStack(alignment: .leading, spacing: 0) {
                        if let route = item.summary?.historyRoute {
                            HistoryRouteBanner(route: route, height: 88)
                                .overlay(alignment: .bottomTrailing) {
                                    Text("Not for navigation")
                                        .font(.caption2)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 3)
                                        .background(.regularMaterial, in: .capsule)
                                        .padding(6)
                                }
                        }
                        VStack(alignment: .leading, spacing: 5) {
                            HStack {
                                Text("Last outing").font(.caption.weight(.semibold))
                                if let date = item.entry.startedAt {
                                    Text(date, format: .dateTime.month().day()).font(.caption)
                                }
                                Spacer()
                                Image(systemName: "chevron.right").font(.caption.bold())
                            }
                            .foregroundStyle(.secondary)
                            Text(item.title).font(.headline).lineLimit(2)
                            if let summary = item.summary {
                                let distance = UserSettings.display(for: summary.sport).distance(summary.metrics.distance)
                                Text("\(distance) · \(Formatting.elapsed(summary.totalTime))")
                                    .font(.subheadline.weight(.medium))
                                    .monospacedDigit()
                            }
                        }
                        .padding(14)
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("start.lastOuting")
            } else {
                Label("Your last outing will appear here after you save a session.", systemImage: "map")
                    .font(.subheadline)
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("start.noOutings")
            }
        }
        .background(Theme.card)
        .clipShape(.rect(cornerRadius: 20, style: .continuous))
        .contextMenu { StartHeaderMenu() }
    }
}
