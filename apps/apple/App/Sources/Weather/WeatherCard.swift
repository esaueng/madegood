import SwiftUI
import WaterKit

/// Local conditions at the top of the start screen: the animated scene with what it
/// means for each kind of craft on the start screen, or a one-line offer to turn it on.
struct WeatherCard: View {
    let weather: LocalWeather
    /// The start screen's sports, in order: they pick the wind unit and the ratings shown.
    let sports: [Sport]
    var style: StartHeaderStyle = .horizon
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL

    var body: some View {
        Group {
            switch weather.status {
            case .off:
                if weather.choice == nil { offer }
            case .noLocation:
                notice(
                    "Location is off for MadeGood", symbol: "location.slash",
                    action: "Settings", identifier: "weather.openSettings"
                ) {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
            case .failed:
                notice(
                    "Couldn't load conditions", symbol: "cloud.sun", action: "Retry", identifier: "weather.retry"
                ) {
                    Task { await weather.refresh(force: true) }
                }
            case .loading, .ready:
                if let now = weather.current {
                    let attribution = AppleWeatherAttribution.available
                    ConditionsCard(
                        weather: now, sports: sports, style: style,
                        markWidth: attribution.map(AppleWeatherAttributionLink.width(of:)) ?? 0)
                        .contentShape(.contextMenuPreview, .rect(cornerRadius: 20))
                        .contextMenu {
                            StartHeaderMenu()
                            Divider()
                            Button("Refresh", systemImage: "arrow.clockwise") {
                                Task { await LocalWeather.shared.refresh(force: true) }
                            }
                            Button("Hide Conditions", systemImage: "eye.slash") { LocalWeather.shared.setEnabled(false) }
                        }
                        // Inside the card, so it scrolls with the weather it credits. Outside the
                        // card's accessibility element, so VoiceOver still reaches the link.
                        .overlay(alignment: .bottomTrailing) {
                            if let attribution {
                                AppleWeatherAttributionLink(attribution: attribution)
                                    .environment(\.colorScheme, .dark)
                                    // The same lift as the card's words, over a bright sea.
                                    .shadow(color: .black.opacity(0.3), radius: 2, y: 1)
                                    // Borderless, so only the mark opens the legal page, not the whole row.
                                    .buttonStyle(.borderless)
                                    .padding(.trailing, ConditionsCard.markInset)
                                    .padding(.bottom, 8)
                            }
                        }
                } else {
                    notice("Finding conditions where you are…", symbol: "location", action: nil, identifier: nil) {}
                }
            }
        }
        // Refreshes when the screen shows or the app comes back, at most every 15 minutes.
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            while !Task.isCancelled {
                await weather.refresh()
                // A restored answer can expire sooner than a full refresh interval.
                let delay = weather.expiresAt?.timeIntervalSinceNow ?? PhoneWeather.conditionsLifetime
                try? await Task.sleep(for: .seconds(max(0, delay)))
            }
        }
    }

    static let locationDisclosure = "Apple Weather gets your location rounded to ~11 km when on. Not a marine forecast."

    private var offer: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Image(systemName: "sun.haze.fill")
                    .symbolRenderingMode(.multicolor)
                    .font(.title2)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Conditions where you are")
                        .font(.subheadline.weight(.semibold))
                    Text("Show the " + style.title + " header")
                        .accessibilityIdentifier("weather.offerStyle")
                        .font(.caption)
                        .foregroundStyle(Theme.caption)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            Text(Self.locationDisclosure)
                .font(.footnote)
                .foregroundStyle(Theme.caption)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("weather.locationDisclosure")
            HStack(spacing: 12) {
                Button { weather.setEnabled(false) } label: {
                    Text("Not now").frame(maxWidth: .infinity, minHeight: 44).contentShape(.rect)
                }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.caption)
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("weather.notNow")
                Button { weather.setEnabled(true) } label: {
                    Text("Turn On").foregroundStyle(Theme.canvas).frame(maxWidth: .infinity)
                }
                    .controlSize(.large)
                    .font(.subheadline.weight(.bold))
                    .buttonStyle(.glassProminent)
                    .tint(Theme.weatherAction)
                    .accessibilityIdentifier("weather.enable")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(cardBackground)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("weather.offer")
    }

    private func notice(
        _ text: String, symbol: String, action: String?, identifier: String?, perform: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).foregroundStyle(.secondary)
            Text(text).font(.subheadline.weight(.medium))
            Spacer(minLength: 4)
            if let action {
                Button(action, action: perform)
                    .font(.subheadline.weight(.semibold))
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.accentColor)
                    .accessibilityIdentifier(identifier ?? "")
            } else {
                ProgressView()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(cardBackground)
    }

    private var cardBackground: some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        return shape.fill(Color.accentColor.opacity(0.1))
            .overlay(shape.strokeBorder(Color.accentColor.opacity(0.14), lineWidth: 1))
    }
}

