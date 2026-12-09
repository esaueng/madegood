import SwiftUI
import WaterKit

/// One sport's settings, the same on the watch and the iPhone. Changes save at once and
/// are sent to the other device (`SettingsStore`).
struct SportSettingsForm: View {
    let sport: Sport
    @State private var store = SettingsStore.shared

    var body: some View {
        let settings = store[sport]
        let distanceUnit = settings.resolvedDistanceUnit(for: sport)
        Form {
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

            Section {
                Picker("Opens on", selection: store.binding(sport, \.firstScreen)) {
                    ForEach(LiveScreen.allCases, id: \.self) { screen in
                        Label(screen.title, systemImage: screen.symbolName).tag(screen)
                    }
                }
                .accessibilityIdentifier("sportSettings.firstScreen")
                Picker("Distance alert", selection: store.binding(sport, \.distanceAlert)) {
                    Text("Off").tag(Double?.none)
                    ForEach(SportSettings.distanceAlertChoices, id: \.self) { value in
                        Text("Every \(ShortNumber.text(value)) \(distanceUnit.symbol)").tag(Double?.some(value))
                    }
                }
                .accessibilityIdentifier("sportSettings.distanceAlert")
                Toggle("Auto-pause", isOn: store.binding(sport, \.autoPause))
                    .accessibilityIdentifier("sportSettings.autoPause")
            } header: {
                Text("Session")
            } footer: {
                #if os(watchOS)
                    Text("Auto-pause stops the clock after 10 s at rest. Distance alerts tap your wrist at each mark.")
                #else
                    Text("Auto-pause stops the clock after 10 s at rest. Distance alerts show a banner at each mark.")
                #endif
            }

            SpokenCuesSection(sport: sport)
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
                Text("Back to launch")
            } footer: {
                Text(
                    "Alerts once when the time out plus the estimated time back to where you started reaches the budget. The estimate is a straight line at your speed toward launch, never while paused. Not for navigation."
                )
            }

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
                } footer: {
                    Text("Sets the speed used to estimate time spent planing.")
                }
            }

            if sport.isPaddling {
                PaddlingTargetsSection(sport: sport)
            }

            Section {
                Picker("Countdown", selection: store.binding(sport, \.countdownMinutes)) {
                    ForEach(SportSettings.countdownChoices, id: \.self) { minutes in
                        Text(minutes == 0 ? "Off" : "\(minutes) min").tag(minutes)
                    }
                }
                .accessibilityIdentifier("sportSettings.countdown")
                Picker("Action button", selection: store.binding(sport, \.actionButton)) {
                    ForEach(ActionButtonAction.allCases, id: \.self) { action in
                        Text(action.title).tag(action)
                    }
                }
                .accessibilityIdentifier("sportSettings.actionButton")
            } header: {
                Text("Start")
            } footer: {
                if sport == .sailing {
                    Text(
                        "Taps each minute and over the last 10 s. Sync rounds to the nearest minute at a start signal. On Apple Watch Ultra, the Action button syncs the countdown, then does the action above."
                    )
                } else {
                    Text(
                        "Taps each minute and over the last 10 s. Recording begins at zero. On Apple Watch Ultra, the Action button skips the countdown, then does the action above."
                    )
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
                if !store[sport].isHidden && !store.canHide(sport) {
                    Text("At least one sport stays on the start screen.")
                } else {
                    Text("Sessions stay in MadeGood whether or not they are saved to Health.")
                }
            }
        }
        .tint(.accentColor)
        .navigationTitle(sport.displayName)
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
            if let range = settings.targetStrokeRate {
                let text = { (value: Double) in "\(ShortNumber.text(value)) spm" }
                ForEach([TargetRange.Bound.lower, .upper], id: \.self) { bound in
                    boundPicker(
                        bound, range: range, grid: SportSettings.targetStrokeRateChoices, toStored: { $0 },
                        fromStored: { $0 }, label: text, identifier: "sportSettings.targetStrokeRate"
                    ) { moved in
                        guard SportSettings.acceptsTargetStrokeRate(moved) else { return }
                        store.update(sport) { $0.targetStrokeRate = moved }
                    }
                }
            }

            Toggle(
                "Speed target",
                isOn: Binding(
                    get: { store[sport].targetSpeed != nil },
                    set: { on in
                        store.update(sport) { $0.targetSpeed = on ? SportSettings.defaultTargetSpeed(in: unit) : nil }
                    })
            )
            .accessibilityIdentifier("sportSettings.targetSpeed")
            if let range = settings.targetSpeed {
                // Choices compare and store in m/s: viewing in another unit never changes a
                // bound, and no choice can make the bounds meet.
                let text = { (value: Double) in "\(ShortNumber.text(value)) \(unit.symbol)" }
                ForEach([TargetRange.Bound.lower, .upper], id: \.self) { bound in
                    boundPicker(
                        bound, range: range, grid: SportSettings.targetSpeedChoices(in: unit),
                        toStored: unit.toSI, fromStored: unit.fromSI, label: text,
                        identifier: "sportSettings.targetSpeed"
                    ) { moved in
                        guard SportSettings.acceptsTargetSpeed(moved) else { return }
                        store.update(sport) { $0.targetSpeed = moved }
                    }
                }
            }
        } header: {
            Text("Targets")
        } footer: {
            #if os(watchOS)
                Text(
                    "Taps your wrist when stroke rate or speed stays outside the range for 5 s, and softly when it comes back. Quiet while paused."
                )
            #else
                Text(
                    "Shows low or high on the live metric, and taps when stroke rate or speed stays outside the range for 5 s, softly when it comes back. Quiet while paused."
                )
            #endif
        }
    }

    /// One bound of a range, picked from `TargetRange.pickerOptions`. Its selection is the
    /// stored value itself; a pick that would not leave a valid range (`moving`) is ignored,
    /// so a picker change is never saved as a deletion.
    private func boundPicker(
        _ bound: TargetRange.Bound, range: TargetRange, grid: [Double], toStored: (Double) -> Double,
        fromStored: (Double) -> Double, label: (Double) -> String, identifier: String,
        save: @escaping @MainActor @Sendable (TargetRange) -> Void
    ) -> some View {
        let current = bound == .lower ? range.lower : range.upper
        let options = range.pickerOptions(
            for: bound, grid: grid, toStored: toStored, fromStored: fromStored, label: label)
        return Picker(
            bound == .lower ? "Low" : "High",
            selection: Binding(
                get: { current },
                set: { value in
                    guard value != current, let moved = range.moving(bound, to: value) else { return }
                    save(moved)
                })
        ) {
            ForEach(options, id: \.stored) { option in
                Text(option.label).tag(option.stored)
            }
        }
        .accessibilityIdentifier(identifier + (bound == .lower ? "Low" : "High"))
    }
}

#if os(iOS)
    /// Burn rates for the motorboat fuel estimate, entered in the chosen unit per hour and
    /// stored in litres per hour.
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
                    "Your engine's burn per hour at cruising speed, and while idling or manoeuvring (0 if you shut it down). Fuel is shown as an estimate, never a measurement."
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
        "\(unit.display(distance).text) · \(day(date, now: now))"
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

/// A short banner for a distance alert, shown over the live session.
struct DistanceAlertBanner: View {
    let text: String

    var body: some View {
        // Solid, not glass: it must stay readable over numbers, in sunlight and in water lock.
        Label(text, systemImage: "flag.checkered")
            .font(.headline.monospacedDigit())
            .foregroundStyle(Theme.pearl)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(Theme.petrol, in: .capsule)
            .overlay(Capsule().strokeBorder(Theme.brightPetrol, lineWidth: 1.5))
            .shadow(color: .black.opacity(0.4), radius: 6, y: 2)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("distanceAlert.banner")
    }
}

extension ActionButtonAction {
    var title: String {
        switch self {
        case .lap: "Lap"
        case .mark: "Mark"
        case .manOverboard: "Man overboard"
        }
    }
}
