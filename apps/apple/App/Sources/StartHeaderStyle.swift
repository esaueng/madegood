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

    /// Settings' Start screen row: the chosen layout, then whether weather is on, which is a
    /// separate choice. Last Outing needs no weather, so it says nothing about it.
    static func settingsSummary(_ style: StartHeaderStyle, weatherOn: Bool) -> String {
        style == .lastOuting ? style.title : style.title + (weatherOn ? " · Weather on" : " · Weather off")
    }
}

/// Read-only preview. Weather is simulated. Last Outing uses the same local, trimmed
/// session as Record, with an example for people who have not recorded yet.
struct StartHeaderPicker: View {
    @AppStorage(UserSettings.Key.startHeader) private var style: StartHeaderStyle = .horizon
    let sports: [Sport]
    @State private var weather = LocalWeather.shared
    let outing: SessionLibrary.Item?
    @State private var warning = false
    @Environment(\.dynamicTypeSize) private var typeSize

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    fileprivate static let breeze = WeatherNow(
        time: 0, temperature: 21, code: 0, windSpeed: 6.5, windGust: 9.5, windFrom: 235,
        cloudCover: 0, visibility: 24_000, isDay: true, hours: [])

    fileprivate static let approachingStorm = WeatherNow(
        time: 0, temperature: 17, code: 2, windSpeed: 5, windGust: 9, windFrom: 245,
        hours: [.init(time: 0, code: 2), .init(time: 3600, code: 95)])

    private var sampleWeather: WeatherNow { warning ? Self.approachingStorm : Self.breeze }
    private var isActive: Bool { weather.isEnabled || style == .lastOuting }

    private var recordStatus: String {
        if style == .lastOuting { return "Last Outing works without location" }
        return weather.isEnabled ? style.title + " on Record" : "Turn on to show " + style.title + " on Record"
    }

