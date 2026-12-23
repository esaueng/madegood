import MapKit
import SwiftUI
import WaterKit

/// The iPhone app tabs (docs/PLAN.md §6).
struct ContentView: View {
    @State private var controller = SessionController.shared
    @State private var library = SessionLibrary()
    #if MADEGOOD_VOYAGES
        @State private var voyageRecorder = VoyageRecorder.shared
    #endif
    @State private var tab = AppTab.record
    @State private var anchorWatch = AnchorWatch.shared
    @State private var showingAnchorAlarm = false
    @State private var navigator = SessionNavigator.shared
    /// The folder of the session just saved on this phone, until Record opens it.
    @State private var savedSession: URL?

    #if MADEGOOD_VOYAGES
        /// `-releaseTabs` hides the Voyages tab for the App Store screenshots
        /// (scripts/app-store-screenshots), whose listing doesn't describe Voyages yet
        /// (docs/app-store.md, item 12).
        static let releaseTabs = ProcessInfo.processInfo.arguments.contains("-releaseTabs")
    #endif

    enum AppTab: Hashable {
        case record, history, settings
        #if MADEGOOD_VOYAGES
            case voyages
        #endif
    }

    var body: some View {
        VStack(spacing: 0) {
            #if DEBUG
                // Keep simulator startup outside the mirrored alert's 30-second lifetime.
                if DemoFeed.isEnabled, ProcessInfo.processInfo.arguments.contains("-demoTriggerWatchTurnaround"),
                    WatchWorkoutMirror.shared.lastConfirmed == nil
                {
                    Button("Simulate Watch turnaround") { WatchWorkoutMirror.shared.seedDemoIfRequested() }
                        .accessibilityIdentifier("demo.watchTurnaround")
                }
            #endif
            if anchorWatch.watch != nil || anchorWatch.hasSoundingAlarm, !anchorWatch.isViewing {
                Button {
                    showingAnchorAlarm = true
                } label: {
                    Label(anchorStatus, systemImage: anchorWatch.showsDragging ? "exclamationmark.triangle.fill" : "scope")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(anchorWatch.showsDragging ? Color.red : Color.accentColor)
                .background(.regularMaterial)
                .accessibilityIdentifier("anchor.banner")
            }
            tabs
        }
        .sheet(isPresented: $showingAnchorAlarm) {
            NavigationStack {
                AnchorAlarmView()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showingAnchorAlarm = false }
                        }
                    }
            }
        }
        .onAppear {
            controller.onFinish = { _, _, folder in
                library.reload()
                savedSession = folder
            }
            library.reload()
        }
        .onReceive(NotificationCenter.default.publisher(for: RecordingTransfer.didReceiveFile)) { _ in
            library.reload()
        }
        .onReceive(NotificationCenter.default.publisher(for: SessionController.didReleaseRecording)) { _ in
            library.reload()
        }
        // Sessions added, edited or deleted on the person's other devices.
        .onReceive(NotificationCenter.default.publisher(for: SyncModel.didApplyChanges)) { _ in
            library.reload()
        }
        // A session opened from Spotlight, Siri or Shortcuts shows in History.
        .onChange(of: navigator.request, initial: true) { _, request in
            if request != nil { tab = .history }
        }
        // Records follow every added, deleted, restored or re-analyzed session, once
        // History has analyzed them all.
        .onChange(of: PersonalRecordsSync.Input(library), initial: true) { _, input in PersonalRecordsSync.update(input) }
        #if DEBUG
            .onChange(of: controller.recorder.isRecording) { _, isRecording in
                if isRecording { WatchWorkoutMirror.shared.seedDemoIfRequested() }
            }
            // A watch session from launch, with no phone recording (so no recent position).
            .onAppear {
                let arguments = ProcessInfo.processInfo.arguments
                if arguments.contains("-demoWatchMOBAfterPress")
                    || (arguments.contains("-demoWatchTurnaround") && !arguments.contains("-demoTriggerWatchTurnaround"))
                {
                    WatchWorkoutMirror.shared.seedDemoIfRequested()
                }
            }
            // `-demoWatchMirrorAfter <seconds>`: the watch session starts later, so a test can
            // have a session open on Record when it arrives.
            .task {
                let delay = UserDefaults.standard.double(forKey: "demoWatchMirrorAfter")
                guard delay > 0 else { return }
                try? await Task.sleep(for: .seconds(delay))
                WatchWorkoutMirror.shared.seedDemoIfRequested()
            }
        #endif
    }

    private var tabs: some View {
        TabView(selection: $tab) {
            Tab("Record", systemImage: "record.circle", value: AppTab.record) {
                RecordView(
                    controller: controller, library: library, savedSession: $savedSession,
                    showHistory: { tab = .history })
            }
            #if MADEGOOD_VOYAGES
                if !Self.releaseTabs {
                    Tab("Voyages", systemImage: "sailboat", value: AppTab.voyages) {
                        VoyagesView(recorder: voyageRecorder)
                    }
                }
            #endif
            Tab("History", systemImage: "list.bullet", value: AppTab.history) {
                HistoryView(library: library)
            }
            Tab("Settings", systemImage: "gearshape", value: AppTab.settings) {
                SettingsView(library: library)
            }
        }
    }

    private var anchorStatus: String {
        if anchorWatch.showsDragging { return "Anchor dragging" }
        if anchorWatch.hasSoundingAlarm { return "Anchor alarm sounding" }
        if anchorWatch.gpsAlarmNeedsAttention { return "GPS backup alarm isn’t set" }
        if anchorWatch.locationBlocked || anchorWatch.alarmPermissionDenied {
            return "Anchor alarm limited"
        }
        return "Anchor alarm armed"
    }
}

// MARK: - Record

private struct RecordView: View {
    let controller: SessionController
    let library: SessionLibrary
    @Binding var savedSession: URL?
    let showHistory: () -> Void
    /// Sessions opened from Recent, or the one just saved.
    @State private var path: [SessionLibrary.Item] = []
    /// The stored choice; absent until the user changes it (`UserSettings.showsManOverboardButton`).
    @AppStorage(UserSettings.Key.showManOverboardButton) private var manOverboardChoice: Bool?
    private var showManOverboardButton: Bool {
        UserSettings.showsManOverboardButton(choice: manOverboardChoice, sport: nil)
    }
    @State private var manOverboard = ManOverboard.shared
    @State private var showingManOverboard = false

    /// With no session or countdown, an active mark fills the tab instead of a sheet; also
    /// while the app finds out whether a session goes on after a crash.
    private var showsManOverboardInline: Bool {
        controller.countdown == nil && (controller.recorder.state == .idle || controller.isRecovering)
            && controller.watchWorkout == nil && manOverboard.isActive
    }

