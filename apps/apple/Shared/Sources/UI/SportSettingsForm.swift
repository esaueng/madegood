import SwiftUI
import WaterKit

/// One sport's settings, the same on the watch and the iPhone. Changes save at once and
/// are sent to the other device (`SettingsStore`). The in-session alerts (distance alert,
/// turnaround alert, spoken cues, run callouts, paddling targets) are on one sub-page,
/// `AlertsAndCuesForm`,
/// so the main form stays short on the watch.
struct SportSettingsForm: View {
    let sport: Sport
    @State private var store = SettingsStore.shared

    var body: some View {
        let settings = store[sport]
        ThemedForm {
            #if os(iOS)
                units
            #endif

            Section {
                Picker("Opens on", selection: store.binding(sport, \.firstScreen)) {
                    ForEach(LiveScreen.allCases, id: \.self) { screen in
                        Label(screen.title, systemImage: screen.symbolName).tag(screen)
                    }
                }
                .accessibilityIdentifier("sportSettings.firstScreen")
                Toggle("Auto-pause", isOn: store.binding(sport, \.autoPause))
                    .accessibilityIdentifier("sportSettings.autoPause")
            } header: {
                Text("Session")
            } footer: {
                Text("Auto-pause stops the clock after 10 s at rest.")
            }

            Section {
                Picker("Countdown", selection: store.binding(sport, \.countdownMinutes)) {
                    ForEach(SportSettings.countdownChoices, id: \.self) { minutes in
                        Text(minutes == 0 ? "Off" : "\(minutes) min").tag(minutes)
                    }
                }
                .accessibilityIdentifier("sportSettings.countdown")
                #if os(iOS)
                    let actionTitle = "Watch Ultra Action button"
                #else
                    let actionTitle = "Action button"
                #endif
                Picker(actionTitle, selection: store.binding(sport, \.actionButton)) {
                    ForEach(ActionButtonAction.allCases, id: \.self) { action in
                        Text(action.title).tag(action)
                    }
                }
                .accessibilityIdentifier("sportSettings.actionButton")
            } header: {
                Text("Start")
            } footer: {
                // How the countdown behaves matters only once one is set.
                if settings.countdownMinutes > 0 {
                    Text(Self.countdownFooter(sport))
                        .accessibilityIdentifier("sportSettings.countdownFooter")
                }
            }

            Section {
                #if os(watchOS)
                    NavigationLink(value: WatchPage.alertsAndCues(sport)) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Alerts and cues")
                            Text(AlertsSummary.text(settings, sport: sport))
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("sportSettings.alertsAndCues")
                #else
                    NavigationLink {
                        AlertsAndCuesForm(sport: sport)
                    } label: {
                        LabeledContent("Alerts and cues", value: AlertsSummary.text(settings, sport: sport))
                    }
                    .accessibilityIdentifier("sportSettings.alertsAndCues")
                #endif
            }

            #if os(watchOS)
                units
            #endif

            if sport == .windsurfing {
                let unit = settings.resolvedSpeedUnit(for: sport)
                Section {
                    Picker("Planing speed", selection: store.binding(sport, \.planingSpeedThreshold)) {
                        ForEach(SportSettings.planingSpeedChoices, id: \.self) { speed in
                            let value = unit.display(speed).text
                            Text(speed == SportSettings.defaultPlaningSpeedThreshold ? "\(value) (Default)" : value)
                                .tag(speed)
                        }
                    }
                    .accessibilityIdentifier("sportSettings.planingSpeedThreshold")
                } header: {
                    Text("Planing")
                } footer: {
                    Text("Used for planing time and run callouts.")
                }
            }

            #if os(iOS)
                if sport == .motorboating {
                    FuelSettingsSection(sport: sport)
                }
            #endif

            Section {
                Toggle("Save to Health", isOn: store.binding(sport, \.savesWorkout))
                    .accessibilityIdentifier("sportSettings.saveWorkout")
                Toggle(
                    "Show on start screen",
                    isOn: Binding(
                        get: { !store[sport].isHidden },
                        set: { shown in store.update(sport) { $0.isHidden = !shown } })
                )
                .disabled(!store[sport].isHidden && !store.canHide(sport))
                .accessibilityIdentifier("sportSettings.visible")
            } footer: {
                Group {
                    if !store[sport].isHidden && !store.canHide(sport) {
                        Text("At least one sport stays on the start screen.")
                    } else {
                        Text(Self.healthFooter)
                    }
                }
                .accessibilityIdentifier("sportSettings.healthFooter")
            }
        }
        .tint(.accentColor)
        .navigationTitle(sport.displayName)
    }

