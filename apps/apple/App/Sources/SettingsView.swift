import SwiftUI
import WaterKit

/// One row per sport, each opening that sport's settings (the same form as on the watch),
/// then app-wide items.
struct SettingsView: View {
    #if MADEGOOD_VOYAGES
        @Environment(PrivateVoyageSync.self) private var voyageSync: PrivateVoyageSync?
    #endif
    @State private var store = SettingsStore.shared
    @State private var weather = LocalWeather.shared
    @AppStorage(UserSettings.Key.startHeader) private var startHeader: StartHeaderStyle = .horizon
    @AppStorage(UserSettings.Key.appearance) private var appearance: Appearance = .system
    /// Absent until the user changes it: then the button shows for the boat sports only.
    @AppStorage(UserSettings.Key.showManOverboardButton) private var manOverboardChoice: Bool?
    @AppStorage(UserSettings.Key.logbookQuestions) private var logbookQuestions = false
    @AppStorage(UserSettings.Key.sessionDebrief) private var debriefEnabled = false
    @State private var exportingAll = false
    /// Progress of preparing Export All Recordings, 0 to 1.
    @State private var exportAllProgress = 0.0
    @State private var exportedAll: SessionDetailView.ShareFile?
    @State private var exportMessage: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(Sport.allCases, id: \.self) { sport in
                        NavigationLink(value: sport) {
                            SportRow(sport: sport, settings: store[sport])
                        }
                        .accessibilityIdentifier("settings.sport.\(sport.rawValue)")
                    }
                    if store.startOrder != nil {
                        Button("Order Start Screen by Recent Use", systemImage: "clock.arrow.circlepath") {
                            store.useRecentStartOrder()
                        }
                        .accessibilityIdentifier("settings.recentOrder")
                    }
                } header: {
                    Text("Sports")
                } footer: {
                    Text(
                        "Units, first screen, countdown, alerts and cues, and Health for each sport. Changes reach your watch. "
                            + "Touch and hold a sport on the start screen to drag it into your own order.")
                }

                Section {
                    NavigationLink("Heart Rate Zones") {
                        HeartRateZoneSettingsView()
                    }
                } footer: {
                    Text("Maximum heart rate and zone thresholds apply to every sport and sync to your watch.")
                }

                Section {
                    Toggle(
                        "Local Conditions",
                        isOn: Binding(get: { weather.isEnabled }, set: { weather.setEnabled($0) })
                    )
                    .accessibilityIdentifier("settings.localWeather")
                } header: {
                    Text("Weather")
                } footer: {
                    Text(
                        "Wind and weather where you are, rated for your sports, on the start screen. Your position "
                            + "is rounded to about 11 km and sent to Apple Weather. A guide only, not a marine forecast."
                    )
                }

                // Only where the on-device model can run: no setting to explain away otherwise.
                if LogbookQuestions.showsSetting(LogbookModels.shared.availability) {
                    Section {
                        Toggle("Ask Your Logbook", isOn: $logbookQuestions)
                            .accessibilityIdentifier("settings.logbookQuestions")
                    } header: {
                        Text("On-Device AI")
                    } footer: {
                        Text(
                            "Ask History questions in your own words, such as “How far did I paddle this month?” "
                                + "Apple’s on-device model reads only the question, and this iPhone works out the "
                                + "answer from your sessions. Nothing is sent anywhere.")
                    }
                }

                if SessionDebriefGate.showsSetting(DebriefModels.shared.availability) {
                    Section {
                        Toggle("Session Debrief", isOn: $debriefEnabled)
                            .accessibilityIdentifier("settings.sessionDebrief")
                    } header: {
                        // Under Ask Your Logbook's "On-Device AI" header when that shows.
                        if !LogbookQuestions.showsSetting(LogbookModels.shared.availability) {
                            Text("On-Device AI")
                        }
                    } footer: {
                        Text(
                            "A few sentences about each session. Apple’s on-device model picks what to point out, on this iPhone; MadeGood writes the sentences. "
                                + "It reads the session’s computed numbers: times, distances, speeds, laps, planing and "
                                + "strokes. It never reads your route, positions, dates, notes or heart "
                                + "rate, and nothing is sent anywhere."
                        )
                        .accessibilityIdentifier("settings.sessionDebriefFooter")
                    }
                }

                Section {
                    Picker("Appearance", selection: $appearance) {
                        ForEach(Appearance.allCases) { option in
                            Text(option.title).tag(option)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.large)
                    .accessibilityIdentifier("settings.appearance")
                    // The control is its own pill; no list card around it.
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                    StartHeaderPicker(style: $startHeader)
                        .pickerStyle(.menu)
                        .accessibilityIdentifier("settings.startHeader")
                } header: {
                    Text("Appearance")
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("System follows your iPhone. The watch app is always dark.")
                        Text(startHeader.detail)
                        if startHeader != .lastOuting && !weather.isEnabled {
                            Text("Turn on Local Conditions under Weather to see this header.")
                        }
                        Text("You can also press and hold the MadeGood title on Record to switch headers.")
                    }
                }

                Section {
                    // On until changed, for sailing and motorboating (the footer says so);
                    // any change applies to every sport from then on.
                    Toggle(
                        "Show Man Overboard (MOB) Button",
                        isOn: Binding(get: { manOverboardChoice ?? true }, set: { manOverboardChoice = $0 })
                    )
                    .accessibilityIdentifier("settings.showManOverboardButton")
                } header: {
                    Text("Safety")
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        if manOverboardChoice == nil {
                            Text("Shown for sailing and motorboating until you change it.")
                        }
                        Text("Touch and hold to mark. On Apple Watch, MOB is always on the controls page.")
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("settings.manOverboardFooter")
                }

                SessionSyncSection()

                Section {
                    Button {
                        exportAll()
                    } label: {
                        if exportingAll {
                            HStack {
                                Label("Preparing Export…", systemImage: "square.and.arrow.up.on.square")
                                Spacer()
                                ProgressView(value: exportAllProgress).frame(width: 60)
                            }
                        } else {
                            Label("Export All Recordings", systemImage: "square.and.arrow.up.on.square")
                        }
                    }
                    .disabled(exportingAll)
                    .accessibilityIdentifier("settings.exportAll")
                    if let exportMessage {
                        Text(exportMessage).foregroundStyle(.secondary)
                            .accessibilityIdentifier("settings.exportAllMessage")
                    }
                } header: {
                    Text("Your Data")
                } footer: {
                    Text(
                        "A ZIP file of every recording on this iPhone, each as Share Raw Recording sends it: the raw sensor files in the current format. Exports contain precise locations and times. To download what is in your MadeGood account, use Settings on the website."
                    )
                }

                #if MADEGOOD_VOYAGES
                    if voyageSync != nil {
                        PrivateVoyageAccountSection()
                    }
                #endif

                Section("About") {
                    LabeledContent("Version", value: AppInfo.version)
                    Link(destination: URL(string: "https://github.com/esaueng/madegood")!) {
                        Label("Source code", systemImage: "chevron.left.forwardslash.chevron.right")
                    }
                    if let privacy = AppInfo.privacyPolicyURL {
                        Link(destination: privacy) {
                            Label("Privacy Policy", systemImage: "hand.raised")
                        }
                        .accessibilityIdentifier("settings.privacyPolicy")
                    }
                    Label("Routes and charts are not for navigation.", systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.canvas)
            .navigationTitle("Settings")
            .sheet(item: $exportedAll) { file in
                ShareSheet(url: file.url) { ExportFiles.discard(file.url) }
            }
            .navigationDestination(for: Sport.self) { sport in
                SportSettingsForm(sport: sport)
            }
        }
    }
}