    var body: some View {
        let showManOverboard = { showingManOverboard = true }
        NavigationStack(path: $path) {
            if let countdown = controller.countdown {
                PhoneCountdownView(controller: controller, countdown: countdown, showManOverboard: showManOverboard)
            } else {
                switch controller.recorder.state {
                case .idle:
                    if let workout = controller.watchWorkout {
                        LiveView(watchWorkout: workout, library: library, showManOverboard: showManOverboard)
                            .id(workout.sessionID)
                    } else if manOverboard.isActive {
                        // An active mark outlives the session (and relaunches) until cleared,
                        // as on the watch.
                        ManOverboardScreen(manOverboard: manOverboard, sport: controller.sport ?? .sailing)
                            .safeAreaInset(edge: .bottom, spacing: 0) {
                                NavigationLink {
                                    StartView(
                                        controller: controller, library: library, showHistory: showHistory,
                                        showManOverboard: showManOverboard)
                                } label: {
                                    Label("New session", systemImage: "record.circle")
                                        .frame(maxWidth: .infinity, minHeight: 44)
                                }
                                .buttonStyle(.bordered)
                                .buttonBorderShape(.capsule)
                                .padding()
                                .background(.background)
                                .accessibilityIdentifier("mob.newSession")
                            }
                            .navigationTitle("Man Overboard")
                            .navigationBarTitleDisplayMode(.inline)
                    } else if WatchWorkoutMirror.shared.isAttached {
                        VStack(spacing: 16) {
                            WatchWorkoutStatus(snapshot: nil, connected: true)
                            if showManOverboardButton {
                                PhoneManOverboardControl(show: showManOverboard)
                            }
                        }
                        .padding()
                        .navigationTitle("On Watch")
                    } else {
                        StartView(
                            controller: controller, library: library, showHistory: showHistory,
                            showManOverboard: showManOverboard)
                    }
                case .starting where controller.isRecovering:
                    if manOverboard.isActive {
                        ManOverboardScreen(manOverboard: manOverboard, sport: controller.sport ?? .sailing)
                            .navigationTitle("Man Overboard")
                            .navigationBarTitleDisplayMode(.inline)
                    } else {
                        RecoveringSessionView(controller: controller)
                            .safeAreaInset(edge: .bottom, spacing: 0) {
                                if showManOverboardButton {
                                    PhoneManOverboardControl(show: showManOverboard).padding()
                                }
                            }
                    }
                case .starting, .stopping:
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .recording(_, let startedAt, let sport):
                    LiveView(
                        recorder: controller.recorder, startedAt: startedAt, sport: sport, library: library,
                        showManOverboard: showManOverboard)
                }
            }
        }
        // The start screen pushed from an inline mark gives way to the countdown or recording.
        .id(showsManOverboardInline)
        // The stack starts over with it, so a session open on top never hides the mark.
        .onChange(of: showsManOverboardInline) { path = [] }
        // Likewise for a countdown, recording or watch session that starts while a session
        // is open (from Shortcuts or the watch): it takes the tab.
        .onChange(of: controller.isBusy) { _, busy in
            if busy { path = [] }
        }
        // Save opens the new session: its map and stats, as the watch shows a summary.
        .onChange(of: savedSession) { _, folder in
            guard let folder else { return }
            savedSession = nil
            openSaved(folder)
        }
        .sheet(isPresented: $showingManOverboard) {
            NavigationStack {
                ManOverboardScreen(
                    manOverboard: manOverboard,
                    sport: controller.countdown?.sport ?? controller.watchWorkout?.sport ?? controller.sport ?? .sailing,
                    points: controller.recorder.isRecording ? controller.recorder.trackPoints : []
                )
                .navigationTitle("Man Overboard")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { showingManOverboard = false }
                            .accessibilityIdentifier("mob.done")
                    }
                }
            }
        }
        // A new mark or press, from any MOB control or from the watch, shows the way
        // back at once; clearing it closes the sheet.
        .onChange(of: manOverboard.mark?.identity) { old, new in
            if let new, new != old, !showsManOverboardInline { showingManOverboard = true }
        }
        .onChange(of: manOverboard.awaitingFixSince) { _, pressed in
            if pressed != nil, !showsManOverboardInline { showingManOverboard = true }
        }
        .onChange(of: manOverboard.isActive) { _, active in
            if !active { showingManOverboard = false }
        }
        .onChange(of: showsManOverboardInline) { _, inline in
            if inline { showingManOverboard = false }
        }
        // With no local recording feeding positions (a countdown, a mirrored watch
        // session, or none), guidance uses ManOverboard's own location updates.
        .onChange(of: manOverboard.isActive && !controller.recorder.isRecording, initial: true) { _, needed in
            manOverboard.setOwnUpdates(needed, owner: "record")
        }
    }
}

/// After the app stopped mid-session, while HealthKit is asked for its workout and the
/// recording is read back (`SessionController.recoverSession`): normally a moment, but
/// HealthKit can take half a minute to answer or fail to.
private struct RecoveringSessionView: View {
    let controller: SessionController
    @State private var isSlow = false

    var body: some View {
        VStack(spacing: 16) {
            ProgressView()
            Text("Resuming your session…")
                .font(.headline)
                .accessibilityIdentifier("recovery.status")
            if isSlow, controller.isWaitingForWorkout {
                Text("If it can’t go on, what was recorded so far stays in History.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button("Don’t Resume") { controller.stopWaitingForWorkout() }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .controlSize(.large)
                    .accessibilityIdentifier("recovery.stop")
            }
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { isSlow = true }
        }
    }
}

extension RecordView {
    /// Opens the session saved at `folder` over the start screen, unless something more
    /// urgent has the tab: a man-overboard mark, a countdown, a new recording, or a watch
    /// session the phone is following.
    fileprivate func openSaved(_ folder: URL) {
        guard controller.countdown == nil, controller.recorder.state == .idle, controller.watchWorkout == nil,
            !WatchWorkoutMirror.shared.isAttached, !manOverboard.isActive
        else { return }
        let path = folder.resolvingSymlinksInPath().path
        guard let item = library.items.first(where: { $0.entry.folder.resolvingSymlinksInPath().path == path })
        else { return }
        self.path = [item]
    }
}

extension SessionLibrary {
    /// The newest session of each sport in the history (recorded here or on the watch).
    var latestBySport: [Sport: SessionLibrary.Summary] {
        items.compactMap(\.summary).reduce(into: [:]) { result, summary in
            if (result[summary.sport]?.startedAt ?? .distantPast) < summary.startedAt {
                result[summary.sport] = summary
            }
        }
    }
}

/// Sport cards like the watch's: tap one to start (through its countdown), or its gear
/// for that sport's settings. Most recently used first until the user drags them into
/// their own order. Local conditions sit above them once turned on.
private struct StartView: View {
    let controller: SessionController
    let library: SessionLibrary
    let showHistory: () -> Void
    let showManOverboard: () -> Void
    /// The stored choice; absent until the user changes it (`UserSettings.showsManOverboardButton`).
    @AppStorage(UserSettings.Key.showManOverboardButton) private var manOverboardChoice: Bool?
    private var showManOverboardButton: Bool {
        UserSettings.showsManOverboardButton(choice: manOverboardChoice, sport: nil)
    }
    @State private var manOverboard = ManOverboard.shared
    @State private var store = SettingsStore.shared
    @State private var weather = LocalWeather.shared
    @AppStorage(UserSettings.Key.startHeader) private var header: StartHeaderStyle = .horizon
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var settingsSport: Sport?
    /// The sport just hidden by a swipe, while its Undo toast shows.
    @State private var hiddenSport: Sport?
    @State private var cardFrames: [Sport: CGRect] = [:]
    @State private var lift: SportLift?

    var body: some View {
        ScrollViewReader { proxy in startList(proxy) }
    }

    private func startList(_ proxy: ScrollViewProxy) -> some View {
        let latest = library.latestBySport
        let sports = store.startList(extraUse: latest.mapValues { $0.startedAt.timeIntervalSince1970 })
        return List {
            StartHeader()
                .contentShape(.rect)
                .contextMenu { StartHeaderMenu() }
                .listRowInsets(EdgeInsets(top: 0, leading: 4, bottom: 2, trailing: 0))
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)

            if header == .lastOuting || weather.isEnabled {
                Group {
                    if header == .lastOuting {
                        LastOutingHeader(item: SessionLibrary.lastOuting(in: library.items))
                    } else {
                        WeatherCard(weather: weather, sports: sports, style: header)
                    }
                }
                .transition(.opacity)
                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
            }

            if let lastConfirmed = WatchWorkoutMirror.shared.lastConfirmed {
                WatchWorkoutStatus(snapshot: lastConfirmed, connected: false)
            }

            if showManOverboardButton || manOverboard.isActive {
                Group {
                    if showManOverboardButton {
                        PhoneManOverboardControl(show: showManOverboard)
                    } else {
                        ManOverboardCard(
                            manOverboard: manOverboard, sport: controller.sport ?? .sailing, open: showManOverboard)
                    }
                }
                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
            }

            Section {
                ForEach(lift?.order ?? sports, id: \.self) { sport in
                    sportCard(sport, latest: latest[sport])
                        .disabled(lift?.sport == sport)
                        .opacity(lift?.sport == sport ? 0 : 1)
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                            cardFrames[sport] = $0
                        }
                        .onDisappear { cardFrames[sport] = nil }
                        .gesture(reorderGesture(for: sport, sports: sports))
                        .accessibilityActions {
                            if sport != sports.first {
                                Button("Move up") { move(sport, by: -1, in: sports) }
                            }
                            if sport != sports.last {
                                Button("Move down") { move(sport, by: 1, in: sports) }
                            }
                        }
                        .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            // The last visible sport can't be hidden.
                            if store.canHide(sport) {
                                Button("Hide", systemImage: "eye.slash") { hide(sport) }
                                    .tint(.gray)
                                    .accessibilityIdentifier("sport.hide.\(sport.rawValue)")
                            }
                        }
                }
            }

            if !store[.motorboating].isHidden {
                Section { AnchorAlarmLink() }
                    .listRowBackground(Theme.card)
            }

            // The one-time offer sits under the sports so it never pushes them down.
            if header != .lastOuting && weather.choice == nil {
                WeatherCard(weather: weather, sports: sports, style: header)
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            }