    private var units: some View {
        Section {
            Picker("Speed", selection: store.binding(sport, \.speedUnit)) {
                Text("Automatic (\(SpeedUnit.automatic(for: sport).symbol))").tag(SpeedUnit?.none)
                ForEach(SpeedUnit.allCases, id: \.self) { unit in
                    Text(unit.symbol).tag(SpeedUnit?.some(unit))
                }
            }
            .accessibilityIdentifier("sportSettings.speedUnit")
            Picker("Distance", selection: store.binding(sport, \.distanceUnit)) {
                Text("Automatic (\(DistanceUnit.automatic(for: sport).symbol))").tag(DistanceUnit?.none)
                ForEach(DistanceUnit.allCases, id: \.self) { unit in
                    Text(unit.name).tag(DistanceUnit?.some(unit))
                }
            }
            .accessibilityIdentifier("sportSettings.distanceUnit")
        } header: {
            Text("Units")
        }
    }

    static func countdownFooter(_ sport: Sport) -> String {
        #if os(watchOS)
            sport == .sailing
                ? "Taps each minute and the last 10 s. Sync rounds to the nearest minute."
                : "Taps each minute and the last 10 s. Recording starts at zero."
        #else
            sport == .sailing
                ? "Taps each minute and over the last 10 s. Sync rounds to the nearest minute at a start signal. On Apple Watch Ultra, the Action button syncs the countdown, then does the action above."
                : "Taps each minute and over the last 10 s. Recording begins at zero. On Apple Watch Ultra, the Action button skips the countdown, then does the action above."
        #endif
    }

    #if os(watchOS)
        /// Short enough to read beside the switches on a 40 mm watch.
        static let healthFooter = "MadeGood also saves your session."
    #else
        static let healthFooter = "Sessions stay in MadeGood whether or not they are saved to Health."
    #endif
}

/// The in-session alerts of one sport, one tap below `SportSettingsForm`: the distance
/// alert, the spoken cues that can depend on it, windsurfing run callouts and paddling
/// targets, so every alert and what it depends on is on one page.
struct AlertsAndCuesForm: View {
    let sport: Sport
    @State private var store = SettingsStore.shared

    var body: some View {
        let distanceUnit = store[sport].resolvedDistanceUnit(for: sport)
        ThemedForm {
            Section {
                Picker("Distance alert", selection: store.binding(sport, \.distanceAlert)) {
                    Text("Off").tag(Double?.none)
                    ForEach(SportSettings.distanceAlertChoices, id: \.self) { value in
                        Text("Every \(ShortNumber.text(value)) \(distanceUnit.symbol)").tag(Double?.some(value))
                    }
                }
                .accessibilityIdentifier("sportSettings.distanceAlert")
            } header: {
                Text("Distance alert")
            } footer: {
                #if os(watchOS)
                    Text("Taps your wrist at each mark.")
                #else
                    Text("Shows a banner at each mark.")
                #endif
            }

            TurnaroundSection(sport: sport)

            SpokenCuesSection(sport: sport)

            PersonalRecordAlertSection(sport: sport)

            if sport == .windsurfing {
                RunCalloutsSection(sport: sport)
            }

            if sport.isPaddling {
                PaddlingTargetsSection(sport: sport)
            }
        }
        .tint(.accentColor)
        #if os(watchOS)
            // The full title does not fit beside the clock on a 40 mm watch.
            .navigationTitle("Alerts")
        #else
            .navigationTitle("Alerts and cues")
        #endif
    }
}

