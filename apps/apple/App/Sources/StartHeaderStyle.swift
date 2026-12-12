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

/// Read-only preview. Weather is simulated. Last Outing uses the same local, trimmed
/// session as Record, with an example for people who have not recorded yet.
struct StartHeaderPicker: View {
    @Binding var style: StartHeaderStyle
    let sports: [Sport]
    let conditionsEnabled: Bool
    let outing: SessionLibrary.Item?
    @Binding var expanded: Bool
    @Binding var warning: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let breeze = WeatherNow(
        time: 0, temperature: 21, code: 0, windSpeed: 6.5, windGust: 9.5, windFrom: 235,
        cloudCover: 0, visibility: 24_000, isDay: true, hours: [])

    private static let approachingStorm = WeatherNow(
        time: 0, temperature: 17, code: 2, windSpeed: 5, windGust: 9, windFrom: 245,
        hours: [.init(time: 0, code: 2), .init(time: 3600, code: 95)])

    private var sampleWeather: WeatherNow { warning ? Self.approachingStorm : Self.breeze }
    private var isActive: Bool { conditionsEnabled || style == .lastOuting }

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6),
                                 count: typeSize > .large ? 2 : 4), spacing: 6) {
            ForEach(StartHeaderStyle.allCases) { option in
                choice(option)
            }
        }
        .padding(.bottom, 10)
    }

    var preview: some View {
        VStack(alignment: .leading, spacing: 6) {
            if style != .lastOuting {
                HStack(spacing: 8) {
                    Text("Conditions")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.caption)
                    Spacer(minLength: 0)
                    Picker("Sample weather", selection: $warning) {
                        Text("Breeze").tag(false)
                        Text("Warning").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .accessibilityIdentifier("settings.sampleWeather")
                    .frame(maxWidth: 188)
                }
                .padding(.horizontal, 20)
            }
            sample
                .allowsHitTesting(false)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(style != .lastOuting || outing == nil ? "Sample " + style.title + " header" : "Last Outing preview")
                .accessibilityValue(previewDetail)
                .accessibilityIdentifier("settings.preview." + style.rawValue)
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: style)
    }

    private var previewDetail: String {
        if style == .lastOuting, let outing {
            let card = OutingCard(item: outing, showsDisclosure: false)
            return [card.title, card.date?.formatted(date: .abbreviated, time: .omitted), card.metrics]
                .compactMap { $0 }.joined(separator: ". ")
        }
        return warning && style != .lastOuting ? "Sample weather warning. " + style.detail : style.detail
    }

    @ViewBuilder private var sample: some View {
        if style == .lastOuting {
            if let outing {
                OutingCard(item: outing, showsDisclosure: false)
            } else {
                OutingCard(route: .example, date: nil, title: "Sailing",
                    metrics: UserSettings.display(for: .sailing).distance(8760) + " · " + Formatting.elapsed(2880),
                    isExample: true, showsDisclosure: false)
            }
        } else {
            ConditionsCard(weather: sampleWeather, sports: sports, style: style, markWidth: 58)
                .overlay(alignment: .bottomTrailing) {
                    Text("Sample")
                        .font(.caption2.bold())
                        .foregroundStyle(Theme.pearl)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Theme.deepSea, in: .capsule)
                        .padding(.trailing, ConditionsCard.markInset)
                        .padding(.bottom, 11)
                }
        }
    }

    /// Use the distinctive element of each layout at thumbnail size. Text and
    /// ratings belong in the full-size sample, where they remain readable.
    private func thumbnail(_ option: StartHeaderStyle) -> some View {
        ZStack {
            switch option {
            case .horizon:
                WeatherScene(weather: sampleWeather, outlook: WaterOutlook(sampleWeather), still: true)
                    .frame(width: 204, height: 120)
                    .scaleEffect(1.0 / 3).frame(width: 68, height: 40)
            case .wind:
                Theme.petrol
                WindDial(bearing: sampleWeather.windFrom)
                    .foregroundStyle(Theme.pearl)
                    .scaleEffect(0.41)
                    .frame(width: 40, height: 40)
            case .lastOuting:
                HistoryRouteBanner(route: outing?.summary?.historyRoute ?? .example, height: 76)
                    .tint(Theme.brightPetrol)
                    .frame(width: 116).scaleEffect(0.52).frame(width: 60, height: 40)
                    .background(Theme.brightPetrol.opacity(0.28))
                    .background(Theme.card)
            case .minimal:
                VStack(spacing: 4) {
                    HStack(spacing: 4) {
                        Image(systemName: "wind").font(.caption2)
                        let sport = sports.first { WaterOutlook.Craft($0) == .wind } ?? sports.first ?? .sailing
                        Text(WeatherText(sampleWeather, speedUnit: UserSettings.display(for: sport).speed).windSpeed)
                            .font(.caption2.bold()).lineLimit(1).minimumScaleFactor(0.7)
                    }
                    .frame(maxWidth: .infinity, minHeight: 18)
                    .foregroundStyle(Theme.pearl)
                    .background(Theme.petrol, in: .rect(cornerRadius: 5))
                    HStack(spacing: 4) {
                        Image(systemName: warning ? "cloud.bolt.fill" : "sun.max.fill")
                        Text(WeatherText(sampleWeather, speedUnit: .knots).temperature)
                    }
                    .font(.caption2.bold())
                    .foregroundStyle(Theme.caption)
                }
                .padding(.horizontal, 3)
            }
        }
        .frame(maxWidth: .infinity).frame(height: 40)
        .clipShape(.rect(cornerRadius: 9))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func choice(_ option: StartHeaderStyle) -> some View {
        let selected = style == option
        return Button {
            style = option
            expanded = true
        } label: {
            VStack(spacing: 4) {
                thumbnail(option)
                Text(option.title).font(.caption.weight(.semibold))
                    .lineLimit(1).minimumScaleFactor(0.78)
            }
            .padding(.horizontal, 5).padding(.top, 6).padding(.bottom, 12)
            .frame(maxWidth: .infinity)
            .foregroundStyle(selected ? Color.accentColor : Color.primary)
            .background(Theme.card, in: .rect(cornerRadius: 15))
            .overlay {
                RoundedRectangle(cornerRadius: 15)
                    .strokeBorder(selected ? Color.accentColor : Theme.caption.opacity(0.58),
                                  lineWidth: selected ? 2.5 : 1)
            }
            .overlay(alignment: .bottom) {
                if selected {
                    Text(isActive ? "On Record" : "Preview only")
                        .font(.caption2.weight(.bold))
                        .lineLimit(1).minimumScaleFactor(0.85)
                        .foregroundStyle(isActive ? Theme.pearl : Theme.caption)
                        .padding(.horizontal, 5).padding(.vertical, 3)
                        .background(isActive ? Theme.petrol : Theme.card, in: .capsule)
                        .overlay { Capsule().strokeBorder(Color.accentColor, lineWidth: 1) }
                        .offset(y: 9)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(option.title)
        .accessibilityValue(selected ? (isActive ? "On Record" : "Preview only") : "")
        .accessibilityHint(option.detail + (option == .lastOuting ? " Works offline." : " Requires Local Conditions."))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("settings.header." + option.rawValue)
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
                    OutingCard(item: item, showsDisclosure: true)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .navigationLinkIndicatorVisibility(.hidden)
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

private struct OutingCard: View {
    let route: HistoryRoute?
    let date: Date?
    let title: String
    let metrics: String?
    var isExample = false
    let showsDisclosure: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let route {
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
                    Text(isExample ? "Sample outing" : "Last outing").font(.caption.weight(.semibold))
                    if let date {
                        Text(date, format: .dateTime.month().day()).font(.caption)
                    }
                    Spacer()
                    if showsDisclosure { Image(systemName: "chevron.right").font(.caption.bold()) }
                }
                .foregroundStyle(.secondary)
                Text(title).font(.headline).lineLimit(2)
                if let metrics {
                    Text(metrics)
                        .font(.subheadline.weight(.medium))
                        .monospacedDigit()
                }
            }
            .padding(14)
        }
        .background(Theme.card, in: .rect(cornerRadius: 20))
        .clipShape(.rect(cornerRadius: 20, style: .continuous))
    }
}

private extension OutingCard {
    init(item: SessionLibrary.Item, showsDisclosure: Bool) {
        self.init(
            route: item.summary?.historyRoute, date: item.entry.startedAt, title: item.title,
            metrics: item.summary.map { summary in
                let distance = UserSettings.display(for: summary.sport).distance(summary.metrics.distance)
                return "\(distance) · \(Formatting.elapsed(summary.totalTime))"
            },
            showsDisclosure: showsDisclosure)
    }
}