            if let error = controller.recorder.lastError {
                Label {
                    Text(error).foregroundStyle(.primary)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
                    .font(.footnote.weight(.medium))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(.orange.opacity(0.12), in: .rect(cornerRadius: 14, style: .continuous))
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                    .listRowBackground(Color.clear)
            }

            let recent = Array(library.items.prefix(6))
            if !recent.isEmpty {
                Section {
                    // A row of compact cards, as in History, that scrolls sideways.
                    ScrollView(.horizontal) {
                        LazyHStack(spacing: 12) {
                            ForEach(recent) { item in
                                NavigationLink(value: item) { RecentSessionCard(item: item) }
                                    .buttonStyle(.plain)
                                    .accessibilityIdentifier("recent.session")
                            }
                        }
                        .scrollTargetLayout()
                    }
                    .scrollTargetBehavior(.viewAligned)
                    .scrollIndicators(.hidden)
                    .scrollClipDisabled()
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("Recent sessions")
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                } header: {
                    let title = Text("Recent")
                        .font(.title3.weight(.bold))
                        .foregroundStyle(Color.primary)
                    let seeAll = Button("See All", action: showHistory)
                        .font(.subheadline.weight(.semibold))
                        .accessibilityIdentifier("recent.seeAll")
                    // Side by side while both fit; stacked at the largest text sizes, where the
                    // title would otherwise break mid-word.
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .firstTextBaseline) {
                            title.fixedSize()
                            Spacer()
                            seeAll.fixedSize()
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            title
                            seeAll
                        }
                    }
                    .textCase(nil)
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .refreshable {
            if header != .lastOuting && weather.isEnabled { await weather.refresh(force: true) }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.24), value: header)
        .listSectionSpacing(12)
        // The cards and Recent are about one screen tall: when they fit, don't let the
        // list rubber-band; when they don't, it scrolls just the overflow.
        .scrollBounceBehavior(.basedOnSize)
        // The safe area already clears the status bar; drop the grouped list's extra top
        // margin so the header sits just under the bar.
        .contentMargins(.top, 0, for: .scrollContent)
        .scrollDisabled(lift != nil)
        .background { StartBackground() }
        .overlay {
            // A native List reorder preview becomes translucent as soon as it moves.
            // Draw one opaque copy above the rows and leave its place empty below.
            GeometryReader { geometry in
                if let lift {
                    let bounds = geometry.frame(in: .global)
                    let next = lift.scrollTarget(in: bounds, frames: cardFrames)
                    sportCard(lift.sport, latest: latest[lift.sport])
                        .frame(width: lift.frame.width, height: lift.frame.height)
                        .shadow(color: .black.opacity(0.22), radius: 8, y: 4)
                        .scaleEffect(reduceMotion ? 1 : 1.03)
                        .position(x: lift.frame.midX - bounds.minX, y: lift.centerY - bounds.minY)
                        .task(id: next) {
                            guard let next else { return }
                            try? await Task.sleep(for: .milliseconds(300))
                            guard
                                !Task.isCancelled, var current = self.lift,
                                current.scrollTarget(in: bounds, frames: cardFrames) == next
                            else { return }
                            proxy.scrollTo(next)
                            current.move(to: next)
                            self.lift = current
                        }
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .onChange(of: sports) { lift = nil }
        .onDisappear { lift = nil }
        .overlay(alignment: .bottom) {
            if let hidden = hiddenSport {
                HiddenSportToast(sport: hidden) { undoHide(hidden) }
                    .padding(.bottom, 8)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.snappy, value: hiddenSport)
        .task(id: hiddenSport) {
            guard hiddenSport != nil else { return }
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled { hiddenSport = nil }
        }
        // The header row stands in for the title; the title stays for the Back button.
        // No bar, so the header sits just under the status bar; rows soften under the
        // clock and the Dynamic Island as they scroll.
        .navigationTitle(AppInfo.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .navigationBar)
        .scrollEdgeEffectStyle(.soft, for: .top)
        .navigationDestination(for: SessionLibrary.Item.self) { item in
            SessionDetailView(item: item, library: library)
                #if DEBUG
                    .overlay {
                        if DemoFeed.isEnabled, ProcessInfo.processInfo.arguments.contains("-demoWatchOnDetail") {
                            Button("Simulate Watch session") { WatchWorkoutMirror.shared.seedDemoIfRequested() }
                                .buttonStyle(.borderedProminent)
                                .accessibilityIdentifier("demo.startWatch")
                        }
                    }
                #endif
        }
        .sheet(item: $settingsSport) { sport in
            NavigationStack {
                SportSettingsForm(sport: sport)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done", systemImage: "checkmark") { settingsSport = nil }
                                .accessibilityIdentifier("sportSettings.done")
                        }
                    }
            }
        }
    }

    private func sportCard(_ sport: Sport, latest: SessionLibrary.Summary?) -> some View {
        PhoneSportCard(
            sport: sport, detail: detail(for: sport, latest: latest),
            countdownMinutes: store[sport].countdownMinutes,
            start: { controller.begin(sport) }, openSettings: { settingsSport = sport })
    }

    private func move(_ sport: Sport, by offset: Int, in sports: [Sport]) {
        guard let index = sports.firstIndex(of: sport), sports.indices.contains(index + offset) else { return }
        var moved = sports
        moved.swapAt(index, index + offset)
        store.reorderStartList(current: sports, to: moved)
    }

    private func reorderGesture(for sport: Sport, sports: [Sport]) -> SportReorderGesture {
        SportReorderGesture { state, translation in
            switch state {
            case .began:
                guard lift == nil, let frame = cardFrames[sport] else { return }
                lift = SportLift(sport: sport, frame: frame, centerY: frame.midY, order: sports)
            case .changed:
                guard lift?.sport == sport else { return }
                lift?.update(translation: translation, frames: cardFrames)
            case .ended:
                guard let drag = lift, drag.sport == sport else { return }
                if drag.order != sports { store.reorderStartList(current: sports, to: drag.order) }
                lift = nil
            default:
                if lift?.sport == sport { lift = nil }
            }
        }
    }

    /// Hides a sport from this screen (Settings > the sport > Show on start screen).
    private func hide(_ sport: Sport) {
        guard store.canHide(sport) else { return }
        store.update(sport) { $0.isHidden = true }
        hiddenSport = sport
    }

    private func undoHide(_ sport: Sport) {
        store.update(sport) { $0.isHidden = false }
        hiddenSport = nil
    }

    private func detail(for sport: Sport, latest: SessionLibrary.Summary?) -> String? {
        let unit = store[sport].resolvedDistanceUnit(for: sport)
        let local = store.lastSessions[sport]
        switch (latest, local) {
        case (let summary?, let local?) where local.date > summary.startedAt:
            return LastSessionText.text(distance: local.distance, date: local.date, unit: unit)
        case (let summary?, _):
            return LastSessionText.text(distance: summary.metrics.distance, date: summary.startedAt, unit: unit)
        case (nil, let local?):
            return LastSessionText.text(distance: local.distance, date: local.date, unit: unit)
        case (nil, nil):
            return nil
        }
    }
}

/// The logo and wordmark over today's date, in place of a plain large title.
private struct StartHeader: View {
    var body: some View {
        HStack(spacing: 10) {
            Image("logo.wave")
                .resizable()
                .scaledToFit()
                .frame(width: 40, height: 40)
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                // The website's wordmark: SF Pro, bold, set tight.
                Text("MadeGood")
                    .font(.title2.weight(.bold))
                    .tracking(-0.8)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                // Ticks so the date rolls over at midnight while the screen stays open.
                TimelineView(.everyMinute) { context in
                    Text(DemoClock.date(context.date), format: .dateTime.weekday(.wide).month(.wide).day())
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier("start.header")
    }
}

/// A soft wash of the brand teal behind the top of the start screen.
private struct StartBackground: View {
    var body: some View {
        LinearGradient(
            colors: [Color.accentColor.opacity(0.16), Color.accentColor.opacity(0.04), .clear],
            startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.55)
        )
        .background(Theme.canvas)
        .ignoresSafeArea()
    }
}

/// One recognizer owns the touch only after a hold. A quick swipe or tap passes
/// through to the list or button, and a recognized drag cancels the button press.
private struct SportReorderGesture: UIGestureRecognizerRepresentable {
    let update: (UIGestureRecognizer.State, CGFloat) -> Void

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var startY: CGFloat = 0

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool { true }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UILongPressGestureRecognizer {
        let press = UILongPressGestureRecognizer()
        press.delegate = context.coordinator
        press.minimumPressDuration = 0.45
        return press
    }

    func handleUIGestureRecognizerAction(_ press: UILongPressGestureRecognizer, context: Context) {
        let y = press.location(in: nil).y
        if press.state == .began { context.coordinator.startY = y }
        update(press.state, y - context.coordinator.startY)
    }
}

struct SportLift {
    let sport: Sport
    let frame: CGRect
    var centerY: CGFloat
    var order: [Sport]
    private(set) var direction: VerticalEdge? = nil

    // Cross the other row’s center before moving. Comparing nearest centers instead
    // can flip the order back as rows of different heights exchange places.
    mutating func update(translation: CGFloat, frames: [Sport: CGRect]) {
        let previous = centerY
        centerY = frame.midY + translation
        guard let index = order.firstIndex(of: sport) else { return }
        if centerY > previous {
            direction = .bottom
            if let target = order.dropFirst(index + 1).last(where: { (frames[$0]?.midY ?? .infinity) <= centerY }) {
                move(to: target)
            }
        } else if centerY < previous {
            direction = .top
            if let target = order.prefix(index).first(where: { (frames[$0]?.midY ?? -.infinity) >= centerY }) {
                move(to: target)
            }
        }
    }

    mutating func move(to target: Sport) {
        guard target != sport, let from = order.firstIndex(of: sport), let to = order.firstIndex(of: target) else {
            return
        }
        order.remove(at: from)
        order.insert(sport, at: to)
    }