/// The "Alerts and cues" row's value: what is on, or "Off".
enum AlertsSummary {
    /// "Every 1 km · Cues · Targets", "Off".
    static func text(_ settings: SportSettings, sport: Sport) -> String {
        var parts: [String] = []
        if let alert = settings.distanceAlert {
            parts.append("Every \(ShortNumber.text(alert)) \(settings.resolvedDistanceUnit(for: sport).symbol)")
        }
        if let minutes = settings.turnaroundMinutes {
            parts.append("Turn back \(BackToLaunchText.budget(minutes: minutes))")
        }
        if settings.hasActiveSpokenCues { parts.append("Cues") }
        if sport == .windsurfing, settings.spokenCues.runCallouts { parts.append("Callouts") }
        if sport.isPaddling, settings.targetStrokeRate != nil || settings.targetSpeed != nil {
            parts.append("Targets")
        }
        // On by default, so it is named only when nothing else is on, instead of "Off".
        if parts.isEmpty, settings.recordAlert { return "Personal bests" }
        return parts.isEmpty ? "Off" : parts.joined(separator: " · ")
    }
}

extension SportSettings {
    /// A lap, distance alert or timer cue is on and can fire (run callouts aside): the
    /// distance alert cue counts only with a distance alert set.
    var hasActiveSpokenCues: Bool {
        spokenCues.onLap || spokenCues.everyMinutes > 0 || (spokenCues.onDistanceAlert && distanceAlert != nil)
    }
}

/// The turnaround alert's budget (docs/metrics.md "Turnaround alert"): off by default.
private struct TurnaroundSection: View {
    let sport: Sport
    @State private var store = SettingsStore.shared

    var body: some View {
        let settings = store[sport]
        Section {
            Picker("Turnaround alert", selection: store.binding(sport, \.turnaroundMinutes)) {
                // A budget set elsewhere (a launch argument) stays listed.
                let choices = SportSettings.turnaroundChoices
                let extra = settings.turnaroundMinutes.flatMap { choices.contains($0) ? nil : $0 }
                Text("Off").tag(Int?.none)
                ForEach((choices + [extra].compactMap { $0 }).sorted(), id: \.self) { minutes in
                    Text(BackToLaunchText.budget(minutes: minutes)).tag(Int?.some(minutes))
                }
            }
            .accessibilityIdentifier("sportSettings.turnaround")
        } header: {
            Text("Turnaround alert")
        } footer: {
            Text(
                "Says \"Turn back\" when half this time has passed, or earlier if a cautious estimate of the time back to where you started says so (rests count). It repeats every 2 min until you tap Heading back; Later holds it off for 2 min. \(BackToLaunchText.notForNavigation)."
            )
        }
    }
}

/// Paddling target ranges (docs/metrics.md, "Paddling targets"): a stroke rate band in
/// strokes a minute and a speed band entered in the sport's speed unit, stored in m/s. Both
/// are off until switched on.
private struct PaddlingTargetsSection: View {
    let sport: Sport
    @State private var store = SettingsStore.shared

    var body: some View {
        let settings = store[sport]
        let unit = settings.resolvedSpeedUnit(for: sport)
        Section {
            Toggle(
                "Stroke rate target",
                isOn: Binding(
                    get: { store[sport].targetStrokeRate != nil },
                    set: { on in
                        store.update(sport) { $0.targetStrokeRate = on ? SportSettings.defaultTargetStrokeRate : nil }
                    })
            )
            .accessibilityIdentifier("sportSettings.targetStrokeRate")
            boundPickers(.strokeRate)

            Toggle(
                "Speed target",
                isOn: Binding(
                    get: { store[sport].targetSpeed != nil },
                    set: { on in
                        store.update(sport) { $0.targetSpeed = on ? SportSettings.defaultTargetSpeed(in: unit) : nil }
                    })
            )
            .accessibilityIdentifier("sportSettings.targetSpeed")
            boundPickers(.speed)
        } header: {
            Text("Targets")
        } footer: {
            #if os(watchOS)
                Text(
                    "Taps your wrist when stroke rate or speed has been outside its range for 5 s, and softly when it's back. Starts 10 s after you get going. Quiet while paused."
                )
            #else
                Text(
                    "Shows Low or High on the live screen. The device recording the session taps when stroke rate or speed has been outside its range for 5 s, and softly when it's back. Starts 10 s after you get going. Quiet while paused."
                )
            #endif
        }
    }

    /// "From" and "To" of a target that is on.
    private func boundPickers(_ target: TargetBound.Target) -> some View {
        ForEach([TargetRange.Bound.lower, .upper], id: \.self) { bound in
            let bound = TargetBound(sport: sport, target: target, bound: bound)
            if let editor = BoundEditor(bound, store: store) {
                boundPicker(bound, editor)
            }
        }
    }

