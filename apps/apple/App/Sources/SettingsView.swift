import SwiftUI
import WaterKit

/// Customize Record, adjust individual sports, and manage safety, sync and data.
struct SettingsView: View {
    let library: SessionLibrary
    #if MADEGOOD_VOYAGES
        @Environment(PrivateVoyageSync.self) private var voyageSync: PrivateVoyageSync?
    #endif
    @Environment(SessionSync.self) private var sessionSync: SessionSync?
    @State private var store = SettingsStore.shared
    @State private var weather = LocalWeather.shared
    @AppStorage(UserSettings.Key.startHeader) private var startHeader: StartHeaderStyle = .horizon
    @AppStorage(UserSettings.Key.appearance) private var appearance: Appearance = .system
    /// Absent until the user picks a choice: the button then shows for the boat sports only.
    @State private var showingSafetyChoices = false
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
            ThemedList {
                appearanceSection
                sportsSection
                Section {
                    NavigationLink {
                        HeartRateZoneSettingsView()
                    } label: {
                        Label("Heart Rate Zones", systemImage: "heart")
                    }
                    manOverboardChoices
                } header: {
                    Text("Health & Safety")
                } footer: {
                    Text("Hold the button to mark a position. Always available in Watch controls.")
                        .foregroundStyle(Theme.caption)
                        .accessibilityIdentifier("settings.manOverboardFooter")
                }

                // Only where the on-device model can run: no setting to explain away otherwise.
                if LogbookQuestions.showsSetting(LogbookModels.shared.availability) {
                    Section {
                        Toggle(isOn: $logbookQuestions) { Label("Ask Your Logbook", systemImage: "text.bubble") }
                            .accessibilityIdentifier("settings.logbookQuestions")
                    } header: {
                        Text("On-Device AI")
                    } footer: {
                        Text("Ask about your sessions. Only your question goes to the on-device model. Nothing leaves this iPhone.")
                    }
                }

                if SessionDebriefGate.showsSetting(DebriefModels.shared.availability) {
                    Section {
                        Toggle(isOn: $debriefEnabled) { Label("Session Debrief", systemImage: "text.alignleft") }
                            .accessibilityIdentifier("settings.sessionDebrief")
                    } header: {
                        // Under Ask Your Logbook's "On-Device AI" header when that shows.
                        if !LogbookQuestions.showsSetting(LogbookModels.shared.availability) {
                            Text("On-Device AI")
                        }
                    } footer: {
                        Text("Only session stats are used. No routes, positions, dates, notes or heart rate. Nothing leaves this iPhone.")
                            .accessibilityIdentifier("settings.sessionDebriefFooter")
                    }
                }

                SessionSyncSection()

                Section {
                    if sessionSync == nil {
                        // Local-only builds: one row instead of an Account card.
                        LabeledContent {
                            Text("On this iPhone")
                        } label: {
                            Label("Storage", systemImage: "iphone")
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityHint("This version doesn’t sync to an account.")
                        .accessibilityIdentifier("sessionSync.unavailable")
                    }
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
                        Text(exportMessage).foregroundStyle(Theme.caption)
                            .accessibilityIdentifier("settings.exportAllMessage")
                    }
                } header: {
                    Text("Your Data")
                } footer: {
                    Text("ZIP includes precise locations and times. Export account data on the website.")
                        .foregroundStyle(Theme.caption)
                }

                #if MADEGOOD_VOYAGES
                    if voyageSync != nil {
                        PrivateVoyageAccountSection()
                    }
                #endif

                Section("About") {
                    LabeledContent {
                        Text(AppInfo.version)
                    } label: {
                        Label("Version", systemImage: "info.circle")
                    }
                    Link(destination: URL(string: "https://github.com/esaueng/madegood")!) {
                        Label("Source Code", systemImage: "curlybraces")
                    }
                    if let privacy = AppInfo.privacyPolicyURL {
                        Link(destination: privacy) {
                            Label("Privacy Policy", systemImage: "hand.raised")
                        }
                        .accessibilityIdentifier("settings.privacyPolicy")
                    }
                    Label("Routes and charts are not for navigation.", systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(Theme.caption)
                }
            }
            .headerProminence(.increased)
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
    private var previewSports: [Sport] {
        store.startList(extraUse: library.latestBySport.mapValues { $0.startedAt.timeIntervalSince1970 })
    }

    private var appearanceSection: some View {
        Section {
            VStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Appearance").font(.title3.bold()).accessibilityAddTraits(.isHeader)
                        Spacer()
                        HStack(spacing: 4) {
                            Image(systemName: "applewatch")
                            Text("Watch stays dark")
                        }
                        .font(.caption).foregroundStyle(Theme.caption)
                    }
                    .padding(.horizontal, 20)
                    Picker("Appearance", selection: $appearance) {
                        ForEach(Appearance.allCases) { option in
                            Text(option.title).tag(option)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.large)
                    .accessibilityHint("System follows your iPhone. Apple Watch stays dark.")
                    .accessibilityIdentifier("settings.appearance")
                }

                NavigationLink {
                    StartHeaderPicker(sports: previewSports, outing: SessionLibrary.lastOuting(in: library.items))
                } label: {
                    HStack(spacing: 12) {
                        StartHeaderThumbnail(option: startHeader, sports: previewSports,
                            outing: SessionLibrary.lastOuting(in: library.items), warning: false)
                            .frame(width: startHeader == .minimal ? 84 : 68)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Start screen").font(.headline)
                            Text(StartHeaderStyle.settingsSummary(startHeader, weatherOn: weather.isEnabled))
                                .font(.subheadline).foregroundStyle(Theme.caption)
                        }
                        Spacer()
                        Image(systemName: "chevron.right").font(.footnote.bold()).foregroundStyle(Theme.caption)
                    }
                    .padding(14)
                    .background(Theme.card, in: .rect(cornerRadius: 18))
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .navigationLinkIndicatorVisibility(.hidden)
                .accessibilityHint("Preview and choose a layout, or change Local Conditions.")
                .accessibilityIdentifier("settings.startScreen")
            }
            .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 0, trailing: 0))
            .listRowBackground(Color.clear)
        }
    }

    /// Three explicit choices over the stored `Bool?`: absent is the boat sports, true is
    /// every sport, false is off (`UserSettings.showsManOverboardButton`).
    @ViewBuilder private var manOverboardChoices: some View {
        Button {
            withAnimation { showingSafetyChoices.toggle() }
        } label: {
            HStack {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Man Overboard Button").foregroundStyle(.primary)
                        if !showingSafetyChoices {
                            Text(ManOverboardChoice(manOverboardChoice).title)
                                .font(.subheadline).foregroundStyle(Theme.caption)
                        }
                    }
                } icon: { Image(systemName: "lifepreserver") }
                Spacer()
                Image(systemName: showingSafetyChoices ? "chevron.up" : "chevron.down")
                    .font(.footnote.bold()).foregroundStyle(.secondary)
            }
            .frame(minHeight: 44)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Man Overboard Button")
        .accessibilityValue(ManOverboardChoice(manOverboardChoice).title)
        .accessibilityHint(showingSafetyChoices ? "Hide choices" : "Show choices")
        .accessibilityIdentifier("settings.showManOverboardButton")
        ForEach(showingSafetyChoices ? ManOverboardChoice.allCases : []) { choice in
            let selected = ManOverboardChoice(manOverboardChoice) == choice
            Button {
                manOverboardChoice = choice.stored
            } label: {
                HStack {
                    Text(choice.title).foregroundStyle(Color.primary)
                    Spacer()
                    if selected {
                        Image(systemName: "checkmark").font(.body.weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                    }
                }
                .padding(.leading, 44)
                .frame(minHeight: 44)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .listRowInsets(EdgeInsets(top: 2, leading: 16, bottom: 2, trailing: 16))
            .accessibilityLabel(choice.title)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("settings.manOverboard." + choice.rawValue)
        }
    }

    private var sportsSection: some View {
        Section {
            ForEach(Sport.allCases, id: \.self) { sport in
                NavigationLink(value: sport) {
                    SportRow(sport: sport, settings: store[sport])
                }
                .accessibilityIdentifier("settings.sport." + sport.rawValue)
            }
            if store.startOrder != nil {
                Button("Order by Recent Use", systemImage: "clock.arrow.circlepath") {
                    store.useRecentStartOrder()
                }
                .accessibilityIdentifier("settings.recentOrder")
            }
        } header: {
            HStack {
                Text("Sports")
                Spacer()
                Label("Syncs to Watch", systemImage: "applewatch").font(.caption)
                    .foregroundStyle(Theme.caption)
            }
        } footer: {
            Text("Hold and drag a sport on Record to reorder it.")
                .foregroundStyle(Theme.caption)
        }
    }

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

/// The iPhone man-overboard setting as the user sees it; `stored` keeps the original
/// `Bool?` so the default (absent) still means the boat sports.
enum ManOverboardChoice: String, CaseIterable, Identifiable {
    case boatSports, allSports, off

    var id: Self { self }

    init(_ stored: Bool?) {
        switch stored {
        case nil: self = .boatSports
        case true?: self = .allSports
        case false?: self = .off
        }
    }

    var stored: Bool? {
        switch self {
        case .boatSports: nil
        case .allSports: true
        case .off: false
        }
    }

    var title: String {
        switch self {
        case .boatSports: "Sailing & Motorboating"
        case .allSports: "All Sports"
        case .off: "Off"
        }
    }
}

private struct SportRow: View {
    let sport: Sport
    let settings: SportSettings

    var body: some View {
        HStack(spacing: 10) {
            SportBadge(sport: sport, diameter: 28, dimmed: settings.isHidden)
            ViewThatFits(in: .horizontal) {
                HStack {
                    Text(sport.displayName).fixedSize()
                    Spacer(minLength: 6)
                    Text(summary).font(.subheadline).foregroundStyle(Theme.caption).fixedSize()
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(sport.displayName)
                    Text(summary).font(.footnote).foregroundStyle(Theme.caption)
                }
            }
        }
        .foregroundStyle(settings.isHidden ? .secondary : .primary)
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