    /// Holding at either edge reveals one more row at a time on short screens.
    func scrollTarget(in bounds: CGRect, frames: [Sport: CGRect]) -> Sport? {
        guard let index = order.firstIndex(of: sport) else { return nil }
        if direction == .top, centerY < bounds.minY + 36, index > 0 {
            let above = order[index - 1]
            if (frames[above]?.minY ?? -.infinity) < bounds.minY { return above }
        }
        if direction == .bottom, centerY > bounds.maxY - 36, index + 1 < order.count {
            let below = order[index + 1]
            if (frames[below]?.maxY ?? .infinity) > bounds.maxY { return below }
        }
        return nil
    }
}

/// One full-width row per sport: icon, name over the countdown or last session, and a settings
/// button. Tapping the rest of the row starts the sport.
private struct PhoneSportCard: View {
    let sport: Sport
    let detail: String?
    let countdownMinutes: Int
    let start: () -> Void
    let openSettings: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        HStack(spacing: 0) {
            Button(action: start) {
                HStack(spacing: 12) {
                    SportBadge(sport: sport, diameter: 44)
                        .overlay(alignment: .bottomTrailing) {
                            Image(systemName: "play.fill")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(Theme.deepSea)
                                .frame(width: 22, height: 22)
                                .background(Theme.coral, in: .circle)
                                .overlay(Circle().stroke(Theme.card, lineWidth: 2))
                                .accessibilityHidden(true)
                        }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(sport.displayName)
                            .font(.headline)
                            .foregroundStyle(.primary)
                            // Wraps rather than truncates at large text sizes.
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                        Group {
                            if countdownMinutes > 0 {
                                HStack(spacing: 4) {
                                    Image(systemName: "timer")
                                    Text("\(countdownMinutes) min countdown")
                                }
                            } else if let detail {
                                Text(detail).monospacedDigit()
                            }
                        }
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .minimumScaleFactor(0.8)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 12)
                .padding(.vertical, 8)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Start " + sport.displayName)
            .accessibilityValue(
                countdownMinutes > 0 ? "\(countdownMinutes) min countdown" : (detail.map { "Last session \($0)" } ?? "")
            )
            .accessibilityIdentifier("sport.\(sport.rawValue)")

            Button(action: openSettings) {
                Image(systemName: "gearshape.fill")
                    .font(.body)
                    .frame(width: 44, height: 44)
                    .contentShape(.circle)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .background(Theme.canvas, in: .circle)
            .padding(.horizontal, 8)
            .accessibilityLabel("\(sport.displayName) settings")
            .accessibilityIdentifier("sportSettings.open.\(sport.rawValue)")
        }
        .background {
            shape.fill(Theme.card)
                .overlay(shape.strokeBorder(Color.accentColor.opacity(0.1), lineWidth: 1))
        }
    }
}

/// "Kayak hidden" with Undo, after a sport is hidden by a swipe.
private struct HiddenSportToast: View {
    let sport: Sport
    let undo: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Text("\(sport.displayName) hidden")
                .font(.subheadline.weight(.semibold))
            Button("Undo", action: undo)
                .font(.subheadline.weight(.bold))
                .accessibilityIdentifier("sport.undoHide")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .glassEffect(.regular, in: .capsule)
        .accessibilityElement(children: .contain)
    }
}

/// The countdown before recording, on iPhone.
private struct PhoneCountdownView: View {
    @State private var confirmingStop = false
    @State private var ringVisible = true
    @Environment(\.dynamicTypeSize) private var typeSize
    let controller: SessionController
    let countdown: SessionController.Countdown
    let showManOverboard: () -> Void
    /// The stored choice; absent until the user changes it (`UserSettings.showsManOverboardButton`).
    @AppStorage(UserSettings.Key.showManOverboardButton) private var manOverboardChoice: Bool?
    private var showManOverboardButton: Bool {
        UserSettings.showsManOverboardButton(choice: manOverboardChoice, sport: countdown.sport)
    }
    @State private var manOverboard = ManOverboard.shared
    @State private var startLine = StartLineController.shared

    private var hasStartLine: Bool { countdown.sport == .sailing }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { _ in
            let now = SessionController.now
            let seconds = countdown.timer.displaySeconds(at: now)
            let fraction =
                countdown.timer.duration > 0 ? countdown.timer.remaining(at: now) / countdown.timer.duration : 0
            let isFinal = seconds <= 10
            ScrollView {
                VStack(spacing: typeSize.isAccessibilitySize ? 10 : (hasStartLine ? 18 : 28)) {
                    if !typeSize.isAccessibilitySize {
                        Label {
                            Text(countdown.sport.displayName)
                        } icon: {
                            SportIcon(sport: countdown.sport, size: 22)
                        }
                        .font(.headline)
                        .foregroundStyle(.secondary)
                        ZStack {
                            // In the time color, as on every screen; coral for the final ten seconds.
                            Circle().stroke(Theme.Metric.time.opacity(0.18), lineWidth: 14)
                            Circle()
                                .trim(from: 0, to: min(1, max(0, fraction)))
                                .stroke(
                                    isFinal ? Theme.startWarning : Theme.Metric.time,
                                    style: StrokeStyle(lineWidth: 14, lineCap: .round)
                                )
                                .rotationEffect(.degrees(-90))
                            Text(Formatting.elapsed(Double(seconds)))
                                .font(.system(size: 76, weight: .bold).monospacedDigit())
                                .foregroundStyle(isFinal ? Theme.startWarning : .primary)
                                .minimumScaleFactor(0.5)
                                .lineLimit(1)
                                .padding(.horizontal, 28)
                                .accessibilityLabel("\(seconds) seconds to start")
                                .accessibilityIdentifier("countdown.time")
                        }
                        // Preserve scroll geometry while the toolbar owns the countdown.
                        .opacity(ringVisible ? 1 : 0)
                        .accessibilityHidden(!ringVisible)
                        .frame(maxWidth: hasStartLine ? 210 : 280, maxHeight: hasStartLine ? 210 : 280)
                        .onScrollVisibilityChange(threshold: 0.6) { ringVisible = $0 }
                        Text("Recording starts at zero")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    // Side by side, or stacked when large text doesn't fit on one line (at
                    // the largest sizes each label broke one letter per line).
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 12) { countdownButtons }
                        VStack(spacing: 10) { countdownButtons }
                    }
                    .font(.headline)
                    .labelStyle(.titleAndIcon)
                    if !showManOverboardButton && manOverboard.isActive {
                        ManOverboardCard(manOverboard: manOverboard, sport: countdown.sport, open: showManOverboard)
                    }
                    if hasStartLine {
                        StartLinePanel(
                            startLine: startLine, remaining: countdown.timer.remaining(at: now),
                            display: UserSettings.display(for: countdown.sport)
                        )
                        .padding(.horizontal)
                        .padding(.vertical, typeSize.isAccessibilitySize ? 10 : 16)
                        .glassEffect(.regular, in: .rect(cornerRadius: 24))
                    }
                }
                .padding(.horizontal)
                .padding(.vertical, typeSize.isAccessibilitySize ? 10 : 16)
                .frame(maxWidth: .infinity)
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                if typeSize.isAccessibilitySize {
                    // A single fixed clock leaves the scroll view for the actions and line readings.
                    HStack(spacing: 24) {
                        ZStack {
                            Circle().stroke(Theme.Metric.time.opacity(0.18), lineWidth: 5)
                            Circle().trim(from: 0, to: min(1, max(0, fraction)))
                                .stroke(isFinal ? Theme.startWarning : Theme.Metric.time,
                                        style: StrokeStyle(lineWidth: 5, lineCap: .round))
                                .rotationEffect(.degrees(-90))
                            SportIcon(sport: countdown.sport, size: 30)
                        }
                        .frame(width: 58, height: 58)
                        .accessibilityHidden(true)
                        Text(Formatting.elapsed(Double(seconds)))
                            .font(.system(size: 80, weight: .bold).monospacedDigit())
                            .foregroundStyle(isFinal ? Theme.startWarning : .primary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.6)
                            .accessibilityLabel("\(countdown.sport.displayName), \(seconds) seconds to start")
                            .accessibilityIdentifier("countdown.time")
                    }
                    .padding(.horizontal)
                    .frame(maxWidth: .infinity)
                    .background(Theme.canvas)
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .defaultScrollAnchor(.center, for: .alignment)
            .background(Theme.canvas)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if showManOverboardButton {
                PhoneManOverboardControl(show: showManOverboard)
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                    .background(Theme.canvas)
                    .overlay(alignment: .top) { Divider() }
            }
        }
        .toolbar(.hidden, for: .tabBar)
        .navigationTitle("Countdown")
        .toolbar(typeSize.isAccessibilitySize ? .hidden : .automatic, for: .navigationBar)
        .toolbarBackground(Theme.canvas, for: .navigationBar)
        .toolbarBackground(ringVisible ? .automatic : .visible, for: .navigationBar)
        .toolbar {
            if !typeSize.isAccessibilitySize && !ringVisible {
                ToolbarItem(placement: .principal) {
                    TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                        let seconds = countdown.timer.displaySeconds(at: SessionController.now)
                        Text(Formatting.elapsed(Double(seconds)))
                            .font(.system(size: 26, weight: .bold).monospacedDigit())
                            .foregroundStyle(seconds <= 10 ? Theme.startWarning : .primary)
                            .accessibilityLabel("\(seconds) seconds to start")
                            .accessibilityIdentifier("countdown.pinnedTime")
                    }
                }
            }
        }
        .alert("Stop timer?", isPresented: $confirmingStop) {
            Button("Keep Counting", role: .cancel) {}
            Button("Stop", role: .destructive) {
                guard controller.countdown?.canStop(requestedID: countdown.id, at: SessionController.now) == true else { return }
                controller.cancelCountdown()
            }
        }
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder private var countdownButtons: some View {
        Button(role: .cancel) {
            confirmingStop = true
        } label: {
            countdownLabel("Stop", systemImage: "xmark")
        }
        .buttonStyle(.glass)
        .accessibilityIdentifier("countdown.cancel")
        if countdown.canSync {
            Button {
                controller.sync()
            } label: {
                countdownLabel("Sync", systemImage: "arrow.trianglehead.2.clockwise")
            }
            .buttonStyle(.glassProminent)
            .accessibilityHint("Rounds to the nearest minute")
            .accessibilityIdentifier("countdown.sync")
        }
        Button {
            controller.startNow()
        } label: {
            countdownLabel("Start", systemImage: "play.fill")
        }
        .buttonStyle(.glass)
        .accessibilityLabel("Start now")
        .accessibilityIdentifier("countdown.startNow")
    }