    private func boundPicker(_ bound: TargetBound, _ editor: BoundEditor) -> some View {
        #if os(watchOS)
            // Its list opens on the current value, not at the top of 121 stroke rates, and
            // goes back once a value is picked (`TargetBoundPage`).
            return NavigationLink(value: WatchPage.targetBound(bound)) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(editor.title)
                    Text(editor.currentLabel)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityLabel(editor.spokenTitle)
            .accessibilityValue(editor.exact)
            .accessibilityIdentifier(editor.identifier)
        #else
            return Picker(selection: Binding(get: { editor.current }, set: { editor.select($0) })) {
                ForEach(editor.choices, id: \.stored) { choice in
                    Text(choice.label)
                        .accessibilityLabel(choice.exact)
                        .tag(choice.stored)
                }
            } label: {
                Text(editor.title).accessibilityLabel(editor.spokenTitle)
            }
            .accessibilityValue(editor.exact)
            .accessibilityIdentifier(editor.identifier)
        #endif
    }
}

/// One bound of one of a sport's paddling targets.
struct TargetBound: Hashable {
    enum Target { case strokeRate, speed }

    let sport: Sport
    let target: Target
    let bound: TargetRange.Bound
}

/// What a bound picker shows and saves, from the settings as they are now; nil while the
/// target is off. Picked from `TargetRange.pickerOptions`: the selection is the stored value
/// itself, and a pick that would not leave a valid range (`moving`) is ignored, so a picker
/// change is never saved as a deletion.
@MainActor
private struct BoundEditor {
    let title: String
    let spokenTitle: String
    let identifier: String
    let choices: [BoundChoice]
    let current: Double
    let currentLabel: String
    /// The current bound as VoiceOver reads it.
    let exact: String
    let select: (Double) -> Void

    init?(_ target: TargetBound, store: SettingsStore) {
        let sport = target.sport
        let settings = store[sport]
        switch target.target {
        case .strokeRate:
            guard let range = settings.targetStrokeRate else { return nil }
            self.init(
                target.bound, range: range, grid: SportSettings.targetStrokeRateChoices, toStored: { $0 },
                fromStored: { $0 }, symbol: "spm", target: "Stroke rate target",
                identifier: "sportSettings.targetStrokeRate"
            ) { moved in
                guard SportSettings.acceptsTargetStrokeRate(moved) else { return }
                store.update(sport) { $0.targetStrokeRate = moved }
            }
        case .speed:
            guard let range = settings.targetSpeed else { return nil }
            // Choices compare and store in m/s: viewing in another unit never changes a
            // bound, and no choice can make the bounds meet.
            let unit = settings.resolvedSpeedUnit(for: sport)
            self.init(
                target.bound, range: range, grid: SportSettings.targetSpeedChoices(in: unit), toStored: unit.toSI,
                fromStored: unit.fromSI, symbol: unit.symbol, target: "Speed target",
                identifier: "sportSettings.targetSpeed"
            ) { moved in
                guard SportSettings.acceptsTargetSpeed(moved) else { return }
                store.update(sport) { $0.targetSpeed = moved }
            }
        }
    }

    private init(
        _ bound: TargetRange.Bound, range: TargetRange, grid: [Double], toStored: (Double) -> Double,
        fromStored: (Double) -> Double, symbol: String, target: String, identifier: String,
        save: @escaping (TargetRange) -> Void
    ) {
        let current = bound == .lower ? range.lower : range.upper
        let label = { (value: Double) in BoundText.text(value, grid: grid, symbol: symbol) }
        let options = range.pickerOptions(
            for: bound, grid: grid, toStored: toStored, fromStored: fromStored, label: label)
        title = bound == .lower ? "From" : "To"
        spokenTitle = "\(target) \(title.lowercased())"
        self.identifier = identifier + (bound == .lower ? "Low" : "High")
        self.current = current
        currentLabel = label(fromStored(current))
        exact = BoundText.value(fromStored(current), grid: grid, symbol: symbol)
        // Each choice as shown ("≈3.5 kn" between steps) and as VoiceOver reads it: a step as
        // "3.5 kn", the current bound between steps as "Current, 3.499 kn", never as a step.
        choices = options.map { option in
            BoundChoice(
                stored: option.stored, label: option.label,
                exact: BoundText.spoken(fromStored(option.stored), grid: grid, symbol: symbol))
        }
        select = { value in
            guard value != current, let moved = range.moving(bound, to: value) else { return }
            save(moved)
        }
    }
}