    var body: some View {
        // Match Record's system margins, which grow on wider iPhones.
        List {
            VStack(alignment: .leading, spacing: 14) {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10),
                                         count: typeSize.isAccessibilitySize ? 1 : 2), spacing: 10) {
                    ForEach(StartHeaderStyle.allCases) { option in
                        choice(option)
                    }
                }
                // The sample sits right below the layouts it shows; weather is its own
                // choice underneath, so a selected layout never reads as weather on.
                preview
                VStack(alignment: .leading, spacing: 6) {
                    Text("Weather")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Theme.caption)
                        .textCase(.uppercase)
                        .padding(.horizontal, 16)
                        .padding(.top, 4)
                        .accessibilityAddTraits(.isHeader)
                    Toggle(isOn: Binding(get: { weather.isEnabled }, set: { weather.setEnabled($0) })) {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Local Conditions")
                                Text(recordStatus)
                                    .font(.caption).foregroundStyle(Theme.caption)
                            }
                        } icon: {
                            Image(systemName: "cloud.sun")
                        }
                    }
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(Theme.card, in: .rect(cornerRadius: 18))
                    .accessibilityIdentifier("settings.localWeather")
                    // Kept with the switch that grants access.
                    Text(WeatherCard.locationDisclosure)
                        .font(.footnote).foregroundStyle(Theme.caption)
                        .padding(.horizontal, 16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("settings.weatherDisclosure")
                }
            }
            // Keep the tile outlines clear of the grouped row's rounded mask.
            .padding(.vertical, 12)
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
        }
        .listStyle(.insetGrouped)
        .contentMargins(.top, 0, for: .scrollContent)
        .scrollContentBackground(.hidden)
        .background(Theme.canvas)
        .navigationTitle("Start screen")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var preview: some View {
        VStack(alignment: .leading, spacing: 6) {
            sample
                .allowsHitTesting(false)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(style != .lastOuting || outing == nil ? "Sample " + style.title + " header" : "Last Outing preview")
                .accessibilityValue(previewDetail)
                .accessibilityIdentifier("settings.preview." + style.rawValue)
            if style != .lastOuting {
                HStack(spacing: 8) {
                    Text("Sample weather")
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
                .padding(.horizontal, 16)
            }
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

    private func choice(_ option: StartHeaderStyle) -> some View {
        let selected = style == option
        return Button {
            style = option
        } label: {
            VStack(spacing: 6) {
                StartHeaderThumbnail(option: option, sports: sports, outing: outing, warning: warning, height: 60)
                HStack(spacing: 4) {
                    Text(option.title).font(.subheadline.weight(.semibold))
                    // Selection only: whether weather is on is shown under Weather.
                    if selected {
                        Image(systemName: "checkmark.circle.fill").font(.caption)
                    }
                }
                .lineLimit(1).minimumScaleFactor(0.78)
            }
            .padding(8)
            .frame(maxWidth: .infinity)
            .foregroundStyle(selected ? Color.accentColor : Color.primary)
            .background(Theme.card, in: .rect(cornerRadius: 15))
            .overlay {
                RoundedRectangle(cornerRadius: 15)
                    .strokeBorder(selected ? Color.accentColor : Theme.caption.opacity(0.58),
                                  lineWidth: selected ? 2.5 : 1)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(option.title)
        .accessibilityValue(selected ? (isActive ? "On Record" : "Saved. Turn on Local Conditions to show on Record.") : "")
        .accessibilityHint(option.detail + (option == .lastOuting ? " Works offline." : " Requires Local Conditions."))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("settings.header." + option.rawValue)
    }
}

struct StartHeaderThumbnail: View {
    let option: StartHeaderStyle
    let sports: [Sport]
    let outing: SessionLibrary.Item?
    let warning: Bool
    var height: CGFloat = 40
    private var sampleWeather: WeatherNow {
        warning ? StartHeaderPicker.approachingStorm : StartHeaderPicker.breeze
    }

    /// Use the distinctive element of each layout at thumbnail size. Text and
    /// ratings belong in the full-size sample, where they remain readable.
    var body: some View {
        ZStack {
            switch option {
            case .horizon:
                GeometryReader { proxy in
                    WeatherScene(weather: sampleWeather, outlook: WaterOutlook(sampleWeather), still: true)
                        .frame(width: proxy.size.width * 3, height: proxy.size.height * 3)
                        .scaleEffect(1.0 / 3, anchor: .topLeading)
                }
            case .wind:
                Theme.petrol
                WindDial(bearing: sampleWeather.windFrom)
                    .foregroundStyle(Theme.pearl)
                    .scaleEffect(height / 98)
                    .frame(width: height, height: height)
            case .lastOuting:
                GeometryReader { proxy in
                    HistoryRouteBanner(
                        route: outing?.summary?.historyRoute ?? .example, height: height * 1.5, fillsWidth: false)
                        .frame(width: proxy.size.width * 1.5)
                        .scaleEffect(2.0 / 3, anchor: .topLeading)
                }
                .background(Theme.card)
                .overlay(alignment: .bottomLeading) {
                    if height > 40 {
                        let sport = outing?.summary?.sport ?? outing?.entry.meta?.sport ?? .sailing
                        HStack(spacing: 4) {
                            SportIcon(sport: sport, size: 14)
                            if let summary = outing?.summary {
                                Text(UserSettings.display(for: sport).distance(summary.metrics.distance))
                            } else {
                                Text(outing == nil ? "Sample" : sport.displayName)
                            }
                        }
                        .font(.caption2.bold().monospacedDigit())
                        .foregroundStyle(Theme.pearl)
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(Theme.deepSea, in: .capsule)
                        .padding(4)
                    }
                }
            case .minimal:
                let sport = sports.first { WaterOutlook.Craft($0) == .wind } ?? sports.first ?? .sailing
                let text = WeatherText(sampleWeather, speedUnit: UserSettings.display(for: sport).speed)
                // Keep both readings, even with longer speed units in the compact row.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: height > 40 ? 3 : 2) {
                        Text(text.temperature)
                        Image(systemName: "wind")
                        Text(text.windSpeed)
                    }
                    .fixedSize()
                    VStack(spacing: 1) {
                        Text(text.temperature)
                        HStack(spacing: 2) {
                            Image(systemName: "wind")
                            Text(text.windSpeed)
                        }
                    }
                }
                .font(.system(size: height > 40 ? 13 : 10, weight: .semibold))
                .lineLimit(1).minimumScaleFactor(0.75)
                .padding(.horizontal, 6)
                .frame(maxWidth: .infinity, minHeight: 23)
                .foregroundStyle(Theme.pearl)
                .background(Theme.petrol, in: .rect(cornerRadius: 5))
            }
        }
        .frame(maxWidth: .infinity).frame(height: height)
        .clipShape(.rect(cornerRadius: 9))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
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
                HistoryRouteBanner(route: route, height: 88, fillsWidth: false)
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