    /// One line at its own width, so the row reports what it needs to `ViewThatFits`.
    private func countdownLabel(_ title: String, systemImage: String) -> some View {
        Label(title, systemImage: systemImage)
            .lineLimit(1)
            .fixedSize()
            .frame(maxWidth: .infinity, minHeight: 44)
    }
}

/// The live session: the numbers that matter at a glance, a small map, and controls.
private struct LiveView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let recorder: SessionRecorder?
    let startedAt: Date?
    let watchWorkout: WorkoutMirrorSnapshot?
    let sport: Sport
    let library: SessionLibrary
    @State private var backToLaunch = BackToLaunchCardModel()
    /// The turnaround alert's banner is up.
    @State private var turnBackBanner = false
    /// The session the visible turnaround banner was shown for.
    @State private var turnBackBannerSession: UUID?
    let showManOverboard: () -> Void
    /// The stored choice; absent until the user changes it (`UserSettings.showsManOverboardButton`).
    @AppStorage(UserSettings.Key.showManOverboardButton) private var manOverboardChoice: Bool?
    private var showManOverboardButton: Bool {
        UserSettings.showsManOverboardButton(choice: manOverboardChoice, sport: sport)
    }
    @State private var manOverboard = ManOverboard.shared
    @State private var startLine = StartLineController.shared
    @State private var anchorWatch = AnchorWatch.shared
    @ScaledMetric(relativeTo: .largeTitle) private var primarySize = 64.0

    /// The sport's first screen, read once when the session opens.
    private let first: LiveScreen

    init(
        recorder: SessionRecorder, startedAt: Date, sport: Sport, library: SessionLibrary,
        showManOverboard: @escaping () -> Void
    ) {
        self.showManOverboard = showManOverboard
        self.recorder = recorder
        self.startedAt = startedAt
        self.sport = sport
        self.library = library
        watchWorkout = nil
        first = UserSettings.settings(for: sport).firstScreen
    }

    init(watchWorkout: WorkoutMirrorSnapshot, library: SessionLibrary, showManOverboard: @escaping () -> Void) {
        self.showManOverboard = showManOverboard
        recorder = nil
        startedAt = nil
        self.library = library
        self.watchWorkout = watchWorkout
        sport = watchWorkout.sport
        first = UserSettings.settings(for: sport).firstScreen
    }

    /// The metric shown large: the first screen, or speed when that is the map.
    private var heroScreen: LiveScreen { first == .map ? .speed : first }