/// One choice in a bound picker: the stored value, its text, and what VoiceOver reads, which
/// differs only for a bound between the steps ("≈3.9 kn" reads "Current, 3.89 kn").
struct BoundChoice: Hashable {
    var stored: Double
    var label: String
    var exact: String
}

/// A target bound's text: "55 spm", "2.5 kn", or "≈3.9 kn" for a bound between the
/// picker's steps (set in another unit or on the other device), so it does not read as
/// two decimals among 0.5 steps. Display only: the stored bound is never rounded, and
/// VoiceOver reads it with enough decimals to tell it from every step.
enum BoundText {
    static func text(_ value: Double, grid: [Double], symbol: String) -> String {
        guard !onGrid(value, grid) else { return "\(ShortNumber.text(value)) \(symbol)" }
        return "≈\(number(value, decimals: 1)) \(symbol)"
    }

    /// A bound as VoiceOver reads it in a picker's options: "3.5 kn" for a step, and
    /// "Current, 3.499 kn" for the current bound between steps, so it never sounds like the
    /// step beside it (1.8 m/s is 3.49892 kn, next to the 3.5 kn step).
    static func spoken(_ value: Double, grid: [Double], symbol: String) -> String {
        guard !onGrid(value, grid) else { return "\(ShortNumber.text(value)) \(symbol)" }
        return "Current, \(exact(value, grid: grid)) \(symbol)"
    }

    /// A bound as VoiceOver reads it as the row's value: "3.5 kn", or "3.499 kn" between steps.
    static func value(_ value: Double, grid: [Double], symbol: String) -> String {
        guard !onGrid(value, grid) else { return "\(ShortNumber.text(value)) \(symbol)" }
        return "\(exact(value, grid: grid)) \(symbol)"
    }

    /// A bound between steps with as many decimals (2 to 6) as it takes to differ from every
    /// step's text: "3.89", "3.499". A value within 1e-6 of a step counts as that step.
    static func exact(_ value: Double, grid: [Double]) -> String {
        let steps = Set(grid.map(ShortNumber.text))
        for decimals in 2..<6 {
            let text = number(value, decimals: decimals)
            if !steps.contains(text) { return text }
        }
        return number(value, decimals: 6)
    }

    static func onGrid(_ value: Double, _ grid: [Double]) -> Bool {
        grid.contains { abs($0 - value) <= 1e-6 * max(1, abs($0)) }
    }

    private static func number(_ value: Double, decimals: Int) -> String {
        value.formatted(
            .number.precision(.fractionLength(0...decimals)).locale(Locale(identifier: "en_US_POSIX")))
    }
}