/// One compact card: the scene behind the temperature, headline and wind, with either a
/// warning about the next hours or a rating per kind of craft along the bottom.
struct ConditionsCard: View {
    let weather: WeatherNow
    let sports: [Sport]
    let style: StartHeaderStyle
    /// The width of the Apple Weather mark in the bottom-right corner (0 when none), which
    /// the ratings stop short of.
    let markWidth: CGFloat

    /// The mark's distance from the card's right edge.
    static let markInset: CGFloat = 12

    /// The wind in the unit of the first wind sport shown (knots by default), else the
    /// first sport's: a sailor reads wind in knots even when a kayak is on top.
    private var speedUnit: SpeedUnit {
        let sport = sports.first { WaterOutlook.Craft($0) == .wind } ?? sports.first ?? .sailing
        return UserSettings.display(for: sport).speed
    }

    private var crafts: [WaterOutlook.Craft] {
        let shown = WaterOutlook.Craft.allCases.filter { craft in sports.contains { WaterOutlook.Craft($0) == craft } }
        return shown.isEmpty ? WaterOutlook.Craft.allCases : shown
    }

    var body: some View {
        let text = WeatherText(weather, speedUnit: speedUnit)
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        VStack(alignment: .leading, spacing: 8) {
            switch style {
            case .horizon:
                VStack(alignment: .leading, spacing: 2) {
                    Text(text.temperature)
                        .font(.system(size: 32, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .accessibilityIdentifier("weather.temperature")
                    headline(text)
                    windLine(text)
                }
                .padding(.trailing, 76)
                .frame(minHeight: 78, alignment: .topLeading)
            case .wind:
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 3) {
                        if let bearing = text.windBearing {
                            Text("Wind from \(WeatherText.compass(bearing))")
                                .font(.subheadline.weight(.semibold))
                        }
                        Text(text.windSpeed)
                            .font(.title.bold()).fontDesign(.rounded)
                            .monospacedDigit()
                        if let peak = text.gustSpeed {
                            Text("Gusts \(peak)").font(.footnote.weight(.medium))
                        }
                        headline(text)
                    }
                    Spacer(minLength: 0)
                    WindDial(bearing: text.windBearing)
                }
            case .minimal:
                VStack(alignment: .leading, spacing: 4) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) {
                            Text(text.temperature).bold()
                            windLine(text)
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        VStack(alignment: .leading) {
                            Text(text.temperature).bold()
                            windLine(text)
                        }
                    }
                    if text.outlook.sky == .fog || text.outlook.mood == .tooWindy || text.outlook.sky == .thunderstorm {
                        headline(text)
                    }
                }
                .padding(.trailing, markWidth > 0 && !needsFooter(text) ? markWidth + 8 : 0)
            case .lastOuting:
                EmptyView() // LastOutingHeader replaces this view on Record.
            }
            if needsFooter(text) {
                Group {
                    if let warning = text.warning {
                        Label(warning, systemImage: text.warningSymbol)
                            .font(.caption.weight(.bold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.black.opacity(0.55), in: .rect(cornerRadius: 10))
                            .accessibilityIdentifier("weather.warning")
                    } else {
                        HStack(spacing: 5) { chips(text.outlook) }
                    }
                }
                .padding(.trailing, markWidth > 0 ? markWidth + 8 : 0)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .foregroundStyle(.white)
        .shadow(color: .black.opacity(0.3), radius: 2, y: 1)
        .padding(.horizontal, Self.markInset)
        .padding(.vertical, 12)
        .background {
            if style == .horizon {
                WeatherScene(weather: weather, outlook: text.outlook)
                    .overlay {
                        LinearGradient(
                            colors: [.black.opacity(0.48), .black.opacity(0.28), .clear],
                            startPoint: .leading, endPoint: .trailing)
                    }
            } else {
                LinearGradient(colors: [Theme.petrol, Theme.deepSea], startPoint: .topLeading, endPoint: .bottomTrailing)
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .clipShape(shape)
        .overlay(shape.strokeBorder(.white.opacity(0.12), lineWidth: 1))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text.accessibilityLabel(for: style) + ". " + ratingsLabel(text.outlook))
        .accessibilityValue(style.title)
        .accessibilityHint("Not a marine forecast.")
        .accessibilityIdentifier("weather.card")
    }

    private func needsFooter(_ text: WeatherText) -> Bool {
        style != .minimal || text.warning != nil || text.outlook.ratings.values.contains(.stayAshore)
    }

    private func headline(_ text: WeatherText) -> some View {
        Text(text.headline)
            .font(.subheadline.weight(.bold))
            .fontDesign(.rounded)
            .accessibilityIdentifier("weather.headline")
    }

    private func windLine(_ text: WeatherText) -> some View {
        // A List's automatic Label style can reserve the entire proposed width
        // inside ViewThatFits, leaving the wind text with a zero-width column.
        HStack(spacing: 6) {
            Image(systemName: "wind")
            Text(text.wind)
        }
            .font(.footnote.weight(.semibold))
            .monospacedDigit()
            .accessibilityIdentifier("weather.wind")
    }

    /// One small capsule per craft on the start screen: its icon and the rating.
    /// When every craft rates the same, one capsule with all their icons.
    @ViewBuilder private func chips(_ outlook: WaterOutlook) -> some View {
        let ratings = crafts.map { outlook.ratings[$0] ?? .fair }
        let groups: [[WaterOutlook.Craft]] =
            Set(ratings).count == 1 && crafts.count > 1 ? [crafts] : crafts.map { [$0] }
        ForEach(groups, id: \.self) { group in
            let rating = outlook.ratings[group[0]] ?? .fair
            HStack(spacing: 4) {
                ForEach(group, id: \.self) { craft in
                    SportIcon(sport: WeatherText.icon(for: craft, among: sports), size: 13)
                }
                Text(WeatherText.ratingWord(rating))
                    .foregroundStyle(WeatherText.ratingColor(rating))
            }
            .font(.caption2.weight(.bold))
            .lineLimit(1)
            // Shrinks rather than running under the Apple Weather mark.
            .minimumScaleFactor(0.6)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(.black.opacity(0.32), in: .capsule)
            .shadow(radius: 0)
            .accessibilityIdentifier("weather.rating.\(group.map(\.rawValue).joined(separator: "."))")
        }
    }

    private func ratingsLabel(_ outlook: WaterOutlook) -> String {
        crafts.map { craft in
            "\(WeatherText.craftName(craft)): \(WeatherText.ratingWord(outlook.ratings[craft] ?? .fair))"
        }.joined(separator: ", ")
    }
}

/// North stays at the top. The coral tip points toward the wind's source, not the phone's heading.
struct WindDial: View {
    let bearing: Double?

    var body: some View {
        ZStack {
            Circle().stroke(.white.opacity(0.25), lineWidth: 1).padding(14)
            ForEach(0..<36, id: \.self) { tick in
                Rectangle()
                    .fill(.white.opacity(tick.isMultiple(of: 3) ? 0.85 : 0.35))
                    .frame(width: 1, height: tick.isMultiple(of: 3) ? 5 : 2)
                    .frame(height: 64, alignment: .top)
                    .rotationEffect(.degrees(Double(tick) * 10))
            }
            VStack { Text("N"); Spacer(); Text("S") }
            HStack { Text("W"); Spacer(); Text("E") }
            if let bearing {
                ZStack {
                    Image(systemName: "arrowtriangle.up.fill")
                        .resizable()
                        .foregroundStyle(Theme.coral)
                        .frame(width: 15, height: 26)
                        .offset(y: -12)
                    Image(systemName: "arrowtriangle.down.fill")
                        .resizable()
                        .foregroundStyle(Theme.pearl)
                        .frame(width: 15, height: 26)
                        .offset(y: 12)
                    Circle().fill(Theme.deepSea).frame(width: 7, height: 7)
                }
                .rotationEffect(.degrees(bearing))
            } else {
                Circle().fill(Theme.pearl).frame(width: 8, height: 8)
            }
        }
        .font(.system(size: 10, weight: .bold))
        .frame(width: 92, height: 92)
        .accessibilityHidden(true)
    }
}