    var body: some View {
        let display = UserSettings.display(for: sport)
        let readings =
            watchWorkout?.readings
            ?? LiveReadings(
                recorder?.metrics, strokes: recorder?.strokes, targets: recorder?.targetZones,
                backToLaunch: recorder?.backToLaunch, turnaroundAlerts: recorder?.turnaroundAlerts)
        ScrollView {
            VStack(spacing: 16) {
                if let watchWorkout {
                    WatchWorkoutStatus(snapshot: watchWorkout, connected: true)
                }
                if sport == .motorboating {
                    AnchorAlarmLink()
                        .buttonStyle(.bordered)
                }
                if manOverboard.isActive {
                    ManOverboardCard(manOverboard: manOverboard, sport: sport, open: showManOverboard)
                }

                if recorder != nil, let warning = startLine.warning {
                    OCSBanner(warning: warning, display: display) { startLine.dismissWarning() }
                }
                if recorder != nil, let failed = startLine.failedAtStart {
                    PingFailedBanner(end: failed) { startLine.dismissFailedAtStart() }
                }
                if let recorder, let startedAt {
                    if first == .map && !DemoFeed.omitMapKit {
                        LiveTrackMap(points: recorder.trackPoints, manOverboard: manOverboard.mark)
                            .frame(height: 260)
                            .clipShape(.rect(cornerRadius: 16))
                            .accessibilityIdentifier("page.map")
                    }
                    TimelineView(.periodic(from: startedAt, by: 1)) { context in
                        metricCards(display: display, readings: readings, elapsed: context.date.timeIntervalSince(startedAt))
                    }
                    motorboatPage(display: display, readings: readings)
                    if first != .map && !DemoFeed.omitMapKit {
                        LiveTrackMap(points: recorder.trackPoints, manOverboard: manOverboard.mark)
                            .frame(height: 180)
                            .clipShape(.rect(cornerRadius: 16))
                    }

                    DisclosureGroup("Sensors") {
                        CountsGrid(counts: recorder.counts).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .font(.footnote)
                } else {
                    metricCards(display: display, readings: readings, elapsed: readings.elapsed)
                    motorboatPage(display: display, readings: readings)
                }
            }
            .padding()
        }
        // Grouped, as History and the session panel are, so the metric cards stand out.
        .background(Theme.canvas)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let recorder {
                LiveControls(
                    recorder: recorder, display: display, showManOverboard: showManOverboard,
                    showManOverboardButton: showManOverboardButton)
            } else if showManOverboardButton {
                // The watch owns a mirrored recording, but MOB still works from here.
                PhoneManOverboardControl(show: showManOverboard)
                    .padding(.horizontal)
                    .padding(.top, 12)
                    .padding(.bottom, 8)
                    .background(Theme.canvas)
                    .overlay(alignment: .top) { Divider() }
            }
            #if DEBUG
                if watchWorkout != nil, let send = WatchWorkoutMirror.shared.demoHeadingBack {
                    Button("Simulate Heading back on Watch", action: send)
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("demo.watchHeadingBack")
                }
            #endif
        }
        .toolbar(.hidden, for: .tabBar)
        .navigationTitle(sport.displayName)
        .toolbar {
            if watchWorkout == nil, let lap = readings.lap {
                ToolbarItem(placement: .principal) {
                    HStack(spacing: 8) {
                        Text(sport.displayName)
                        Text("Lap \(lap)")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .accessibilityIdentifier("metric.lap")
                    }
                    .font(.headline)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                }
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .top, spacing: 0) {
            if watchWorkout == nil {
                localStatus(readings)
                    .padding(.horizontal)
                    .padding(.top, 4)
                    .background(Theme.canvas)
                    .overlay(alignment: .bottom) {
                        LinearGradient(colors: [Theme.canvas, .clear], startPoint: .top, endPoint: .bottom)
                            .frame(height: 12)
                            .offset(y: 12)
                            .allowsHitTesting(false)
                    }
            }
        }
        // Distance alerts, run callouts, target cues and muted cues from this phone's
        // recording (docs/metrics.md, "On screen"); never over a man-overboard mark or the
        // anchor alarm, nor under the turnaround alert's banner.
        .modifier(
            LiveCueBanners(
                recorder: recorder, sport: sport, edge: .top,
                suppressed: turnaroundHeld || turnBackBanner, drawsInline: true)
        )
        .safeAreaInset(edge: .top, spacing: 0) {
            // Never over a man-overboard mark or the anchor alarm.
            if turnBackBanner, !turnaroundHeld {
                TurnBackBanner(snoozes: recorder != nil) {
                    headBackFromTurnaround()
                } dismiss: {
                    recorder?.dismissTurnaround()
                    turnBackBanner = false
                }
                .transition(.move(edge: .top).combined(with: .opacity))
                .padding(.top, 8)
                .padding(.bottom, 4)
                .background(Theme.canvas)
            }
        }
        .animation(.snappy, value: turnBackBanner)
        // Each turnaround alert once, from this phone's recording or the watch's mirror, also
        // after a reconnect or relaunch (`TurnaroundDelivery`). This phone's recorder plays
        // its own haptic and speech; a mirrored alert gets the haptic here (the watch speaks).
        // While a man-overboard mark or the anchor alarm holds the screen nothing plays or is
        // claimed. An alert shows only while the readings still say it is due, also when the
        // view appears, the hold clears, or the count arrives after a missed snapshot. A
        // visible banner goes (and its timer with it) once a snapshot says "Heading back" or
        // no longer due.
        .onChange(of: turnaroundAlert, initial: true) { _, alert in
            if turnBackBanner, !TurnaroundDelivery.shared.keepsBanner(shownFor: turnBackBannerSession, now: alert) {
                turnBackBanner = false
            }
            deliverTurnaround()
        }
        .onChange(of: turnaroundHeld) { _, held in
            if held { turnBackBanner = false } else { deliverTurnaround() }
        }
        .task(id: turnBackBanner) {
            guard turnBackBanner else { return }
            try? await Task.sleep(for: .seconds(30))
            if !Task.isCancelled { turnBackBanner = false }
        }
        .onChange(of: recorder?.distanceAlert) { _, alert in
            SessionRecorder.DistanceAlertEvent.changed(to: alert)
        }
        // The back to launch card, from this phone's recording or the watch's mirror: the
        // model decides whether the reading is current.
        .onChange(of: backToLaunchInput, initial: true) { _, input in backToLaunch.update(input) }
        .onDisappear { backToLaunch.stop() }
    }

    /// A man-overboard mark or the anchor alarm owns the screen: no turnaround banner or
    /// haptic.
    private var turnaroundHeld: Bool { manOverboard.isActive || anchorWatch.ownsAudio }

    /// Shows the turnaround alert's banner, with the haptic for a mirrored one, when it has an
    /// alert not shown yet and nothing holds the screen (`TurnaroundDelivery.deliver`).
    private func deliverTurnaround() {
        let alert = turnaroundAlert
        guard
            TurnaroundDelivery.shared.deliver(
                session: alert.session, alerts: alert.alerts, held: turnaroundHeld, isDue: alert.isDue,
                headedBack: alert.headedBack)
        else { return }
        if watchWorkout != nil { Haptics.play(.turnBack) }
        turnBackBannerSession = alert.session
        turnBackBanner = true
    }

    /// "Heading back": ends the alert for the session on this phone's recording, or sends it
    /// to the watch it mirrors (resent until the watch confirms). Either way this phone shows
    /// no more banners for the session.
    private func headBackFromTurnaround() {
        turnBackBanner = false
        if let recorder {
            recorder.headBackFromTurnaround()
        } else if let session = watchWorkout?.sessionID {
            TurnaroundDelivery.shared.headBack(session: session)
            WatchWorkoutMirror.shared.sendHeadingBack(session: session)
            Haptics.play(.headingBack)
        }
    }

    /// The session, its alert count, whether the readings say it is due, and whether the
    /// recording device says "Heading back": a change in any can change what is deliverable.
    private var turnaroundAlert: TurnaroundAlertState {
        let readings = watchWorkout.map { $0.readings.backToLaunch } ?? recorder?.backToLaunch
        return TurnaroundAlertState(
            session: activeSessionID,
            alerts: watchWorkout.map { $0.readings.turnaroundAlerts } ?? recorder?.turnaroundAlerts,
            isDue: readings?.isTurnaroundDue,
            headedBack: watchWorkout.map { $0.readings.turnaroundHeadedBack } ?? recorder?.turnaroundHeadedBack)
    }

    private var backToLaunchInput: BackToLaunchCardModel.Input {
        if let watchWorkout {
            return .init(
                session: watchWorkout.sessionID, readings: watchWorkout.readings.backToLaunch,
                mirrorSequence: watchWorkout.sequence, sentAt: watchWorkout.sentAt,
                receivedAt: watchWorkout.receivedAt, transit: watchWorkout.transit,
                mark: watchWorkout.readings.windwardMark)
        }
        return .init(
            session: activeSessionID, readings: recorder?.backToLaunch, mirrorSequence: nil,
            mark: recorder?.windwardMark)
    }

    /// The session on screen: this phone's recording, or the watch's mirrored one.
    private var activeSessionID: UUID? {
        if let watchWorkout { return watchWorkout.sessionID }
        if case .recording(let sessionId, _, _) = recorder?.state { return sessionId }
        return nil
    }

    /// The motorboat trip log (PLAN §5), under the headline metrics.
    @ViewBuilder
    private func motorboatPage(display: LiveDisplay, readings: LiveReadings) -> some View {
        if sport == .motorboating {
            MotorboatLiveCard(
                readings: readings, display: display,
                savedTrips: MotorboatStats.savedTrips(library, excluding: activeSessionID))
        }
    }

    private func localStatus(_ readings: LiveReadings) -> some View {
        let pause = LiveDisplay.pauseLabel(readings.pauseState)
        let status = HStack(spacing: 0) {
            // A resumed session says so until its first position (`positionNote`).
            let note = pause ?? recorder?.positionNote
            RecordingStatusBadge(text: note ?? "Recording", paused: note != nil)
                .accessibilityIdentifier(pause == nil ? "recordingBadge" : "pauseBadge")
            if let recorder {
                LiveCueStatus(recorder: recorder)
                    .font(.caption)
                    .padding(.trailing, 8)
            }
        }
        .background(Theme.card, in: .capsule)
        // Wrap the reading in its own column. The arrival of a cue must not change
        // the layout axis or trade away the recording state.
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(spacing: 6))
        return layout {
            status.fixedSize(horizontal: true, vertical: false)
            RecordingCueSlot(spoken: recorder?.hasSpokenCues == true)
                .frame(maxWidth: .infinity, alignment: dynamicTypeSize.isAccessibilitySize ? .leading : .trailing)
        }
        .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
        .font(.subheadline.weight(.semibold))
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
    }

    private struct RecordingCueSlot: View {
        @Environment(\.inlineCue) private var cue
        @Environment(\.dynamicTypeSize) private var typeSize
        let spoken: Bool

        var body: some View {
            let alignment: Alignment = typeSize.isAccessibilitySize ? .leading : .trailing
            // Reserve the same reading and optional mute line at every text size.
            DistanceAlertBanner.feedbackSpace(spoken: spoken)
                .frame(maxWidth: .infinity, alignment: alignment)
                .overlay(alignment: alignment) { cue?.card }
                .font((typeSize.isAccessibilitySize ? Font.caption : .subheadline).weight(.semibold))
        }
    }

    private func metricCards(display: LiveDisplay, readings: LiveReadings, elapsed: TimeInterval) -> some View {
        let metrics = liveMetrics(display: display, readings: readings, elapsed: elapsed)
        let primaryID = "metric.\(heroScreen.rawValue)"
        let supporting = metrics.filter { $0.id != primaryID }
        return VStack(spacing: 16) {
            VStack(spacing: 0) {
                if let primary = metrics.first(where: { $0.id == primaryID }) {
                    primaryMetric(primary)
                        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .foregroundStyle(Theme.pearl)
                        .environment(\.colorScheme, .dark)
                        .background(RecordingCrest())
                }
                supportingMetrics(Array(supporting.prefix(3)))
                    .padding(14)
            }
            .background(Theme.card)
            .clipShape(.rect(cornerRadius: 20, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(Theme.lagoon.opacity(0.25), lineWidth: 1)
                    .allowsHitTesting(false)
            }
            // A safety aid: straight after the headline metrics, above the sport cards and
            // More metrics, so opening either never pushes it down.
            BackToLaunchCard(
                card: backToLaunch.card, display: display,
                showingTurnBackBanner: turnBackBanner && !turnaroundHeld)
            if let error = recorder?.lastError {
                Label {
                    Text(error).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.Launch.caution)
                }
                .font(.subheadline.weight(.medium))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .background(Theme.card, in: .rect(cornerRadius: 16))
            }
            if sport.isPaddling {
                // The paddling sport page (PLAN §6): strokes on their own card.
                supportingMetrics(strokeMetrics(display: display, readings: readings))
                    .padding(14)
                    .background(Theme.card, in: .rect(cornerRadius: 20, style: .continuous))
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("card.strokes")
            }
            if let categories = readings.speedCategories {
                speedBests(categories, display: display)
            }
            if let sailing = readings.sailing {
                sailingCard(sailing, course: readings.course, display: display, paused: readings.pauseState == .manuallyPaused)
            }
            // The watch's windward mark, while it has one (stale readings say so).
            if backToLaunch.card.mark != nil || backToLaunch.card.markIsStale {
                WindwardMarkCard(card: backToLaunch.card, display: display)
            }
            DisclosureGroup("More metrics") {
                // On a card, as the other metrics are: the colored captions keep their
                // contrast there (on the grouped page background they fall below 5:1).
                VStack(spacing: 12) {
                    ForEach(supporting.dropFirst(3)) { metric in
                        metricRow(metric)
                    }
                }
                .padding(14)
                .background(
                    Theme.card, in: .rect(cornerRadius: 20, style: .continuous)
                )
                .padding(.top, 12)
            }
            .font(.subheadline)
        }
    }