#if os(watchOS)
    /// The list of values for one bound (`WatchPage.targetBound`). It closes if the target is
    /// switched off meanwhile, on the iPhone.
    struct TargetBoundPage: View {
        let bound: TargetBound
        @State private var store = SettingsStore.shared
        @Environment(\.dismiss) private var dismiss

        var body: some View {
            if let editor = BoundEditor(bound, store: store) {
                BoundList(
                    title: editor.title, choices: editor.choices, current: editor.current, select: editor.select)
            } else {
                Color.clear.onAppear { dismiss() }
            }
        }
    }

    private struct BoundList: View {
        let title: String
        let choices: [BoundChoice]
        let current: Double
        let select: (Double) -> Void
        @Environment(\.dismiss) private var dismiss

        var body: some View {
            ScrollViewReader { proxy in
                List(choices, id: \.stored) { choice in
                    Button {
                        select(choice.stored)
                        dismiss()
                    } label: {
                        HStack {
                            Text(choice.label)
                            Spacer()
                            if choice.stored == current {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                    }
                    .accessibilityLabel(choice.exact)
                    .accessibilityAddTraits(choice.stored == current ? .isSelected : [])
                    .id(choice.stored)
                }
                .onAppear { proxy.scrollTo(current, anchor: .center) }
            }
            .navigationTitle(title)
        }
    }
#endif

#if os(iOS)
    /// Burn rates for the motorboat fuel estimate, entered in the chosen unit per hour and
    /// stored in liters per hour.
    private struct FuelSettingsSection: View {
        let sport: Sport
        @State private var store = SettingsStore.shared

        var body: some View {
            let unit = store[sport].fuelUnit
            Section {
                Picker("Fuel unit", selection: store.binding(sport, \.fuelUnit)) {
                    Text("Liters").tag(VolumeUnit.litres)
                    Text("US gallons").tag(VolumeUnit.usGallons)
                }
                .accessibilityIdentifier("sportSettings.fuelUnit")
                rateField("Under way", field: \.fuelBurnRate, unit: unit, identifier: "sportSettings.fuelBurn")
                rateField("Idle", field: \.idleFuelBurnRate, unit: unit, identifier: "sportSettings.fuelIdleBurn")
            } header: {
                Text("Fuel estimate")
            } footer: {
                Text(
                    "Your engine's burn per hour at cruising speed, and while idling or maneuvering (0 if you shut it down). Fuel is shown as an estimate, never a measurement."
                )
            }
        }

        private func rateField(
            _ title: String, field: WritableKeyPath<SportSettings, Double?>, unit: VolumeUnit, identifier: String
        ) -> some View {
            let binding = Binding<Double?>(
                get: { store[sport][keyPath: field].map { (unit.fromLitres($0) * 100).rounded() / 100 } },
                set: { value in
                    store.update(sport) { settings in
                        let litres = value.map(unit.toLitres)
                        let valid = litres.map { $0.isFinite && $0 >= 0 && $0 <= SportSettings.maxFuelBurnRate } ?? true
                        settings[keyPath: field] = valid ? litres : nil
                    }
                })
            return LabeledContent(title) {
                HStack(spacing: 4) {
                    TextField("Off", value: binding, format: .number.precision(.fractionLength(0...2)))
                        .keyboardType(.decimalPad)
                        .multilineTextAlignment(.trailing)
                        .accessibilityIdentifier(identifier)
                    Text("\(unit.symbol)/h").foregroundStyle(.secondary)
                }
            }
        }
    }
#endif

extension LiveScreen {
    var title: String {
        switch self {
        case .speed: "Speed"
        case .distance: "Distance"
        case .time: "Time"
        case .heartRate: "Heart rate"
        case .map: "Map"
        }
    }

    var symbolName: String {
        switch self {
        case .speed: "gauge.with.needle"
        case .distance: "point.topleft.down.to.point.bottomright.curvepath"
        case .time: "stopwatch"
        case .heartRate: "heart"
        case .map: "map"
        }
    }
}

extension DistanceUnit {
    var name: String {
        switch self {
        case .metric: "Kilometers"
        case .nauticalMiles: "Nautical miles"
        case .statuteMiles: "Miles"
        }
    }
}

enum ShortNumber {
    /// "0.25", "1", "10": no trailing zeros.
    static func text(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...2)).locale(Locale(identifier: "en_US_POSIX")))
    }
}

/// "4.20 nm · Tue": the last session of a sport, for its start card.
enum LastSessionText {
    static func text(distance: Double, date: Date, unit: DistanceUnit, now: Date = DemoClock.now) -> String {
        let when = day(date, now: now)
        let result = unit.display(distance)
        // Show the smallest display interval rather than implying no movement.
        if result.value == 0 {
            let limit = unit == .metric ? "1 m" : "0.01 " + unit.symbol
            return "<" + limit + " · " + when
        }
        return "\(result.text) · \(when)"
    }

    static func day(_ date: Date, now: Date = DemoClock.now) -> String {
        let calendar = Calendar.current
        if calendar.isDate(date, inSameDayAs: now) { return "Today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
            calendar.isDate(date, inSameDayAs: yesterday)
        {
            return "Yesterday"
        }
        if let days = calendar.dateComponents([.day], from: date, to: now).day, days < 6 {
            return date.formatted(.dateTime.weekday(.abbreviated))
        }
        return date.formatted(.dateTime.day().month(.abbreviated))
    }
}

/// A short banner for a distance alert, shown over the live session; also the live banner
/// for run callouts, target cues and a muted cue (`LiveBanner`).
struct DistanceAlertBanner: View {
    let text: String
    var systemImage = "flag.checkered"
    /// A second, smaller line: "Cue muted: water lock".
    var note: String?
    var identifier = "distanceAlert.banner"
    var runSpeed: String?
    @Environment(\.dynamicTypeSize) private var typeSize