extension SettingsView {
    private func exportAll() {
        exportingAll = true
        exportAllProgress = 0
        exportMessage = nil
        Task {
            defer { exportingAll = false }
            do {
                let made = try await ZipExport.zipAllRecordings(root: RecordingStore.root) { fraction in
                    Task { @MainActor in exportAllProgress = fraction }
                }
                if let made {
                    if made.skipped > 0 {
                        exportMessage =
                            made.skipped == 1
                            ? "1 folder isn’t a readable recording and was left out."
                            : "\(made.skipped) folders aren’t readable recordings and were left out."
                    }
                    exportedAll = SessionDetailView.ShareFile(url: made.zip)
                } else {
                    exportMessage = "There are no recordings on this iPhone yet."
                }
            } catch {
                exportMessage =
                    error is CancellationError
                    ? nil : "Couldn’t export your recordings. Check that there is free storage, then try again."
            }
        }
    }
}

private struct SportRow: View {
    let sport: Sport
    let settings: SportSettings

    var body: some View {
        HStack(spacing: 12) {
            SportBadge(sport: sport, diameter: 36, dimmed: settings.isHidden)
            VStack(alignment: .leading, spacing: 2) {
                Text(sport.displayName)
                    .foregroundStyle(settings.isHidden ? .secondary : .primary)
                Text(summary)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .accessibilityElement(children: .combine)
    }

    /// "kn · nm · 5 min countdown · cues", "km/h · km · alert 1 km · cues · targets", "Hidden".
    private var summary: String {
        if settings.isHidden { return "Hidden" }
        var parts = [
            settings.resolvedSpeedUnit(for: sport).symbol, settings.resolvedDistanceUnit(for: sport).symbol,
        ]
        if settings.countdownMinutes > 0 { parts.append("\(settings.countdownMinutes) min countdown") }
        if let alert = settings.distanceAlert {
            parts.append("alert \(ShortNumber.text(alert)) \(settings.resolvedDistanceUnit(for: sport).symbol)")
        }
        if settings.hasActiveSpokenCues { parts.append("cues") }
        if sport == .windsurfing, settings.spokenCues.runCallouts { parts.append("callouts") }
        if sport.isPaddling, settings.targetStrokeRate != nil || settings.targetSpeed != nil {
            parts.append("targets")
        }
        return parts.joined(separator: " · ")
    }
}