    private func liveMetrics(display: LiveDisplay, readings: LiveReadings, elapsed: TimeInterval) -> [LiveMetric] {
        let heartRate = LiveMetric(
            id: "metric.heartRate", title: "Heart rate", text: LiveDisplay.heartRate(readings.heartRate),
            color: Theme.Metric.heartRate)
        let course = LiveMetric(id: "metric.course", title: "Course", text: LiveDisplay.course(readings.course))
        return [
            LiveMetric(
                id: "metric.speed", title: "Speed", text: display.speed(readings.speed), color: Theme.Metric.speed,
                target: readings.speedTarget),
            LiveMetric(
                id: "metric.time", title: "Elapsed time", text: Formatting.elapsed(elapsed), color: Theme.Metric.time),
            LiveMetric(
                id: "metric.distance", title: "Distance", text: display.distance(readings.distance),
                color: Theme.Metric.distance),
            sport.isPaddling ? heartRate : course,
            sport.isPaddling ? course : heartRate,
            LiveMetric(
                id: "metric.moving", title: "Moving time", text: Formatting.elapsed(readings.movingTime),
                color: Theme.Metric.time),
            LiveMetric(
                id: "metric.average", title: "Average speed", text: display.speed(readings.averageSpeed),
                color: Theme.Metric.speed),
            LiveMetric(
                id: "metric.max", title: "Max speed (10 s)", text: display.speed(readings.maxSpeed10s),
                color: Theme.Metric.speed),
        ]
    }

    private func strokeMetrics(display: LiveDisplay, readings: LiveReadings) -> [LiveMetric] {
        [
            LiveMetric(
                id: "metric.strokeRate", title: "Stroke rate", text: LiveDisplay.strokeRate(readings.strokeRate),
                target: readings.strokeRateTarget),
            LiveMetric(id: "metric.strokes", title: "Strokes", text: LiveDisplay.strokeCount(readings.strokeCount)),
            LiveMetric(
                id: "metric.distancePerStroke", title: "Per stroke",
                text: display.distancePerStroke(distance: readings.distance, strokes: readings.strokeCount)),
        ]
    }

    private func primaryMetric(_ metric: LiveMetric) -> some View {
        VStack(spacing: 2) {
            metric.caption(badge: .prominent, alignment: .center).font(.headline)
            // Leave room for a supporting reading above the pinned controls on short screens.
            metric.reading(
                numberFont: .system(size: min(primarySize, 76), weight: .bold),
                unitFont: .title2.weight(.semibold), unitColor: Theme.pearl.opacity(0.85))
        }
        .frame(maxWidth: .infinity)
    }

    private func supportingMetrics(_ metrics: [LiveMetric]) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 14) {
                ForEach(metrics) { metric in
                    VStack(alignment: .leading, spacing: 4) {
                        metric.caption.font(.subheadline)
                        metric.reading(
                            numberFont: .system(.title2).weight(.bold), unitFont: .subheadline)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            VStack(spacing: 12) {
                ForEach(metrics) { metric in
                    metricRow(metric)
                }
            }
        }
    }

    private struct BestsHeader: View {
        @Environment(\.inlineCue) private var cue
        let run: LastRunText?

        var body: some View {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 10) { labels.fixedSize() }
                VStack(alignment: .leading, spacing: 4) { labels }
            }
            .font(.subheadline.weight(.semibold))
        }