    #if os(iOS)
        /// Two separate caption lines round differently from a single multiline Text.
        /// Measure the same label and optional note as the incoming cue.
        static func feedbackSpace(spoken: Bool) -> some View {
            DistanceAlertBanner(text: "0", systemImage: "trophy.fill", note: spoken ? "0" : nil)
                .padding(.vertical, 2)  // Allow for differing symbol ascents.
                .hidden()
                .accessibilityHidden(true)
        }
    #endif

    // The trophy already identifies a personal best on a narrow Watch.
    var runWithoutPrefix: String? {
        guard runSpeed != nil, text.hasPrefix("New best · ") else { return nil }
        return String(text.dropFirst("New best · ".count))
    }

    var compactRunTitle: String {
        let title = (runWithoutPrefix ?? text).components(separatedBy: " · ")[0]
        return title.hasPrefix("Run ") ? title : "Runs"
    }

    var body: some View {
        // Keep the cue and any muted-audio explanation together.
        Label {
            VStack(alignment: .leading, spacing: 0) {
                #if os(watchOS)
                    if let runSpeed {
                        ViewThatFits(in: .horizontal) {
                            Text(text).fixedSize()
                            if let runWithoutPrefix { Text(runWithoutPrefix).fixedSize() }
                            // Keep the run and speed on one line above the small Watch's lower edge.
                            Text("\(compactRunTitle) · \(runSpeed)")
                                .font(.caption2.weight(.semibold).monospacedDigit())
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                                .dynamicTypeSize(...(runWithoutPrefix == nil ? DynamicTypeSize.accessibility5 : .xxLarge))
                        }
                    } else if identifier == "distanceAlert.banner" {
                        Text(text).lineLimit(1).minimumScaleFactor(0.7)
                    } else {
                        Text(text)
                    }
                #else
                    ViewThatFits(in: .horizontal) {
                        Text(text).fixedSize()
                        if let runWithoutPrefix { Text(runWithoutPrefix).fixedSize() }
                        if let runSpeed {
                            let run = runWithoutPrefix ?? text
                            Text(run.hasPrefix("Run ") ? run : "Runs · \(runSpeed)")
                                .lineLimit(1).minimumScaleFactor(0.75)
                        } else {
                            Text(text).lineLimit(1).minimumScaleFactor(0.7)
                        }
                    }
                #endif
                if let note {
                    Text(note).font(.caption.weight(.semibold))
                        #if os(iOS)
                        .lineLimit(1).minimumScaleFactor(0.7)
                        #endif
                }
            }
        } icon: {
            #if os(watchOS)
                // Leave room for the run number. A trophy still identifies a new best.
                if runWithoutPrefix != nil {
                    Image(systemName: systemImage).font(.system(size: 14, weight: .semibold))
                } else if identifier != "distanceAlert.banner" && (runSpeed == nil || !typeSize.isAccessibilitySize) {
                    Image(systemName: systemImage)
                }
            #else
                Image(systemName: systemImage)
            #endif
        }
        // On iPhone this is a reading beside the recording status. On Watch it may
        // sit over the map and needs a solid background.
        #if os(watchOS)
            .font(.subheadline.weight(.semibold).monospacedDigit())
            .foregroundStyle(Theme.pearl)
            .lineLimit(2)
            .minimumScaleFactor(0.7)
            .padding(.horizontal, 6)
            .padding(.vertical, 5)
            .background(Theme.petrol, in: .capsule)
            .overlay(Capsule().strokeBorder(Theme.brightPetrol, lineWidth: 1.5))
            .shadow(color: .black.opacity(0.4), radius: 6, y: 2)
        #else
            .font((typeSize.isAccessibilitySize ? Font.caption : .subheadline).weight(.semibold).monospacedDigit())
            .foregroundStyle(.primary)
            .multilineTextAlignment(.trailing)
            .fixedSize(horizontal: false, vertical: true)
        #endif
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(identifier)
    }
}

extension ActionButtonAction {
    var title: String {
        switch self {
        case .lap: "Lap"
        case .mark: "Drop pin"
        case .manOverboard: "Man overboard"
        }
    }
}