        @ViewBuilder private var labels: some View {
            Text("Speed bests").foregroundStyle(.secondary)
            if let run, cue?.kind != .run {
                Text(run.text)
                    .monospacedDigit()
                    .foregroundStyle(Theme.Metric.speed)
                    .accessibilityLabel(run.spoken)
                    .accessibilityIdentifier("live.lastRun")
            }
        }
    }

    /// Keep the short windows and first distance together at standard text sizes.
    private func speedBests(_ categories: SpeedCategoryReadings, display: LiveDisplay) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            BestsHeader(run: LastRunText(recorder?.runCallout, display: display))
            let count = dynamicTypeSize.isAccessibilitySize ? 1 : (dynamicTypeSize > .large ? 2 : 3)
            let column = GridItem(.flexible(), alignment: .leading)
            LazyVGrid(columns: Array(repeating: column, count: count), alignment: .leading, spacing: 12) {
                ForEach(categories.liveRows) { row in
                    let metric = LiveMetric(id: row.id, title: row.title, text: display.speed(row.value))
                    VStack(alignment: .leading, spacing: 2) {
                        metric.caption.font(.caption)
                        metric.reading(numberFont: .title3.weight(.semibold), unitFont: .footnote)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Theme.card, in: .rect(cornerRadius: 20, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("live.speedBests")
    }

    /// The sailing sport page (PLAN §6): VMG, heading, the wind arrow once the track gives
    /// an estimate, and tacks and gybes (docs/metrics.md, "Sailing wind and VMG").
    private func sailingCard(
        _ sailing: SailingReadings, course: Double?, display: LiveDisplay, paused: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                Text("Sailing")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if let wind = sailing.windFrom {
                    WindArrow(windFrom: wind, course: course, resolved: sailing.resolved, size: 52)
                }
            }
            let column = GridItem(.flexible(), alignment: .leading)
            LazyVGrid(columns: [column, column], alignment: .leading, spacing: 12) {
                ForEach(sailingMetrics(sailing, display: display)) { metric in
                    VStack(alignment: .leading, spacing: 2) {
                        metric.caption.font(.caption)
                        metric.reading(numberFont: .title3.weight(.semibold), unitFont: .footnote)
                    }
                }
            }
            if !paused || sailing.windFrom != nil {
                Text(
                    sailing.windFrom == nil
                        ? "Sail both tacks to estimate wind."
                        : sailing.resolved
                            ? "Wind estimated from your tacks. Not for navigation."
                            : "Wind axis only. Side unknown. Not for navigation."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Theme.card, in: .rect(cornerRadius: 20, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("live.sailing")
    }

    private func sailingMetrics(_ sailing: SailingReadings, display: LiveDisplay) -> [LiveMetric] {
        [
            LiveMetric(id: "metric.vmg", title: sailing.vmgTitle, text: display.vmg(sailing.vmg)),
            // No heading here: it repeats Course, which the metrics above always show.
            LiveMetric(id: "metric.wind", title: "\(sailing.windTitle) (est.)", text: sailing.windText),
            LiveMetric(id: "metric.windAngle", title: sailing.angleTitle, text: sailing.angleText),
        ] + sailing.maneuverRows.map { LiveMetric(id: "metric.\($0.id)", title: $0.title, text: "\($0.count)") }
    }

    private func metricRow(_ metric: LiveMetric) -> some View {
        let reading = metric.reading(
            numberFont: .system(.title2).weight(.bold), unitFont: .footnote)
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                metric.caption.font(.caption).fixedSize()
                Spacer(minLength: 0)
                reading.fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .leading, spacing: 4) {
                metric.caption.font(.caption)
                reading
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// The crest stays along the lower edge, clear of the caption and target badge.
private struct RecordingCrest: View {
    var body: some View {
        LinearGradient(colors: [Theme.deepSea, Theme.petrol], startPoint: .topLeading, endPoint: .bottomTrailing)
            .overlay(alignment: .bottom) {
                Canvas { context, size in
                    let w = size.width
                    for index in 0..<12 {
                        let offset = CGFloat(index) * 2
                        var wave = Path()
                        wave.move(to: CGPoint(x: 0, y: 8 + offset))
                        wave.addCurve(
                            to: CGPoint(x: w, y: 24 - offset),
                            control1: CGPoint(x: w * 0.32, y: 65 - offset),
                            control2: CGPoint(x: w * 0.72, y: 6 + offset))
                        context.stroke(wave, with: .color(Theme.pearl.opacity(0.16)), lineWidth: 0.6)
                    }
                }
                .frame(height: 34)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
    }
}

/// A formatted live reading and its spoken label. Display units and rounding come from LiveDisplay.
private struct LiveMetric: Identifiable {
    let id: String
    let title: String
    let text: String
    /// The metric's color from Theme.Metric (speed, distance, time, heart rate); others
    /// keep a plain caption.
    var color: Color?
    /// A paddling target's state (docs/metrics.md, "Paddling targets"), shown after the
    /// title and spoken with the value.
    var target: TargetZone?

    var caption: some View { caption(badge: .regular) }

    /// The title and, with a target, its badge: `.prominent` beside the big number, so the
    /// state is not the smallest thing on the screen. The badge goes under the title when
    /// both don't fit on one line (the largest text sizes), so the title never breaks.
    func caption(badge: TargetBadge.Size, alignment: HorizontalAlignment = .leading) -> some View {
        let title = Text(title)
            .fontWeight(color == nil ? .regular : .semibold)
            .foregroundStyle(badge == .prominent ? Theme.pearl : (color ?? .secondary))
        return Group {
            if let target {
                // The prominent badge stops growing at the first accessibility size, as the
                // big number stops at 76 pt.
                let badgeView = TargetBadge(zone: target, size: badge)
                    // Preserve the badge's tested contrast over the lighter end of the crest.
                    .padding(badge == .prominent ? 2 : 0)
                    .background(badge == .prominent ? Theme.canvas : .clear, in: .capsule)
                    .dynamicTypeSize(...(badge == .prominent ? DynamicTypeSize.accessibility1 : .accessibility5))
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        title
                        badgeView
                    }
                    VStack(alignment: alignment, spacing: 4) {
                        title
                        badgeView
                    }
                }
            } else {
                title
            }
        }
        .accessibilityHidden(true)
    }

    func reading(numberFont: Font, unitFont: Font, unitColor: Color = .secondary) -> some View {
        // LiveDisplay renders a quantity with its unit after a space, except degrees.
        let parts = text.split(separator: " ", maxSplits: 1).map(String.init)
        let degrees = text.hasSuffix("°")
        let number = degrees ? String(text.dropLast()) : parts.first ?? text
        let unit = degrees ? "°" : parts.dropFirst().first
        return HStack(alignment: .firstTextBaseline, spacing: 5) {
            // Degrees stay on the number ("40°"), as on the watch and the MOB screen.
            Text(degrees ? text : number)
                .font(numberFont.monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.5)
            if let unit, !degrees {
                Text(unit)
                    .font(unitFont)
                    .foregroundStyle(unitColor)
                    .fixedSize()
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(spokenValue(number: number, unit: unit) + (target.map { ", \($0.spokenTitle)" } ?? ""))
        .accessibilityIdentifier(id)
    }

    private func spokenValue(number: String, unit: String?) -> String {
        switch unit {
        case "kn": "\(number) knots"
        case "km/h": "\(number) kilometers per hour"
        case "mph": "\(number) miles per hour"
        case "m/s": "\(number) meters per second"
        case "m": "\(number) meters"
        case "km": "\(number) kilometers"
        case "nm": "\(number) nautical miles"
        case "mi": "\(number) miles"
        case "bpm": "\(number) beats per minute"
        case "spm": "\(number) strokes per minute"
        case "ft": "\(number) feet"
        case "°": "\(number) degrees true"
        case "stbd": "\(number) starboard"
        case "port": "\(number) port"
        default: text == "–" ? "Unavailable" : text
        }
    }
}

/// The recording controls, pinned to the bottom within thumb reach. While recording:
/// Lap and Pin, over a full-width Pause. After a pause: a summary with Resume and Save,
/// with confirmation before ending the session. Auto-pause keeps the recording
/// controls; tapping Pause from there pauses for real.
private struct LiveControls: View {
    let recorder: SessionRecorder
    let display: LiveDisplay
    let showManOverboard: () -> Void
    let showManOverboardButton: Bool
    @State private var saving = false
    @State private var confirmingSave = false

    var body: some View {
        Group {
            if recorder.metrics?.pauseState == .manuallyPaused {
                paused
            } else {
                recording
            }
        }
        // Leave space for readings above the pinned controls on compact phones.
        .dynamicTypeSize(...DynamicTypeSize.accessibility3)
        .padding(.horizontal)
        .padding(.top, 12)
        .padding(.bottom, 8)
        // Extend only the backdrop below the bar. Clipping the scroll view interferes
        // with its automatic inset and can leave the last reading behind the controls.
        .background {
            GeometryReader { bar in
                Theme.canvas.frame(height: bar.size.height * 2)
            }
            .allowsHitTesting(false)
        }
        .overlay(alignment: .top) { Divider() }
        .animation(.snappy, value: recorder.metrics?.pauseState == .manuallyPaused)
    }

    private var recording: some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                Button {
                    SessionController.shared.lap()
                } label: {
                    recordingActionLabel("Lap", systemImage: "stopwatch")
                }
                .accessibilityHint("Starts the next lap")
                .accessibilityIdentifier("control.lap")
                Button {
                    recorder.mark()
                } label: {
                    recordingActionLabel("Pin", systemImage: "mappin")
                }
                .accessibilityIdentifier("control.mark")
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .font(.body.weight(.semibold))

            if showManOverboardButton {
                // Pause and MOB side by side, or stacked when large text doesn't fit.
                // MOB takes its own ideal width (at least 132 pt) rather than a fixed 132:
                // a fixed frame reported 132 to ViewThatFits while the fixed-size label
                // drew wider, so at the largest sizes it overlapped Pause and ran off screen.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        pauseButton
                        manOverboardButton
                            .frame(minWidth: 132)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    VStack(spacing: 10) {
                        pauseButton
                        manOverboardButton
                    }
                }
            } else {
                pauseButton
            }
        }
    }

    private var pauseButton: some View {
        Button {
            recorder.pause()
        } label: {
            Label("Pause", systemImage: "pause.fill")
                .font(.title3.weight(.bold))
                .lineLimit(1)
                .fixedSize()
                .frame(maxWidth: .infinity, minHeight: 52)
        }
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.capsule)
        // A consistent Pause across sports keeps the warm fill exclusive to MOB.
        .tint(Theme.petrol)
        .foregroundStyle(Theme.pearl)
        .accessibilityIdentifier("control.pause")
    }

    private var manOverboardButton: some View {
        PhoneManOverboardControl(show: showManOverboard)
    }

    private func recordingActionLabel(_ title: String, systemImage: String) -> some View {
        ViewThatFits(in: .horizontal) {
            Label(title, systemImage: systemImage).fixedSize()
            Text(title).lineLimit(1).minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity, minHeight: 36)
    }

    @ViewBuilder private var pausedButtons: some View {
        Button {
            recorder.resume()
        } label: {
            Label("Resume", systemImage: "play.fill")
                .lineLimit(1)
                .fixedSize()
                .frame(maxWidth: .infinity, minHeight: 52)
        }
        .buttonStyle(.borderedProminent)
        .tint(Theme.petrol)
        .foregroundStyle(Theme.pearl)
        .accessibilityIdentifier("control.pause")
        Button {
            confirmingSave = true
        } label: {
            Label("Save", systemImage: "checkmark")
                .lineLimit(1)
                .fixedSize()
                .frame(maxWidth: .infinity, minHeight: 52)
        }
        .buttonStyle(.bordered)
        .disabled(saving)
        .accessibilityHint("Asks before ending and saving the session")
        .accessibilityIdentifier("control.save")
    }

    private var paused: some View {
        let metrics = recorder.metrics
        return VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                // Named, so it isn't read as a second elapsed time.
                Text(
                    "\(display.distance(metrics?.distance ?? 0)) · \(Formatting.elapsed(metrics?.movingTime ?? 0)) moving"
                )
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("paused.summary")
            }
            // Side by side, or stacked when large text doesn't fit on one line.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { pausedButtons }
                HStack(spacing: 10) { pausedButtons }
                    .labelStyle(.titleOnly)
                    .font(.headline)
                VStack(spacing: 10) { pausedButtons }
            }
            .buttonBorderShape(.capsule)
            .font(.title3.weight(.bold))
            if showManOverboardButton {
                manOverboardButton
            }
        }
        .padding(16)
        .background(Theme.card, in: .rect(cornerRadius: 24, style: .continuous))
        .alert("End and save this session?", isPresented: $confirmingSave) {
            Button("Stay Paused", role: .cancel) {}
            Button("End and Save") {
                guard !saving, recorder.metrics?.pauseState == .manuallyPaused else { return }
                saving = true
                Task { await recorder.stop() }
            }
        }
    }
}

/// The live track, following the current position. Display only, like the watch.
private struct LiveTrackMap: View {
    let points: [SessionRecorder.TrackPoint]
    var manOverboard: ManOverboard.Mark?

    var body: some View {
        let coordinates = points.map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) }
        Map(initialPosition: .userLocation(followsHeading: false, fallback: .automatic), interactionModes: []) {
            if coordinates.count > 1 {
                MapPolyline(coordinates: coordinates).stroke(Color.accentColor, lineWidth: 4)
            }
            if let manOverboard {
                Marker(
                    "MOB", systemImage: "figure.wave",
                    coordinate: CLLocationCoordinate2D(latitude: manOverboard.latitude, longitude: manOverboard.longitude)
                )
                .tint(.red)
            }
            UserAnnotation()
        }
        .mapStyle(.standard(emphasis: .muted, pointsOfInterest: .excludingAll))
        // Every map with a route or a mark is labeled (AGENTS.md, "Labels").
        .overlay(alignment: .bottomLeading) { NotForNavigationLabel() }
    }
}

#Preview {
    ContentView()
}
