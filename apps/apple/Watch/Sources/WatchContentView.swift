import HealthKit
import MapKit
import SwiftUI
import WatchKit
import WaterKit

/// Watch app: pick a sport, count down if the sport has a countdown, record with live
/// metrics, a map and controls, then see a summary. Finished recordings are sent to the
/// iPhone and removed once delivered.
struct WatchContentView: View {
    @State private var controller = SessionController.shared
    /// The pages open over the root, whichever it is.
    @State private var path: [WatchPage] = []
    @State private var waiting: [RecordingStore.Entry] = []
    @State private var summary: Summary?
    @State private var manOverboard = ManOverboard.shared

    struct Summary: Identifiable {
        let id = UUID()
        let sport: Sport
        let metrics: LiveMetrics
        /// The recording, to tell whether the iPhone has it yet.
        let folder: URL
        var strokes: StrokeDetector.Metrics?
        var windsurf: WindsurfAnalysis?
        var savedToHealth = false
    }

    private var recorder: SessionRecorder { controller.recorder }

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if let countdown = controller.countdown {
                    CountdownView(controller: controller, countdown: countdown)
                } else {
                    switch recorder.state {
                    case .idle where manOverboard.isActive:
                        // An active mark outlives the session (and relaunches) until cleared.
                        ManOverboardPage(
                            manOverboard: manOverboard, sport: controller.sport ?? .sailing, offersNewSession: true
                        )
                        .onAppear { manOverboard.startOwnUpdates() }
                        .onDisappear { manOverboard.stopOwnUpdates() }
                    case .idle:
                        StartScreen(controller: controller, waiting: waiting, path: $path)
                    case .starting, .stopping:
                        ProgressView()
                    case .recording(_, let startedAt, let sport):
                        SessionPages(recorder: recorder, startedAt: startedAt, sport: sport)
                            .uiTestAlwaysOn()
                    }
                }
            }
            // Here, not on the start screen: an open page stays when a session or a
            // man-overboard mark takes that screen's place.
            .navigationDestination(for: WatchPage.self) { destination($0) }
        }
        .uiTestHooks()
        .sheet(item: $summary) { summary in
            SummaryView(summary: summary)
                // Opaque navy: the default sheet let the red MOB control show through.
                .presentationBackground(Theme.deepSea)
        }
        .onAppear {
            controller.onFinish = { sport, metrics, folder in
                if let metrics {
                    summary = Summary(
                        sport: sport, metrics: metrics, folder: folder, strokes: recorder.strokes,
                        windsurf: recorder.windsurf, savedToHealth: recorder.savedToHealth)
                }
                RecordingTransfer.shared.send(folder: folder)
                reload()
            }
            reload()
            #if DEBUG && MADEGOOD_VOYAGES
                RouteGlanceDemo.startIfRequested()
                VoyageGlanceDemo.startIfRequested()
            #endif
            #if DEBUG
                // A press with no position to mark, for UI tests of a waiting press (with
                // `-demoLocationIssue`, the demo gives no position outside a session).
                if ProcessInfo.processInfo.arguments.contains("-uiTestManOverboardPress") {
                    _ = SessionController.shared.markManOverboard()
                }
            #endif
        }
        .onReceive(NotificationCenter.default.publisher(for: RecordingTransfer.didDeliverRecording)) { _ in
            reload()
        }
    }

    @ViewBuilder private func destination(_ page: WatchPage) -> some View {
        switch page {
        case .sportSettings(let sport): SportSettingsForm(sport: sport)
        case .alertsAndCues(let sport): AlertsAndCuesForm(sport: sport)
        case .targetBound(let bound): TargetBoundPage(bound: bound)
        case .newSession: StartScreen(controller: controller, waiting: waiting, showsAbout: false, path: $path)
        case .about: WatchAboutView(waiting: waiting.count)
        case .transferDiagnostics: TransferDiagnosticsView()
        #if MADEGOOD_VOYAGES
            case .route:
                ScrollView { RouteGlanceView(model: .shared) }
                    .navigationTitle("Route")
            case .voyage:
                ScrollView { VoyageGlanceView(model: .shared) }
                    .navigationTitle("Voyage")
            case .voyageLog(let voyageID): VoyageQuickLogPage(voyageID: voyageID, model: .shared)
        #endif
        }
    }

    private func reload() {
        waiting = RecordingStore.list()
    }
}

// MARK: - Start

/// Large sport cards, most recently used first (docs/PLAN.md §6). Tapping a card starts
/// that sport; its settings button opens the sport's settings.
private struct StartScreen: View {
    let controller: SessionController
    let waiting: [RecordingStore.Entry]
    /// Off when pushed from the man-overboard page, where the corner holds Back.
    var showsAbout = true
    @Binding var path: [WatchPage]
    /// A sport was tapped on New session. The page closes once the countdown or the session
    /// is up, which it would cover; a start that fails leaves it open, with the error.
    @State private var isStarting = false
    @State private var store = SettingsStore.shared
    @State private var titleScale: CGFloat = 1

    var body: some View {
        ScrollView {
            VStack(spacing: 5) {
                #if MADEGOOD_VOYAGES
                    // The voyage the iPhone records (#126) and the route it follows (#381),
                    // above the sports.
                    VoyageGlanceCard(model: .shared) { open(.voyage) }
                    RouteGlanceCard(model: .shared) { open(.route) }
                #endif
                ForEach(store.startList(), id: \.self) { sport in
                    SportCard(
                        sport: sport, detail: detail(for: sport), countdownMinutes: store[sport].countdownMinutes,
                        titleScale: titleScale,
                        start: {
                            isStarting = !showsAbout
                            controller.begin(sport)
                        },
                        openSettings: { open(.sportSettings(sport)) })
                }
                if let error = controller.recorder.lastError {
                    Text(error).font(.footnote).foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if !waiting.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Label("\(waiting.count) waiting for iPhone", systemImage: "iphone.and.arrow.forward")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        let blocked = waiting.filter { !RecordingTransfer.shared.phoneReads(folder: $0.folder) }.count
                        if blocked > 0 {
                            Text(
                                "Update MadeGood on your iPhone to receive \(blocked == 1 ? "this session" : "these sessions")."
                            )
                            .font(.footnote)
                            .foregroundStyle(.orange)
                            .accessibilityIdentifier("transfer.updatePhone")
                        }
                        Button("Send again") {
                            RecordingTransfer.shared.sendAllPending(requeue: .all)
                        }
                    }
                    .padding(.top, 4)
                }
            }
        }
        .onPreferenceChange(TitleScaleKey.self) { scale in
            titleScale = max(0.7, scale)
        }
        .navigationTitle(AppInfo.name)
        .toolbar {
            if showsAbout {
                ToolbarItem(placement: .topBarLeading) {
                    NavigationLink(value: WatchPage.about) {
                        Image(systemName: "info")
                    }
                    .accessibilityLabel("About and permissions")
                    .accessibilityIdentifier("start.about")
                }
            }
        }
        .onChange(of: isStarting && (controller.countdown != nil || controller.recorder.isRecording)) { _, isUp in
            if isUp { path = [] }
        }
        .onChange(of: controller.isBusy) { _, isBusy in
            if !isBusy { isStarting = false }
        }
    }

    /// Sets the path, not adds to it: a second tap while a page is still coming, on this card
    /// or another, must not open two.
    private func open(_ page: WatchPage) {
        path = (showsAbout ? [] : [.newSession]) + [page]
    }

    private func detail(for sport: Sport) -> String? {
        guard let last = store.lastSessions[sport] else { return nil }
        return LastSessionText.text(
            distance: last.distance, date: last.date, unit: store[sport].resolvedDistanceUnit(for: sport))
    }
}

private struct SportCard: View {
    let sport: Sport
    let detail: String?
    let countdownMinutes: Int
    /// Shared starting size for the sport names (see `TitleScaleKey`).
    let titleScale: CGFloat
    let start: () -> Void
    let openSettings: () -> Void
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .headline) private var titleSize: CGFloat = 17
    @ScaledMetric(relativeTo: .footnote) private var subtitleHeight: CGFloat = 18
    @State private var titleWidth: CGFloat = 0
    @State private var availableWidth: CGFloat = 0

    var body: some View {
        HStack(spacing: 0) {
            Button(action: start) {
                // Leave room for Motorboating on the 40 mm case without shrinking the gear.
                HStack(spacing: 4) {
                    SportIcon(sport: sport, size: 19)
                        .foregroundStyle(Theme.deepSea)
                        .frame(width: 26, height: 26)
                        .background(Theme.coral.opacity(isLuminanceReduced ? 0.65 : 1), in: .circle)
                        // The same play cue on every card says what a tap does, so a
                        // previous outing below the name doesn't read as a link to it.
                        .overlay(alignment: .bottomTrailing) { playCue }
                    ZStack(alignment: .leading) {
                        // Point sizes omit font leading. Measure the actual two-line
                        // layout even on cards with just a centered sport name.
                        VStack(alignment: .leading, spacing: 1) {
                            Text("M").font(.system(size: titleSize * titleScale, weight: .semibold))
                            Label("1 min", systemImage: "timer").font(.footnote).lineLimit(1)
                        }
                        .hidden()
                        .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 1) {
                            title
                            if detail != nil || countdownMinutes > 0 { subtitle }
                        }
                    }
                    .frame(minHeight: max(32, titleSize + subtitleHeight))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 6)
                .padding(.vertical, 6)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Start " + sport.displayName)
            .accessibilityValue(
                countdownMinutes > 0 ? "\(countdownMinutes) min countdown" : (detail.map { "Last session \($0)" } ?? "")
            )
            .accessibilityIdentifier("sport.\(sport.rawValue)")

            // A hairline and the gear's own disc keep Settings apart from Start without
            // taking width from the sport's name.
            Rectangle()
                .fill(Theme.pearl.opacity(0.22))
                .frame(width: 1, height: 26)
                .padding(.horizontal, 2)
                .accessibilityHidden(true)
            Button(action: openSettings) {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 15))
                    .frame(width: 28, height: 28)
                    .background(Theme.pearl.opacity(isLuminanceReduced ? 0.08 : 0.14), in: .circle)
                    .frame(width: 44, height: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.pearl.opacity(0.9))
            .accessibilityLabel("\(sport.displayName) settings")
            .accessibilityIdentifier("sportSettings.open.\(sport.rawValue)")
        }
        .background(
            LinearGradient(colors: [Theme.petrol, Theme.deepSea], startPoint: .topLeading, endPoint: .bottomTrailing)
                .opacity(isLuminanceReduced ? 0.35 : 0.85),
            in: .rect(cornerRadius: 22, style: .continuous)
        )
        .preference(key: TitleScaleKey.self, value: fittingScale)
    }

    private var title: some View {
        Text(sport.displayName)
            .font(.system(size: titleSize * titleScale, weight: .semibold))
            // Allow for rounding at the shared size floor on 40 mm watches.
            // Accessibility sizes can take a second line instead of shrinking.
            .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
            .allowsTightening(true)
            .minimumScaleFactor(dynamicTypeSize.isAccessibilitySize ? 1 : 0.85)
            .frame(maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { availableWidth = $0 }
            .background {
                // The name's width at full size, to work out the scale it needs.
                Text(sport.displayName)
                    .font(.system(size: titleSize, weight: .semibold))
                    .fixedSize()
                    .hidden()
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { titleWidth = $0 }
            }
    }

    /// A small play badge on the sport's disc, the start cue for every card.
    private var playCue: some View {
        Image(systemName: "play.fill")
            .font(.system(size: 7, weight: .bold))
            .foregroundStyle(Theme.coral)
            .frame(width: 13, height: 13)
            .background(Theme.deepSea, in: .circle)
            .overlay { Circle().strokeBorder(Theme.coral, lineWidth: 1) }
            .offset(x: 3, y: 3)
            .accessibilityHidden(true)
    }

    /// A second line only for a countdown or a previous outing.
    @ViewBuilder private var subtitle: some View {
        Group {
            if countdownMinutes > 0 {
                Label("\(countdownMinutes) min", systemImage: "timer")
            } else if let detail {
                Text(detail).monospacedDigit()
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .minimumScaleFactor(0.8)
    }

    /// The scale at which this card's name fits on one line, at most 1.
    private var fittingScale: CGFloat {
        guard titleWidth > 0, availableWidth > 0, titleWidth > availableWidth else { return 1 }
        // A little slack, as glyph widths don't scale exactly with point size.
        return availableWidth * 0.98 / titleWidth
    }
}

/// The smallest title scale any sport card needs, so every card can use it and the
/// titles on the start screen stay one size.
private struct TitleScaleKey: PreferenceKey {
    static let defaultValue: CGFloat = 1
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = min(value, nextValue())
    }
}

/// The countdown before recording: a ring and the time left, with Sync for race starts.
/// Sailing adds a second page for the start line.
private struct CountdownView: View {
    let controller: SessionController
    let countdown: SessionController.Countdown

    var body: some View {
        if countdown.sport == .sailing {
            TabView {
                CountdownTimerPage(controller: controller, countdown: countdown)
                StartLinePage(countdown: countdown)
            }
            .tabViewStyle(.verticalPage)
            .toolbar(.hidden, for: .navigationBar)
        } else {
            CountdownTimerPage(controller: controller, countdown: countdown)
        }
    }
}

/// The start line during a sailing countdown (docs/metrics.md, "Start line").
private struct StartLinePage: View {
    let countdown: SessionController.Countdown
    @State private var startLine = StartLineController.shared
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced

    var body: some View {
        TimelineView(.periodic(from: .now, by: isLuminanceReduced ? 1 : 0.5)) { _ in
            ScrollView {
                StartLinePanel(
                    startLine: startLine, remaining: countdown.timer.remaining(at: SessionController.now),
                    display: UserSettings.display(for: .sailing), compact: true
                )
                .clearOfPageIndicator()
            }
        }
        .toolbar(.hidden, for: .navigationBar)
    }
}

private struct CountdownTimerPage: View {
    let controller: SessionController
    let countdown: SessionController.Countdown
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    /// Cancel was tapped: the question is open. The countdown keeps running under it.
    @State private var confirmCancel: CancelRequest?
    @State private var cancelSpan: ClosedRange<CGFloat>?

    private struct CancelRequest: Identifiable {
        /// Where Cancel was: the confirmation puts Keep Counting there.
        let opener: ClosedRange<CGFloat>?
        let id = UUID()
    }

    var body: some View {
        timerPage
            // Stopping the countdown leaves completed line marks intact. A
            // second tap from a wet finger lands on Keep Counting.
            .watchConfirmation(item: $confirmCancel) { request in
                // The time left, live, so the question never looks like a stopped clock.
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    let live = controller.countdown ?? countdown
                    let seconds = live.timer.displaySeconds(at: SessionController.now)
                    WatchConfirmation(
                        symbol: "xmark", title: "Stop timer?",
                        message: "\(Formatting.elapsed(Double(max(0, seconds)))) remaining",
                        confirm: .init(title: "Stop", id: "countdown.cancelConfirm"),
                        keep: .init(title: "Keep Counting", id: "countdown.cancelKeep"),
                        opener: request.opener,
                        onConfirm: {
                            confirmCancel = nil
                            // Only a countdown still running: once the session has started,
                            // cancelling would throw away the recording.
                            guard controller.countdown?.canStop(requestedID: countdown.id, at: SessionController.now) == true else { return }
                            controller.cancelCountdown()
                        },
                        onKeep: { confirmCancel = nil }, compactMessage: true)
                    // At zero the session starts under the question: close it. (Not on the
                    // page's disappearing: the cover itself can hide the page.)
                    .onChange(of: controller.countdown == nil || seconds <= 0, initial: true) { _, over in
                        if over { confirmCancel = nil }
                    }
                }
            }
    }

    private var timerPage: some View {
        TimelineView(.periodic(from: .now, by: isLuminanceReduced ? 1 : 0.25)) { _ in
            let now = SessionController.now
            let seconds = countdown.timer.displaySeconds(at: now)
            let fraction =
                countdown.timer.duration > 0 ? countdown.timer.remaining(at: now) / countdown.timer.duration : 0
            let isFinal = seconds <= 10
            VStack(spacing: 9) {
                ZStack {
                    Circle().stroke(Theme.lagoon.opacity(0.35), lineWidth: 6)
                    Circle()
                        .trim(from: 0, to: min(1, max(0, fraction)))
                        .stroke(
                            isFinal ? Theme.startWarning : Theme.brightPetrol, style: StrokeStyle(lineWidth: 6, lineCap: .round)
                        )
                        .rotationEffect(.degrees(-90))
                    VStack(spacing: 0) {
                        Text(Formatting.elapsed(Double(seconds)))
                            .font(.system(size: 42, weight: .semibold).monospacedDigit())
                            .foregroundStyle(isFinal ? Theme.startWarning : Theme.pearl)
                            .minimumScaleFactor(0.5)
                            .lineLimit(1)
                            .accessibilityLabel("\(seconds) seconds to start")
                            .accessibilityIdentifier("countdown.time")
                    }
                    .padding(.horizontal, 12)
                }
                // Small enough to leave the buttons their full height.
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("countdown.dial")
                .aspectRatio(1, contentMode: .fit)
                .frame(maxWidth: 110, maxHeight: 110)
                // Tapped with wet fingers at the gun: at least 44 pt tall, full width.
                HStack(spacing: 6) {
                    Button(role: .cancel) {
                        confirmCancel = CancelRequest(opener: cancelSpan)
                    } label: {
                        Image(systemName: "xmark").countdownButtonLabel()
                    }
                    .accessibilityLabel("Stop timer")
                    .accessibilityHint("Asks before stopping the countdown")
                    .accessibilityIdentifier("countdown.cancel")
                    .reportsOpenerSpan($cancelSpan)
                    if countdown.canSync {
                        Button {
                            controller.sync()
                        } label: {
                            Text("Sync").font(.footnote.weight(.semibold))
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                                .countdownButtonLabel()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(Theme.coral)
                        .foregroundStyle(Theme.deepSea)
                        .accessibilityHint("Rounds to the nearest minute")
                        .accessibilityIdentifier("countdown.sync")
                    }
                    Button {
                        controller.startNow()
                    } label: {
                        Text("Start").font(.footnote.weight(.semibold))
                            .lineLimit(1).minimumScaleFactor(0.75).countdownButtonLabel()
                    }
                    .foregroundStyle(Theme.pearl)
                    .accessibilityLabel("Start now")
                    .accessibilityIdentifier("countdown.startNow")
                }
                .buttonStyle(.glass)
                .controlSize(.regular)
                .dynamicTypeSize(...DynamicTypeSize.xxLarge)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // The question closes at zero, when the session starts under it.
            .onChange(of: seconds <= 0) { _, atZero in
                if atZero { confirmCancel = nil }
            }
        }
        .toolbar(.hidden, for: .navigationBar)
    }
}

/// App-wide items: permissions, delivery to the iPhone, version.
private struct WatchAboutView: View {
    let waiting: Int

    private var locationStatus: String {
        switch CLLocationManager().authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse: "Allowed"
        case .denied, .restricted: "Off"
        case .notDetermined: "Not asked"
        @unknown default: "Unknown"
        }
    }

    private var healthStatus: String {
        guard HKHealthStore.isHealthDataAvailable() else { return "Unavailable" }
        return switch HKHealthStore().authorizationStatus(for: HKObjectType.workoutType()) {
        case .sharingAuthorized: "Allowed"
        case .sharingDenied: "Off"
        case .notDetermined: "Not asked"
        @unknown default: "Unknown"
        }
    }

    var body: some View {
        List {
            Section {
                LabeledContent("Location", value: locationStatus)
                LabeledContent("Health", value: healthStatus)
            } header: {
                Text("Permissions")
            } footer: {
                Text("MadeGood asks the first time you start a session. Change access in the Settings app.")
            }
            Section("iPhone") {
                NavigationLink(value: WatchPage.transferDiagnostics) {
                    LabeledContent("Waiting to send", value: "\(waiting)")
                }
                .accessibilityIdentifier("about.transferDiagnostics")
                Text("Settings you change here or on iPhone stay in sync.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Section("About") {
                LabeledContent("Version", value: AppInfo.version)
                Text("Routes and charts are not for navigation.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle(AppInfo.name)
    }
}

// MARK: - Session

private struct SessionPages: View {
    let recorder: SessionRecorder
    let startedAt: Date
    let sport: Sport
    @State private var page: Page
    @State private var manOverboard = ManOverboard.shared
    @State private var startLine = StartLineController.shared
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    /// The turnaround alert's banner is up (the recorder plays its haptic and speech).
    @State private var turnBackBanner = false
    @State private var headingBackGuard: HeadingBackGuard?
    private let hero: LiveScreen

    // A swipe leaves the alert available on Launch for the rest of its lifetime.
    // Only a visible alert takes precedence over other pages' warnings.
    private var showingTurnaround: Bool { turnBackBanner && page == .launch }

    enum Page { case manOverboard, controls, metrics, strokes, speed, sailing, motorboat, map, launch, mark, route }

    init(recorder: SessionRecorder, startedAt: Date, sport: Sport) {
        self.recorder = recorder
        self.startedAt = startedAt
        self.sport = sport
        // Opens on the sport's first screen (its settings); the map has its own page.
        let first = UserSettings.settings(for: sport).firstScreen
        _page = State(initialValue: first == .map ? .map : .metrics)
        hero = first == .map ? .speed : first
    }

    var body: some View {
        TabView(selection: $page) {
            if manOverboard.isActive {
                ManOverboardPage(manOverboard: manOverboard, sport: sport).tag(Page.manOverboard)
            }
            ControlsPage(recorder: recorder) { page = .manOverboard }.tag(Page.controls)
            MetricsPage(recorder: recorder, startedAt: startedAt, sport: sport, hero: hero,
                        startWarning: manOverboard.isActive ? nil : startLine.warning,
                        failedPing: manOverboard.isActive ? nil : startLine.failedAtStart)
                .tag(Page.metrics)
            if sport.isPaddling {
                StrokesPage(recorder: recorder, startedAt: startedAt, sport: sport)
                    .tag(Page.strokes)
            }
            if UserSettings.profile(for: sport).tracksSpeedCategories {
                SpeedPage(recorder: recorder, sport: sport)
                    .tag(Page.speed)
            }
            if UserSettings.profile(for: sport).tracksSailing {
                SailingPage(recorder: recorder, sport: sport)
                    .tag(Page.sailing)
            }
            if sport == .motorboating {
                MotorboatPage(recorder: recorder, sport: sport)
                    .tag(Page.motorboat)
            }
            // Before the map: the safety aid is one swipe nearer than the display-only map.
            BackToLaunchPage(
                recorder: recorder, sport: sport,
                alert: turnBackBanner && !manOverboard.isActive ? .init(
                    headingBackReady: headingBackGuard == nil,
                    headingBack: {
                        guard headingBackGuard?.acceptsTap(at: .now) != false else { return }
                        recorder.headBackFromTurnaround()
                        turnBackBanner = false
                    },
                    later: {
                        recorder.dismissTurnaround()
                        turnBackBanner = false
                    }) : nil
            )
            .tag(Page.launch)
            // After back to launch, so the safety aid stays one swipe from the sailing page.
            if UserSettings.profile(for: sport).tracksSailing {
                WindwardMarkPage(recorder: recorder, sport: sport)
                    .tag(Page.mark)
            }
            #if MADEGOOD_VOYAGES
                // The route the iPhone is following (#381), while it is.
                if RouteGlanceModel.shared.glance != nil {
                    ScrollView { RouteGlanceView(model: .shared) }
                        .tag(Page.route)
                }
            #endif
            // The map can be the first page, several swipes from Pause: a button goes
            // straight to the controls.
            VStack(spacing: 0) {
                // A failed ping can coincide with the start check. Reserve room for the
                // map notice and Controls even when the warnings need to scroll.
                let showingWarning = WatchStartNotice.isShowing
                if showingWarning {
                    let warnings = WatchStartNotice(sport: sport, pageIsDimmed: isLuminanceReduced).clearOfPageIndicator()
                    ViewThatFits(in: .vertical) {
                        warnings.fixedSize(horizontal: false, vertical: true)
                        ScrollView { warnings }
                    }
                }
                MapPage(
                    points: recorder.trackPoints, manOverboard: manOverboard.mark,
                    showingWarning: showingWarning
                ) { page = .controls }
                .frame(minHeight: 94)
            }
            .tag(Page.map)
        }
        .tabViewStyle(.verticalPage)
        .background {
            if !isLuminanceReduced {
                // Keep even the lightest stop dark enough for the Low target's indigo fill.
                LinearGradient(
                    colors: [Theme.lagoon.opacity(0.24), Theme.deepSea.opacity(0.8), .black],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                )
                .background(.black)
                .ignoresSafeArea()
            }
        }
        .animation(.snappy, value: startLine.warning)
        .animation(.snappy, value: startLine.failedAtStart)
        // Distance alerts, run callouts, target cues and muted cues (docs/metrics.md, "On
        // screen"), never over the man-overboard page or the controls page: no banner may
        // cover the MOB button at any watch or text size. Their haptics still play there.
        // None under the turnaround alert's banner either.
        .modifier(
            LiveCueBanners(
                recorder: recorder, sport: sport, edge: .bottom,
                suppressed: manOverboard.isActive || page == .controls || showingTurnaround,
                // Only the reduced map viewport has no room for simultaneous feedback.
                obscured: page == .map && (startLine.warning != nil || startLine.failedAtStart != nil),
                drawsInline: [.metrics, .speed, .strokes, .map, .sailing, .mark, .launch].contains(page),
                showsTargetBadge: showsTargetBadge)
        )
        .animation(.snappy, value: turnBackBanner)
        // A new mark from anywhere (the controls or the Action button), including one that
        // replaces an earlier mark, shows the way back.
        .onChange(of: manOverboard.mark?.identity) { old, new in
            // Wait a turn: the page only exists once the mark has redrawn the pages.
            if let new, new != old { Task { @MainActor in page = .manOverboard } }
        }
        .onChange(of: manOverboard.awaitingFixSince) { _, pressed in
            if pressed != nil { Task { @MainActor in page = .manOverboard } }
        }
        // Man overboard by any path (the controls, the Action button, a mark from the phone)
        // closes the wind question, so it is not waiting on the Mark page afterwards.
        .onChange(of: manOverboard.isActive, initial: true) { _, active in
            if active { recorder.dismissWindPrompt() }
        }
        #if DEBUG
            // A man-overboard press arriving while the wind is asked, as from the Action
            // button, for the UI test that it closes the question.
            .onChange(of: recorder.windPrompt?.id) { _, asked in
                guard asked != nil, ProcessInfo.processInfo.arguments.contains("-uiTestManOverboardWhenAskedForWind")
                else { return }
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(2))
                    _ = SessionController.shared.markManOverboard()
                }
            }
            // And one while a ping is still averaging, which finishes after it.
            .onChange(of: recorder.markStatus.isPinging) { _, pinging in
                guard pinging, ProcessInfo.processInfo.arguments.contains("-uiTestManOverboardWhilePinging")
                else { return }
                _ = SessionController.shared.markManOverboard()
            }
        #endif
        .onChange(of: recorder.distanceAlert) { _, alert in
            SessionRecorder.DistanceAlertEvent.changed(to: alert)
        }
        // Each turnaround alert: the banner for 30 s, and the way back, unless a
        // man-overboard mark is showing its own (the recorder holds alerts back during one).
        .onChange(of: recorder.turnaroundAlerts) { old, new in
            guard let new, new > (old ?? 0), !manOverboard.isActive else { return }
            headingBackGuard = HeadingBackGuard(presentedAt: .now)
            turnBackBanner = true
            page = .launch
        }
        .onChange(of: manOverboard.isActive) { _, active in
            if active { turnBackBanner = false }
        }
        // "Heading back" from a mirroring iPhone closes the banner here too.
        .onChange(of: recorder.turnaroundHeadedBack) { _, headedBack in
            if headedBack { turnBackBanner = false }
        }
        // Arm once per alert, independently of swipes away from and back to Launch.
        .task(id: headingBackGuard) {
            guard let pending = headingBackGuard else { return }
            do { try await Task.sleep(until: pending.readyAt, clock: .continuous) } catch { return }
            if headingBackGuard == pending { headingBackGuard = nil }
        }
        .task(id: turnBackBanner) {
            guard turnBackBanner else { return }
            try? await Task.sleep(for: .seconds(30))
            if !Task.isCancelled { turnBackBanner = false }
        }
    }

    /// Whether the page on screen shows `metric`'s target badge, so a target cue needs no
    /// banner: the strokes page has the stroke rate's, and the speed's except in always-on;
    /// the metrics page has the speed's.
    private func showsTargetBadge(_ metric: LiveTargets.Metric) -> Bool {
        switch (metric, page) {
        case (.strokeRate, .strokes): true
        case (.speed, .metrics): true
        case (.speed, .strokes): !isLuminanceReduced
        default: false
        }
    }
}

private struct MetricsPage: View {
    @State private var showingExtras = false
    @Environment(\.inlineCue) private var cue
    let recorder: SessionRecorder
    let startedAt: Date
    let sport: Sport
    /// The metric shown large (the sport's first screen).
    let hero: LiveScreen
    let startWarning: OCSWarning?
    let failedPing: StartLineEnd?
    @State private var store = SettingsStore.shared
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .largeTitle) private var heroSize = HeroNumber.size
    @ScaledMetric(relativeTo: .title3) private var rowSize = HeroNumber.rowSize

    var body: some View {
        let display = UserSettings.display(for: sport)
        let metrics = recorder.metrics
        let largeText = dynamicTypeSize.isAccessibilitySize
        // Always-on updates about once a minute, so seconds would just be wrong.
        TimelineView(.periodic(from: startedAt, by: isLuminanceReduced ? 60 : 1)) { context in
            let elapsed = context.date.timeIntervalSince(startedAt)
            let zone = currentZone(metrics: metrics, elapsed: elapsed)
            let time = isLuminanceReduced ? Formatting.duration(elapsed) : Formatting.elapsed(elapsed)
            // The speed target's state, in the header line so the hero keeps its width.
            let heroTarget = hero == .speed || hero == .map ? recorder.targetZones.speed : nil
            let content = VStack(alignment: .leading, spacing: 2) {
                HStack {
                    SportIcon(sport: sport, size: 18, labeled: true)
                    // The big number's name, unless a pause, a lap or the speed target
                    // needs the space. At the largest sizes, where the time needs this line,
                    // each gets a line below.
                    if !largeText { statusOrTitle(metrics: metrics, showsTitle: true, target: heroTarget) }
                    LiveCueStatus(recorder: recorder)
                    Spacer(minLength: 4)
                    if hero != .time {
                        Text(time).monospacedDigit().foregroundStyle(Theme.Metric.time).layoutPriority(1)
                    }
                }
                .font(.footnote.weight(.medium))
                .lineLimit(1)
                if largeText {
                    Group {
                        heroTitle
                        statusOrTitle(metrics: metrics, showsTitle: false, target: heroTarget)
                    }
                    .font(.footnote.weight(.medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                }
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    let value = heroValue(display: display, metrics: metrics, time: time)
                    HeroValueText.text(value, splitsUnit: hero != .time && !heroValueIsFixed, unitSize: rowSize)
                        .heroNumber(size: heroSize, rowSize: rowSize)
                        // One reading for VoiceOver and the UI tests: "9.0 km/h".
                        .accessibilityLabel(value)
                        .accessibilityHint(hero.title)
                        // The target is spoken with the speed, as on the iPhone.
                        .accessibilityValue(heroTarget?.spokenTitle ?? "")
                        .accessibilityIdentifier("metric.\(hero.rawValue)")
                    if hero == .heartRate, let zone { zoneLabel(zone) }
                }
                // Keep the first glance to two supporting readings. A cue or warning
                // always restores the main readings before taking its own space.
                if startWarning != nil || failedPing != nil {
                    WatchStartNotice(sport: sport, pageIsDimmed: isLuminanceReduced)
                    if cue == nil, let first = supporting.first {
                        supportingRow(first, display: display, metrics: metrics, zone: zone)
                    }
                } else if showingExtras && !isLuminanceReduced && cue == nil {
                    MiniReadings(
                        items: extras(display: display, metrics: metrics, zone: zone),
                        accessibilityIdentifier: "metrics.extras")
                } else if !largeText || cue == nil {
                    // At accessibility sizes, put a short-lived cue directly under the hero.
                    ForEach(supporting, id: \.self) { reading in
                        supportingRow(reading, display: display, metrics: metrics, zone: zone)
                    }
                }
                if let cue {
                    cue.card.frame(maxWidth: .infinity)
                } else if hero != .heartRate, !isLuminanceReduced, startWarning == nil, failedPing == nil {
                    Button {
                        showingExtras.toggle()
                    } label: {
                        Label(showingExtras ? "Main stats" : "More stats", systemImage: "arrow.left.arrow.right")
                            .font(.footnote.weight(.medium))
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.brightPetrol)
                    .accessibilityIdentifier("metrics.switch")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // The elapsed time sits top right, where the page dots are.
            .clearOfPageIndicator()
            // Larger values where the watch has the room, as it has below these rows; at
            // the largest sizes the hero and the first rows fill the page and the rest
            // scroll.
            FittingRows(content: content)
        }
    }

    /// The readings under the hero at full size: two, none of them the hero.
    private enum Supporting: Hashable { case speed, distance, heartRate }

    private var supporting: [Supporting] {
        let all: [Supporting] = switch hero {
        case .speed, .map: [.distance, .heartRate]
        case .distance: [.speed, .heartRate]
        case .time, .heartRate: [.speed, .distance]
        }
        // Always-on keeps the rows it always had: no heart rate.
        return isLuminanceReduced ? all.filter { $0 != .heartRate } : all
    }

    @ViewBuilder
    private func supportingRow(
        _ reading: Supporting, display: LiveDisplay, metrics: LiveMetrics?, zone: HeartRateZones.Zone?
    ) -> some View {
        switch reading {
        case .speed:
            Field(
                label: "Speed", value: display.speed(metrics?.speed), color: Theme.Metric.speed,
                target: recorder.targetZones.speed, namesItself: sport.isPaddling)
        case .distance:
            Field(label: "Distance", value: display.distance(metrics?.distance ?? 0), color: Theme.Metric.distance)
        case .heartRate:
            HStack(spacing: 4) {
                Field(label: "HR", value: LiveDisplay.heartRate(metrics?.heartRate), color: Theme.Metric.heartRate)
                if let zone { zoneLabel(zone) }
            }
        }
    }

    /// The other readings, small: the average and the 10 s best speed (on the speed bests
    /// page instead where the sport has one), and the heart rate when it isn't a row. Speeds
    /// carry their unit even before there is a value, so "–" never reads as a bare number.
    private func extras(display: LiveDisplay, metrics: LiveMetrics?, zone: HeartRateZones.Zone?) -> [MiniReadings.Item] {
        var items = [
            MiniReadings.Item(
                id: "Avg", title: "Avg speed", value: MiniReadings.speed(metrics?.averageSpeed, display: display))
        ]
        // A speed best belongs with the speed hero.
        if !UserSettings.profile(for: sport).tracksSpeedCategories, hero == .speed {
            items.append(
                MiniReadings.Item(
                    id: "Max 10 s", title: "Max 10 s",
                    value: MiniReadings.speed(metrics?.maxSpeed10s, display: display)))
        }
        if !supporting.contains(.heartRate) {
            let rate = LiveDisplay.heartRate(metrics?.heartRate)
            items.append(
                MiniReadings.Item(
                    id: "HR", title: "HR", value: zone.map { "\(rate) Z\($0.rawValue)" } ?? rate))
        }
        return items
    }

    /// A debug-build fixed hero value for UI tests, drawn as given.
    private var heroValueIsFixed: Bool {
        #if DEBUG
            UserDefaults.standard.string(forKey: "uiTestHeroValue") != nil
        #else
            false
        #endif
    }

    /// A pause; else the speed target's state, after the lap or (when `showsTitle`) the
    /// big number's name where they fit; else the lap or the name.
    @ViewBuilder
    private func statusOrTitle(metrics: LiveMetrics?, showsTitle: Bool, target: TargetZone?) -> some View {
        let lap = LiveDisplay.lapLabel(metrics)
        if let state = metrics?.pauseState, let label = LiveDisplay.pauseLabel(state) {
            Text(label).foregroundStyle(.yellow)
                .accessibilityIdentifier("pauseBadge")
        } else if let target {
            // The word where it fits, else the glyph alone. The lap keeps its place; the
            // name gives way to the word. The hero speaks the state with its value, so the
            // badge is hidden.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 4) {
                    lapOrTitle(lap, showsTitle: showsTitle)
                    TargetBadge(zone: target).accessibilityHidden(true)
                }
                if lap == nil {
                    TargetBadge(zone: target).accessibilityHidden(true)
                }
                HStack(spacing: 4) {
                    lapOrTitle(lap, showsTitle: showsTitle)
                    TargetBadge(zone: target, size: .compact).accessibilityHidden(true)
                }
                TargetBadge(zone: target, size: .compact).accessibilityHidden(true)
            }
        } else {
            lapOrTitle(lap, showsTitle: showsTitle)
        }
    }

    @ViewBuilder
    private func lapOrTitle(_ lap: String?, showsTitle: Bool) -> some View {
        if let lap {
            lapText(lap)
        } else if showsTitle {
            heroTitle
        }
    }

    private func lapText(_ lap: String) -> some View {
        Text(lap).foregroundStyle(Theme.brightPetrol)
            .accessibilityIdentifier("metric.lap")
    }

    /// The big number's name in its color.
    private var heroTitle: some View {
        Text(hero.title).foregroundStyle(heroColor).accessibilityIdentifier("metric.title")
    }

    private var heroColor: Color {
        switch hero {
        case .speed, .map: Theme.Metric.speed
        case .distance: Theme.Metric.distance
        case .time: Theme.Metric.time
        case .heartRate: Theme.Metric.heartRate
        }
    }

    private func currentZone(metrics: LiveMetrics?, elapsed: Double) -> HeartRateZones.Zone? {
        guard let metrics, metrics.pauseState == .moving, let bpm = metrics.heartRate,
            let sampleTime = metrics.heartRateTime,
            max(elapsed, metrics.elapsed) - sampleTime <= HeartRateZones.maximumSampleGap
        else { return nil }
        return store.heartRateZones.zone(for: bpm)
    }

    private func zoneLabel(_ zone: HeartRateZones.Zone) -> some View {
        Text("Z\(zone.rawValue)")
            .font(.caption)
            .foregroundStyle(Theme.Metric.heartRate)
            .fixedSize()
            .accessibilityLabel("Heart rate zone \(zone.rawValue)")
    }

    private func heroValue(display: LiveDisplay, metrics: LiveMetrics?, time: String) -> String {
        #if DEBUG
            // A fixed value for UI tests of a value too wide for one line (a long always-on time).
            if let value = UserDefaults.standard.string(forKey: "uiTestHeroValue") { return value }
        #endif
        return switch hero {
        case .speed, .map: MiniReadings.speed(metrics?.speed, display: display)
        case .distance: display.distance(metrics?.distance ?? 0)
        case .time: time
        case .heartRate: LiveDisplay.heartRate(metrics?.heartRate)
        }
    }
}

/// The paddling sport page (PLAN §6): stroke rate large, then strokes and distance per stroke.
private struct StrokesPage: View {
    @Environment(\.inlineCue) private var cue
    let recorder: SessionRecorder
    let startedAt: Date
    let sport: Sport
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .largeTitle) private var heroSize = HeroNumber.size
    @ScaledMetric(relativeTo: .title3) private var rowSize = HeroNumber.rowSize

    var body: some View {
        let display = UserSettings.display(for: sport)
        let metrics = recorder.metrics
        let strokes = recorder.strokes
        let largeText = dynamicTypeSize.isAccessibilitySize
        TimelineView(.periodic(from: startedAt, by: isLuminanceReduced ? 60 : 1)) { context in
            let elapsed = context.date.timeIntervalSince(startedAt)
            let content = VStack(alignment: .leading, spacing: 2) {
                HStack {
                    SportIcon(sport: sport, size: 18, labeled: true)
                    if !largeText { strokeRateTitle(metrics) }
                    LiveCueStatus(recorder: recorder)
                    Spacer(minLength: 4)
                    Text(isLuminanceReduced ? Formatting.duration(elapsed) : Formatting.elapsed(elapsed))
                        .monospacedDigit()
                        .foregroundStyle(Theme.Metric.time)
                        .layoutPriority(1)
                }
                .font(.footnote.weight(.medium))
                .lineLimit(1)
                // At the largest sizes the title takes a line of its own.
                if largeText {
                    strokeRateTitle(metrics).font(.footnote.weight(.medium)).lineLimit(1)
                }
                let target = recorder.targetZones.strokeRate
                let rate = HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(strokes?.strokeRate.map { "\(Int($0.rounded()))" } ?? "–")
                        .heroNumber(size: heroSize, rowSize: rowSize)
                    Text("spm").font(.system(size: rowSize, weight: .semibold)).foregroundStyle(.secondary)
                }
                // The target state beside the rate, or below it when the line is full
                // (large text sizes).
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        rate
                        if let target { TargetBadge(zone: target) }
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        rate
                        if let target { TargetBadge(zone: target) }
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Stroke rate")
                .accessibilityValue(
                    (strokes?.strokeRate.map { "\(Int($0.rounded())) strokes per minute" } ?? "Unavailable")
                        + (target.map { ", \($0.spokenTitle)" } ?? "")
                )
                .accessibilityIdentifier("metric.strokeRate")
                if !largeText || cue == nil {
                    Field(label: "Strokes", value: LiveDisplay.strokeCount(strokes?.strokeCount))
                    Field(
                        label: "Per stroke",
                        value: display.distancePerStroke(distance: metrics?.distance ?? 0, strokes: strokes?.strokeCount),
                        color: Theme.Metric.distance)
                }
                if let cue {
                    cue.card.frame(maxWidth: .infinity)
                } else if !isLuminanceReduced {
                    Field(
                        label: "Speed", value: display.speed(metrics?.speed), color: Theme.Metric.speed,
                        target: recorder.targetZones.speed, namesItself: true)
                    if let switches = strokes?.sideSwitches, sport != .kayak {
                        Field(label: "Switches", value: "\(switches)")
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .clearOfPageIndicator()
            FittingRows(content: content)
        }
    }

    /// "Paused" while paused, as on the speed page, so the target badge that goes with
    /// the pause has a visible reason; else the page's name.
    @ViewBuilder
    private func strokeRateTitle(_ metrics: LiveMetrics?) -> some View {
        if let state = metrics?.pauseState, let label = LiveDisplay.pauseLabel(state) {
            Text(label).foregroundStyle(.yellow)
                .accessibilityIdentifier("strokes.pauseBadge")
        } else {
            Text("Stroke rate").foregroundStyle(Theme.brightPetrol).accessibilityHidden(true)
        }
    }
}

/// The hero's text: the number at the hero size and its unit smaller, so the number owns
/// the wrist ("9.0" large, "km/h" at the rows' size).
private enum HeroValueText {
    /// "9.0 km/h" as the number and its unit; no unit for a value without one ("0:24", "–").
    static func parts(_ value: String) -> (number: String, unit: String?) {
        guard let space = value.lastIndex(of: " ") else { return (value, nil) }
        let number = value[..<space]
        let unit = value[value.index(after: space)...]
        guard !unit.isEmpty, !unit.contains(where: \.isNumber), (number == "–" || number.contains(where: \.isNumber)) else {
            return (value, nil)
        }
        return (String(number), String(unit))
    }

    static func text(_ value: String, splitsUnit: Bool, unitSize: CGFloat) -> Text {
        let parts = parts(value)
        guard splitsUnit, let unit = parts.unit else { return Text(verbatim: value) }
        // The unit's own font wins over the hero font applied to the whole line.
        let unitText = Text(verbatim: unit)
            .font(.system(size: unitSize, weight: .semibold))
            .foregroundStyle(.secondary)
        return Text("\(Text(verbatim: parts.number)) \(unitText)")
    }
}

/// The smaller readings under a metrics page's supporting rows: one short line each, the
/// name in secondary text and the value with its unit. Each is one VoiceOver element,
/// `field.<id>`, as a `Field` is.
private struct MiniReadings: View {
    struct Item: Identifiable {
        /// The identifier suffix (`field.<id>`), kept from the rows these replace.
        let id: String
        let title: String
        let value: String
    }

    let items: [Item]
    let accessibilityIdentifier: String

    /// A speed, or a dash with the unit while there is none yet.
    static func speed(_ metresPerSecond: Double?, display: LiveDisplay) -> String {
        metresPerSecond == nil ? "– \(display.speed.symbol)" : display.speed(metresPerSecond)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(items) { item in
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(item.title).foregroundStyle(.secondary).lineLimit(1)
                    Spacer(minLength: 4)
                    Text(item.value)
                        .monospacedDigit()
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .layoutPriority(1)
                }
                .font(.footnote.weight(.medium))
                .accessibilityElement(children: .ignore)
                .accessibilityAddTraits(.isStaticText)
                .accessibilityLabel(item.title)
                .accessibilityValue(item.value)
                .accessibilityIdentifier("field.\(item.id)")
            }
        }
        .padding(.top, 1)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(accessibilityIdentifier)
    }
}

/// The big number at the top of a metrics page. It scales with the text size and never
/// gets smaller than the rows below it, so it stays the page's hero at the largest sizes.
private enum HeroNumber {
    /// Points at the default text size.
    static let size: CGFloat = 40
    /// The rows' largest value font (`.title3`) at the default text size, in points
    /// (approximate: watchOS sizes its text styles by case size).
    static let rowSize: CGFloat = 20
}

extension Text {
    /// The hero number: `size` points, or smaller steps down to a fifth larger than
    /// `rowSize` to fit the line. A value still too wide there (a long time in always-on,
    /// "20 h 59 min") wraps between words, and as a last resort shrinks, rather than lose
    /// its end.
    fileprivate func heroNumber(size: CGFloat, rowSize: CGFloat) -> some View {
        let floor = rowSize * 1.2
        // Keep the first row in view while preserving the hierarchy at the largest sizes.
        let size = max(floor, min(42, max(size, rowSize * 1.6)))
        return ViewThatFits(in: .horizontal) {
            heroLine(size)
            heroLine(max(floor, size * 0.85))
            heroLine(max(floor, size * 0.72))
            heroLine(floor)
            heroFont(floor).lineLimit(2).minimumScaleFactor(0.5)
        }
    }

    private func heroLine(_ size: CGFloat) -> some View {
        heroFont(size).lineLimit(1)
    }

    private func heroFont(_ size: CGFloat) -> Text {
        font(.system(size: size, weight: .semibold).monospacedDigit())
    }
}

/// A metrics page's rows: with larger values where the watch has the room, as it has
/// below them; at the regular size where that fits; otherwise (at the largest text sizes)
/// scrolling, with the hero and the first rows on screen and the rest below.
private struct FittingRows<Content: View>: View {
    let content: Content

    var body: some View {
        ViewThatFits(in: .vertical) {
            content.environment(\.largeFieldValues, true)
            content
            ScrollView { content }
                .accessibilityIdentifier("metrics.scroll")
        }
    }
}

/// Windsurfing: the speedsurfing categories (docs/metrics.md), two columns so all eight
/// fit at default size. Larger text can scroll from the top of the grid.
private struct SpeedPage: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.inlineCue) private var cue
    let recorder: SessionRecorder
    let sport: Sport
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced

    private func largeResult(_ row: SpeedCategoryReadings.Row, display: LiveDisplay) -> some View {
        HeroValueText.text(display.speed(row.value), splitsUnit: true, unitSize: 15)
            .font(.system(.headline, weight: .bold).monospacedDigit())
            .foregroundStyle(isLuminanceReduced || row.value == nil ? .secondary : .primary)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
    }

    var body: some View {
        let display = UserSettings.display(for: sport)
        let categories = recorder.metrics?.speedCategories ?? SpeedCategories()
        let rows = SpeedCategoryReadings(categories).liveRows
        // The last run is already in the header. Preserve any extra muted-cue explanation.
        let showCue = cue != nil && (cue?.kind != .run || cue?.note != nil)
        let height = WKInterfaceDevice.current().screenBounds.height
        let small = height <= 200
        let valueSize: CGFloat = small ? 16 : (height <= 230 ? 18 : 22)
        let grid = VStack(alignment: .leading, spacing: height <= 230 ? 1 : 4) {
            let header = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
                : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 4))
            // At accessibility sizes a temporary cue borrows the header, keeping the first speed in place.
            let replacesHeader = typeSize.isAccessibilitySize && showCue
            ZStack(alignment: .leading) {
                header {
                    let best = recorder.runCallout?.callouts.last?.isNewBest == true
                    HStack(spacing: 3) {
                        if best {
                            Image(systemName: "trophy.fill").font(.system(size: 13))
                        }
                        if !best || typeSize.isAccessibilitySize {
                            Text(recorder.runCallout == nil ? "Speed bests" : "Bests")
                        }
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Speed bests")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Theme.Metric.speed)
                    .layoutPriority(1)
                    .accessibilityIdentifier("page.speed")
                    if let run = LastRunText(recorder.runCallout, display: display) {
                        if !typeSize.isAccessibilitySize { Spacer(minLength: 2) }
                        Text(run.short)
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.primary)
                            .accessibilityElement(children: .ignore)
                            .lineLimit(1)
                            .minimumScaleFactor(typeSize.isAccessibilitySize ? 0.75 : 0.6)
                            .accessibilityLabel(best ? "New best. " + run.spoken : run.spoken)
                            .padding(.trailing, 6)
                            .accessibilityIdentifier("live.lastRun")
                    }
                }
                .opacity(replacesHeader ? 0 : 1)
                .accessibilityHidden(replacesHeader)
                if replacesHeader, let cue { cue.card.frame(maxWidth: .infinity) }
            }
            .frame(minHeight: typeSize.isAccessibilitySize ? 56 : nil, alignment: .leading)
            if typeSize.isAccessibilitySize {
                ForEach(rows) { row in
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text(row.shortTitle).font(.caption2).foregroundStyle(.secondary).fixedSize()
                            Spacer(minLength: 0)
                            largeResult(row, display: display).fixedSize()
                        }
                        VStack(alignment: .leading, spacing: 0) {
                            Text(row.shortTitle).font(.caption2).foregroundStyle(.secondary)
                            largeResult(row, display: display)
                        }
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(row.title)
                    .accessibilityValue(display.speed(row.value))
                    .accessibilityIdentifier(row.id)
                }
            } else {
                // Append a cue after up to three rows, replacing the fourth if present.
                let rowCount = (rows.count + 1) / 2
                ForEach(0..<(showCue ? min(3, rowCount) : rowCount), id: \.self) { line in
                    HStack(alignment: .top, spacing: 8) {
                        ForEach(rows[(line * 2)..<min(rows.count, line * 2 + 2)]) { row in
                            VStack(alignment: .leading, spacing: small ? -4 : -2) {
                                Text(row.shortTitle)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                Text(display.speed(row.value))
                                    .font(.system(size: valueSize, weight: .semibold).monospacedDigit())
                                    .foregroundStyle(isLuminanceReduced || row.value == nil ? .secondary : .primary)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.7)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(row.title)
                            .accessibilityValue(display.speed(row.value))
                            .accessibilityIdentifier(row.id)
                        }
                    }
                }
            }
            if !typeSize.isAccessibilitySize, showCue, let cue {
                cue.card.frame(maxWidth: .infinity)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .clearOfPageIndicator()
        // A tall grid must scroll from the safe top edge, not center under the clock.
        ViewThatFits(in: .vertical) {
            grid.fixedSize(horizontal: false, vertical: true)
            ScrollView { grid }
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }
}

/// The sailing sport page (PLAN §6): VMG large, heading, the wind arrow once the track
/// gives an estimate, and the maneuver count (docs/metrics.md, "Sailing wind and VMG").
/// Until there is an estimate, a note in place of VMG says when it comes.
private struct SailingPage: View {
    @Environment(\.inlineCue) private var cue
    let recorder: SessionRecorder
    let sport: Sport
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    @ScaledMetric(relativeTo: .largeTitle) private var heroSize = HeroNumber.size * 0.9
    @ScaledMetric(relativeTo: .title3) private var rowSize = HeroNumber.rowSize

    var body: some View {
        let display = UserSettings.display(for: sport)
        let metrics = recorder.metrics
        let sailing = metrics?.sailing.map(SailingReadings.init)
        let content = VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Sailing")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Theme.brightPetrol)
                        .accessibilityIdentifier("page.sailing")
                    Text(sailing?.vmgTitle ?? "VMG")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(Theme.Metric.speed)
                }
                Spacer()
                if let wind = sailing?.windFrom {
                    WindArrow(windFrom: wind, course: metrics?.course, resolved: sailing?.resolved ?? false, size: 40)
                        .opacity(isLuminanceReduced ? 0.6 : 1)
                }
            }
            if sailing?.windFrom == nil { WatchStartNotice(sport: sport, pageIsDimmed: isLuminanceReduced) }
            if let cue, sailing?.windFrom == nil {
                cue.card
            } else if sailing?.windFrom == nil {
                // An empty state rather than a lone dash: VMG needs the wind.
                Label {
                    Text("Sail both tacks to estimate wind.")
                } icon: {
                    Image(systemName: "wind")
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 2)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("sailing.empty")
            } else {
                Text(display.vmg(sailing?.vmg))
                    .heroNumber(size: heroSize, rowSize: rowSize)
                    .accessibilityLabel(sailing?.vmgTitle ?? "VMG")
                    .accessibilityValue(sailing?.vmg == nil ? "Unavailable" : display.vmg(sailing?.vmg))
                    .accessibilityIdentifier("metric.vmg")
            }
            if sailing?.windFrom != nil {
                WatchStartNotice(sport: sport, pageIsDimmed: isLuminanceReduced)
                if let cue { cue.card }
            }
            Field(label: "Heading", value: LiveDisplay.course(metrics?.course))
            if let sailing, sailing.windFrom != nil {
                Field(label: sailing.windTitle, value: sailing.windText)
            }
            ForEach(sailing?.maneuverRows ?? [("maneuvers", "Tacks/gybes", 0)], id: \.id) { row in
                Field(label: row.title, value: "\(row.count)")
            }
            if !isLuminanceReduced, let sailing, sailing.trueWindAngle != nil {
                Field(label: sailing.angleTitle, value: sailing.angleText)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("sailing.content")
        // The wind dial sits top right, where the page dots are.
        .clearOfPageIndicator()
        // At the largest text sizes the rows scroll below VMG.
        ViewThatFits(in: .vertical) {
            content
            ScrollView { content }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// The motorboat trip page (docs/metrics.md, "Motorboating"): this trip's distance,
/// engine time and the fuel estimate from the burn rates synced from the iPhone, so a
/// watch on its own shows them too. The log total needs the iPhone's library, so it is
/// shown there only.
private struct MotorboatPage: View {
    let recorder: SessionRecorder
    let sport: Sport
    @State private var store = SettingsStore.shared

    var body: some View {
        let display = UserSettings.display(for: sport)
        let metrics = recorder.metrics
        let settings = store[sport]
        let estimate = metrics.flatMap { settings.fuelModel?.estimate($0) }
        VStack(alignment: .leading, spacing: 2) {
            Text("Trip log")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Theme.brightPetrol)
                .accessibilityIdentifier("page.motorboat")
            Text(display.distance(metrics?.distance ?? 0))
                .font(.system(size: 36, weight: .semibold).monospacedDigit())
                .minimumScaleFactor(0.6)
                .lineLimit(1)
                .accessibilityLabel("Trip")
                .accessibilityIdentifier("metric.trip")
            Field(label: "Engine", value: metrics.map { Formatting.elapsed($0.underWayTime) } ?? "–")
            Field(
                label: "Fuel (est.)",
                value: settings.fuelModel == nil ? "–" : MotorboatFuelText.text(estimate, unit: settings.fuelUnit))
            Text(settings.fuelModel == nil ? "Set a burn rate on iPhone" : "Estimate, not a measurement")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("motorboat.content")
        .clearOfPageIndicator()
    }
}

/// The fuel estimate's text on the watch, in the user's volume unit.
enum MotorboatFuelText {
    static func text(_ estimate: FuelEstimate?, unit: VolumeUnit) -> String {
        estimate.map { unit.display($0.litres).text } ?? "–"
    }
}

/// A label and its value on one line. A metric's label takes its color (Theme.Metric);
/// others stay gray.
private struct Field: View {
    let label: String
    let value: String
    var color: Color?
    /// A paddling target's state: the glyph after the label, or the badge on a line of its
    /// own where the row has no room for it. The value never gives way to it.
    var target: TargetZone?
    /// One VoiceOver element named by the label, as with a target, in every state: before
    /// the target settles, while paused, and with no target set.
    var namesItself = false
    @Environment(\.largeFieldValues) private var large

    var body: some View {
        if let target {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    labelText
                    TargetBadge(zone: target, size: .compact)
                    Spacer(minLength: 2)
                    valueText
                }
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        labelText
                        Spacer(minLength: 4)
                        valueText
                    }
                    TargetBadge(zone: target)
                }
                // The largest sizes: the label and the glyph over the value, so neither
                // the name nor the number is cut.
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        labelText
                        TargetBadge(zone: target, size: .compact)
                    }
                    valueText.frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
            .oneElement(label: label, value: "\(value), \(target.spokenTitle)")
        } else if namesItself {
            HStack(alignment: .firstTextBaseline) {
                Text(label).foregroundStyle(color ?? .secondary)
                Spacer()
                valueStyle(Text(value))
            }
            .oneElement(label: label, value: value)
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline) {
                    labelText.fixedSize()
                    Spacer(minLength: 2)
                    valueStyle(Text(value)).fixedSize().accessibilityIdentifier("field.\(label)")
                }
                VStack(alignment: .leading, spacing: 0) {
                    labelText
                    valueStyle(Text(value)).accessibilityIdentifier("field.\(label)")
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
            .font(.body)
        }
    }

    /// With a target, the label keeps to one line and the value has the first claim on
    /// the width.
    private var labelText: some View {
        Text(label).foregroundStyle(color ?? .secondary).lineLimit(1)
    }

    private var valueText: some View {
        valueStyle(Text(value)).layoutPriority(1)
    }

    private func valueStyle(_ text: Text) -> some View {
        text
            .font(large ? .title3 : .body)
            .fontWeight(large ? .semibold : .medium)
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.7)
    }
}

extension View {
    /// A `Field` as one element, so VoiceOver names the metric with its value (and target
    /// state), as the stroke rate and the iPhone do. Its identifier is `field.<label>`.
    fileprivate func oneElement(label: String, value: String) -> some View {
        font(.body)
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isStaticText)
            .accessibilityLabel(label)
            .accessibilityValue(value)
            .accessibilityIdentifier("field.\(label)")
    }

    /// `-uiTestAlwaysOn` (debug builds) draws the session pages as in always on, which UI
    /// tests can't enter: the environment value only, not the system's dimming.
    @ViewBuilder
    fileprivate func uiTestAlwaysOn() -> some View {
        #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-uiTestAlwaysOn") {
                environment(\.isLuminanceReduced, true)
            } else {
                self
            }
        #else
            self
        #endif
    }
}

extension EnvironmentValues {
    /// Session pages with room to spare show their rows' values larger.
    @Entry fileprivate var largeFieldValues = false
}

/// Part of each sailing page's content, so the close target never floats over guidance.
struct WatchStartNotice: View {
    static var isShowing: Bool {
        let line = StartLineController.shared
        return !ManOverboard.shared.isActive && (line.warning != nil || line.failedAtStart != nil)
    }

    let sport: Sport
    var includesCue = false
    // A scrolling page can report reduced luminance before its lower rows do.
    let pageIsDimmed: Bool
    @Environment(\.isLuminanceReduced) private var reduced
    @Environment(\.inlineCue) private var cue

    var body: some View {
        let line = StartLineController.shared
        if !ManOverboard.shared.isActive {
            if let warning = line.warning {
                OCSBanner(
                    warning: warning, display: UserSettings.display(for: sport), compact: true,
                    reduced: pageIsDimmed || reduced, failedPing: line.failedAtStart, dismiss: line.dismissStartBanner)
            } else if let failed = line.failedAtStart {
                PingFailedBanner(end: failed, compact: true, reduced: pageIsDimmed || reduced) {
                    line.dismissFailedAtStart()
                }
            }
            if includesCue, let cue {
                if Self.isShowing, cue.kind == .distanceAlert, cue.note == nil {
                    // Leave the estimate visible below the start check and milestone.
                    HStack(spacing: 3) {
                        Image(systemName: cue.systemImage).font(.system(size: 10))
                        Text(cue.text)
                    }
                    .font(.caption2.bold().monospacedDigit())
                    .foregroundStyle(pageIsDimmed || reduced ? Color.secondary : Theme.brightPetrol)
                    .accessibilityElement(children: .ignore)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .accessibilityLabel(cue.accessibilityLabel)
                    .accessibilityIdentifier(cue.accessibilityIdentifier)
                } else {
                    cue.card
                }
            }
        }
    }
}

private extension StartLineController {
    /// On Watch a failed ping and the start check share one close button.
    func dismissStartBanner() {
        dismissFailedAtStart()
        dismissWarning()
    }
}

private struct MapPage: View {
    @Environment(\.inlineCue) private var cue
    let points: [SessionRecorder.TrackPoint]
    let manOverboard: ManOverboard.Mark?
    let showingWarning: Bool
    let showControls: () -> Void

    var body: some View {
        let coordinates = points.map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) }
        // Display only: an interactive map takes the swipes and the Digital Crown, which
        // trapped the user on this page. Let MapKit fit the track and its endpoints.
        Map(initialPosition: .automatic, interactionModes: []) {
            if let start = coordinates.first, let latest = coordinates.last, coordinates.count > 1 {
                MapPolyline(coordinates: coordinates).stroke(Theme.brightPetrol, lineWidth: 3)
                // In the narrow warning viewport a short stem points to the precise start.
                Annotation("Start", coordinate: start, anchor: showingWarning ? .bottom : .center) {
                    VStack(spacing: 0) {
                        Image(systemName: "house.fill").font(.caption2)
                            .foregroundStyle(Theme.pearl)
                            .padding(3).background(Theme.deepSea, in: .circle)
                            .accessibilityLabel("Start position")
                            .accessibilityIdentifier("map.start")
                        if showingWarning {
                            Rectangle().fill(Theme.pearl).frame(width: 2, height: 7)
                                .accessibilityHidden(true)
                        }
                    }
                }
                .annotationTitles(.hidden)
                Annotation("Latest position", coordinate: latest) {
                    Circle().fill(Theme.coral).frame(width: 10, height: 10)
                        .overlay(Circle().stroke(Theme.pearl, lineWidth: 2))
                        .accessibilityLabel("Latest position")
                        .accessibilityIdentifier("map.latest")
                }
                .annotationTitles(.hidden)
            }
            if let manOverboard {
                Marker(
                    "MOB", systemImage: "figure.wave",
                    coordinate: CLLocationCoordinate2D(
                        latitude: manOverboard.latitude, longitude: manOverboard.longitude)
                )
                .tint(.red)
            }
            if coordinates.count < 2 { UserAnnotation() }
        }
        .mapStyle(.standard(emphasis: .muted, pointsOfInterest: .excludingAll))
        // In the shorter viewport, let MapKit fit the track beside the Controls button.
        .safeAreaInset(edge: .trailing, spacing: 0) {
            if showingWarning { Color.clear.frame(width: 44 + 12).allowsHitTesting(false) }
        }
        // The full-width route needs the space above the labelled 44 pt control and its bottom padding.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !showingWarning { Color.clear.frame(height: 46).allowsHitTesting(false) }
        }
        .accessibilityIdentifier("page.map")
        // Top left: the time is top right, the page dots right, and the map's Legal link
        // bottom left.
        .overlay(alignment: .topLeading) {
            Text("Not for navigation")
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.85))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(.black.opacity(0.6), in: Capsule())
                .padding(.leading, 4)
                .accessibilityIdentifier("map.notForNavigation")
        }
        .overlay {
            if let cue { cue.card }
        }
        // Bottom right, clear of the page dots above it and the Legal link bottom left.
        .overlay(alignment: .bottomTrailing) {
            Button(action: showControls) {
                // Leave room for the route when a warning shortens the map.
                HStack(spacing: 4) {
                    Image(systemName: "square.grid.2x2.fill")
                        .font(showingWarning ? .body : .caption2)
                    if !showingWarning {
                        Text("Controls").font(.caption2.weight(.semibold))
                    }
                }
                .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                .padding(.horizontal, showingWarning ? 0 : 8)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.pearl)
            .background(.black.opacity(0.75), in: .capsule)
            .padding(.trailing, 12)
            .padding(.bottom, 2)
            .accessibilityLabel("Controls")
            .accessibilityHint("Pause, MOB, Pin and End")
            .accessibilityIdentifier("map.controls")
        }
    }
}

private struct ControlsPage: View {
    let recorder: SessionRecorder
    let showManOverboard: () -> Void
    @State private var confirmEnd: EndRequest?
    @State private var endSpan: ClosedRange<CGFloat>?

    private struct EndRequest: Identifiable {
        /// Where End was: the confirmation puts Keep Going there.
        let opener: ClosedRange<CGFloat>?
        let id = UUID()
    }

    var body: some View {
        Grid(horizontalSpacing: 6, verticalSpacing: 6) {
            GridRow {
                ControlButton(
                    title: recorder.isPaused ? "Resume" : "Pause",
                    symbol: recorder.isPaused ? "play.fill" : "pause.fill", tint: Theme.coral, style: .session
                ) {
                    if recorder.isPaused { recorder.resume() } else { recorder.pause() }
                    Haptics.play(recorder.isPaused ? .paused : .resumed)
                }
                ControlButton(title: "Lap", symbol: "stopwatch", tint: .blue, style: .quiet) {
                    SessionController.shared.lap()
                }
            }
            GridRow {
                ControlButton(title: "MOB", symbol: "figure.wave", tint: Theme.manOverboard, style: .prominent) {
                    SessionController.shared.markManOverboard()
                    showManOverboard()
                }
                ControlButton(title: "Lock", symbol: "drop.fill", tint: .cyan, style: .quiet) {
                    // Water lock ignores taps until the user turns the Digital Crown.
                    WKInterfaceDevice.current().enableWaterLock()
                }
            }
            GridRow {
                // "Pin", not "Mark": man overboard is the mark. The identifier stays.
                ControlButton(title: "Pin", symbol: "mappin", tint: .teal, style: .quiet, id: "control.mark") {
                    recorder.mark()
                    Haptics.play(.mark)
                }
                ControlButton(title: "End", symbol: "stop.fill", tint: .primary, style: .quiet) {
                    confirmEnd = EndRequest(opener: endSpan)
                }
                .reportsOpenerSpan($endSpan)
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        // Lap and the right-hand column would otherwise sit under the page dots.
        .clearOfPageIndicator()
        .watchConfirmation(item: $confirmEnd) { request in
            WatchConfirmation(
                symbol: "stop.fill", title: "End session?", message: nil,
                confirm: .init(title: "End", id: "control.endConfirm"),
                keep: .init(title: "Keep Going", id: "control.endKeep"),
                opener: request.opener,
                onConfirm: {
                    confirmEnd = nil
                    Task { await recorder.stop() }
                },
                onKeep: { confirmEnd = nil })
        }
    }
}

/// Bearing and distance back to the man-overboard mark. Guidance needs a position from
/// the last 10 s; the arrow is relative to the course only while moving at 0.5 m/s or
/// more, and points from true north otherwise.
struct ManOverboardPage: View {
    let manOverboard: ManOverboard
    let sport: Sport
    /// Shown outside a session: lets the user record again without clearing the mark.
    var offersNewSession = false
    /// The mark (or waiting press) shown when Clear was tapped: what the confirmation
    /// clears. Set while the confirmation is open.
    @State private var clearing: Clearing?
    @State private var clearSpan: ClosedRange<CGFloat>?

    private struct Clearing: Identifiable {
        let target: ManOverboard.ClearTarget
        /// Where Clear was: the confirmation puts its safe choice there.
        let opener: ClosedRange<CGFloat>?
        let id = UUID()
    }

    var body: some View {
        let display = UserSettings.display(for: sport)
        TimelineView(.periodic(from: .now, by: 1)) { context in
            ScrollView {
                VStack(spacing: 4) {
                    let _ = context.date  // re-evaluate freshness every second
                    if let guidance = manOverboard.guidance() {
                        // One idea a line: what this is, the way, how far, which bearing.
                        Text("Man overboard")
                            .font(.footnote.weight(.bold))
                            .foregroundStyle(.red)
                            .accessibilityAddTraits(.isHeader)
                            .accessibilityIdentifier("mob.title")
                        HStack(spacing: 4) {
                            Image(systemName: "location.north.fill")
                                .font(.system(size: 44))
                                .foregroundStyle(.red)
                                .rotationEffect(.degrees(guidance.arrow))
                                .accessibilityLabel(
                                    ManOverboardNotes.arrowLabel(
                                        bearing: guidance.bearing, arrow: guidance.arrow,
                                        isCourseRelative: guidance.isCourseRelative)
                                )
                                .accessibilityIdentifier("mob.arrow")
                            Text(display.distance(guidance.distance))
                                .font(.title.weight(.semibold).monospacedDigit())
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                                .accessibilityIdentifier("mob.distance")
                        }
                        // Always "true": the number is degrees true; only the arrow turns
                        // with the course. White on the dark page: red footnote text was
                        // hard to read at a glance.
                        Text("Bearing \(Int(guidance.bearing.rounded()) % 360)°\u{00A0}true")
                            .font(.body.weight(.semibold).monospacedDigit())
                            .accessibilityIdentifier("mob.bearing")
                        Text(guidance.isCourseRelative ? "Arrow: your course" : "Arrow: north up")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("mob.arrowMode")
                    } else {
                        Image(systemName: "location.slash").font(.title).foregroundStyle(.red)
                        Text("Man overboard").font(.headline).foregroundStyle(.red)
                        Text(
                            ManOverboardNotes.waiting(
                                positionAge: manOverboard.positionAge(), hasMark: manOverboard.mark != nil)
                        )
                        .font(.footnote).foregroundStyle(.secondary)
                        .accessibilityIdentifier("mob.waiting")
                    }
                    if let issue = manOverboard.locationIssue {
                        Text(ManOverboardNotes.locationIssue(issue))
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.orange)
                            .accessibilityIdentifier("mob.locationIssue")
                    }
                    if let notice = manOverboard.notice {
                        Text(notice).font(.footnote)
                            .accessibilityIdentifier("mob.notice")
                    }
                    if manOverboard.mark != nil, manOverboard.awaitingFixSince != nil {
                        Text("A press here is waiting for a position").font(.footnote)
                            .accessibilityIdentifier("mob.pending")
                    }
                    if let mark = manOverboard.mark {
                        if let note = ManOverboardNotes.markQuality(mark) {
                            Text(note)
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.orange)
                                .accessibilityIdentifier("mob.markQuality")
                        }
                        Text("Marked \(Formatting.duration(context.date.timeIntervalSince(mark.markedAt))) ago")
                            .font(.footnote).foregroundStyle(.secondary)
                            .accessibilityIdentifier("mob.markedAt")
                    }
                    if offersNewSession {
                        NavigationLink("New session", value: WatchPage.newSession)
                            .accessibilityIdentifier("mob.newSession")
                    }
                    // A wet sleeve or a wave can press it: the mark is the way back, so ask.
                    Button(isWaitingPress(manOverboard.clearTarget) ? "Cancel Press" : "Clear", role: .destructive) {
                        clearing = manOverboard.clearTarget.map { Clearing(target: $0, opener: clearSpan) }
                    }
                    .accessibilityIdentifier("mob.clear")
                    .reportsOpenerSpan($clearSpan)
                }
            }
        }
        .watchConfirmation(item: $clearing) { clearing in
            if isWaitingPress(clearing.target) {
                WatchConfirmation(
                    symbol: "location.slash", title: "Cancel this MOB press?",
                    message: "No position yet, so no mark is set.",
                    confirm: .init(title: "Cancel Press", id: "mob.clearConfirm"),
                    keep: .init(title: "Keep Waiting", id: "mob.clearKeep"),
                    opener: clearing.opener, onConfirm: confirmClearing, onKeep: { self.clearing = nil })
            } else {
                WatchConfirmation(
                    symbol: "mappin.slash", title: "Clear this MOB mark?",
                    message: "The arrow stops showing the way back to it."
                        + (manOverboard.marks.count > 1 ? " The next mark becomes the target." : ""),
                    confirm: .init(title: "Clear Mark", id: "mob.clearConfirm"),
                    keep: .init(title: "Keep Mark", id: "mob.clearKeep"),
                    opener: clearing.opener, onConfirm: confirmClearing, onKeep: { self.clearing = nil })
            }
        }
        // A new press or mark changes what Clear would remove: close the question rather
        // than leave it over the new arrow, where confirming would do nothing.
        .onChange(of: manOverboard.clearTarget) { _, target in
            if let clearing, target != clearing.target { self.clearing = nil }
        }
    }

    private func confirmClearing() {
        let target = clearing?.target
        clearing = nil
        manOverboard.clear(confirmed: target)
    }

    private func isWaitingPress(_ target: ManOverboard.ClearTarget?) -> Bool {
        if case .waitingPress = target { true } else { false }
    }
}

extension View {
    /// A countdown button's label: fills its share of the row, and is at least 44 pt tall.
    fileprivate func countdownButtonLabel() -> some View {
        frame(maxWidth: .infinity, minHeight: 44)
    }

    /// Keeps the page clear of the vertical page indicator (the dots on the right edge of
    /// a `.verticalPage` TabView). The dots are 6 pt wide and sit 2 pt from the edge on
    /// every watch size, so 10 pt leaves a small gap.
    fileprivate func clearOfPageIndicator() -> some View {
        padding(.trailing, 10)
    }
}

private struct ControlButton: View {
    enum Style {
        /// Gray, with the symbol in its color: the everyday controls.
        case quiet
        /// Outline Pause and Resume in coral so only MOB has a warm fill.
        case session
        /// Emergency red with white text for MOB.
        case prominent
    }

    let title: String
    let symbol: String
    let tint: Color
    let style: Style
    /// The accessibility identifier, by default `control.<title>`.
    var id: String?
    let action: () -> Void
    /// The shape of every control, drawn by the Pause outline too so the two match.
    private static let cornerRadius: CGFloat = 18

    var body: some View {
        let button = Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: symbol)
                    .font(.title3)
                    .foregroundStyle(symbolStyle)
                Text(title).font(.footnote.weight(style == .prominent ? .bold : .regular))
            }
            .frame(maxWidth: .infinity, minHeight: 56)
        }
        .accessibilityIdentifier(id ?? "control.\(title.lowercased())")
        .buttonBorderShape(.roundedRectangle(radius: Self.cornerRadius))
        switch style {
        case .quiet: button
        case .session:
            // The outline follows the button's own shape (a capsule outline sat off the
            // rounded fill on the larger watches).
            button.tint(Theme.deepSea).buttonStyle(.borderedProminent)
                .foregroundStyle(tint)
                .overlay {
                    RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
                        .strokeBorder(tint, lineWidth: 2)
                        .allowsHitTesting(false)
                }
        case .prominent: button.tint(tint).buttonStyle(.borderedProminent)
        }
    }

    /// The symbol keeps its color on a gray button; tinted and filled buttons color it.
    private var symbolStyle: AnyShapeStyle {
        style == .quiet ? AnyShapeStyle(tint) : AnyShapeStyle(.foreground)
    }
}

// MARK: - Summary

/// The finished session: distance large, time, speed and heart rate as colored tiles,
/// then the sport's own numbers, and whether the iPhone has the recording yet.
private struct SummaryView: View {
    let summary: WatchContentView.Summary
    @ScaledMetric(relativeTo: .largeTitle) private var distanceSize: CGFloat = 34
    @ScaledMetric(relativeTo: .title3) private var rowSize = HeroNumber.rowSize
    @State private var onPhone = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let display = UserSettings.display(for: summary.sport)
        let metrics = summary.metrics
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Label {
                    Text(summary.sport.displayName)
                } icon: {
                    SportIcon(sport: summary.sport, size: 20)
                }
                .font(.headline)

                VStack(alignment: .leading, spacing: -2) {
                    Text("Distance")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(Theme.Metric.distance)
                    Text(display.distance(metrics.distance))
                        .heroNumber(size: distanceSize, rowSize: rowSize)
                        .accessibilityIdentifier("field.Distance")
                }

                tiles([
                    ("Time", Formatting.elapsed(metrics.elapsed), Theme.Metric.time),
                    ("Moving", Formatting.elapsed(metrics.movingTime), Theme.Metric.time),
                    ("Avg", display.speed(metrics.averageSpeed), Theme.Metric.speed),
                    ("Max 10 s", display.speed(metrics.maxSpeed10s), Theme.Metric.speed),
                    ("Max 2 s", display.speed(metrics.maxSpeed2s), Theme.Metric.speed),
                    ("Avg HR", LiveDisplay.heartRate(metrics.heartRateAverage), Theme.Metric.heartRate),
                ])

                VStack(alignment: .leading, spacing: 2) {
                    if let strokes = summary.strokes {
                        Field(label: "Strokes", value: LiveDisplay.strokeCount(strokes.strokeCount))
                        Field(
                            label: "Per stroke",
                            value: display.distancePerStroke(distance: metrics.distance, strokes: strokes.strokeCount),
                            color: Theme.Metric.distance)
                    }
                    let bests = metrics.speedCategories.map { SpeedCategoryReadings($0).liveRows.dropFirst(2) }
                    if let bests, !bests.isEmpty {
                        Text("Speed bests")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(Theme.Metric.speed)
                            .padding(.top, 4)
                        // The 2 s and 10 s bests are the max speeds above.
                        ForEach(bests) { row in
                            Field(label: row.title, value: display.speed(row.value))
                        }
                    }
                    if let windsurf = summary.windsurf {
                        Field(label: "Planing", value: LiveDisplay.planing(windsurf.planing))
                        Field(label: "Est. gybes", value: windsurf.estimatedGybeCount.map(String.init) ?? "–")
                    }
                    if let live = metrics.sailing {
                        let sailing = SailingReadings(live)
                        ForEach(sailing.maneuverRows, id: \.id) { row in
                            Field(label: row.title, value: "\(row.count)")
                        }
                        if sailing.windFrom != nil {
                            Field(label: sailing.windTitle, value: sailing.windText)
                        }
                    }
                    if summary.sport == .motorboating {
                        Field(label: "Engine", value: Formatting.elapsed(metrics.underWayTime))
                        if let model = SettingsStore.shared[.motorboating].fuelModel {
                            Field(
                                label: "Fuel (est.)",
                                value: MotorboatFuelText.text(
                                    model.estimate(metrics), unit: SettingsStore.shared[.motorboating].fuelUnit))
                        }
                    }
                    if !metrics.laps.isEmpty {
                        Field(label: "Laps", value: "\(metrics.laps.count + 1)")
                    }
                }

                VStack(alignment: .leading, spacing: 2) {
                    Label(
                        onPhone ? "On your iPhone" : "Sending to iPhone…",
                        systemImage: onPhone ? "checkmark.circle.fill" : "iphone.and.arrow.forward"
                    )
                    .foregroundStyle(onPhone ? Theme.brightPetrol : .secondary)
                    .accessibilityIdentifier("summary.delivery")
                    if summary.savedToHealth {
                        Label("Saved to Health", systemImage: "heart.fill")
                            .foregroundStyle(.pink)
                    }
                }
                .font(.footnote)
                .padding(.top, 2)

                Button("Done") { dismiss() }
                    .padding(.top, 4)
                    .accessibilityIdentifier("summary.done")
            }
        }
        .onAppear(perform: refreshDelivery)
        .onReceive(NotificationCenter.default.publisher(for: RecordingTransfer.didDeliverRecording)) { _ in
            refreshDelivery()
        }
    }

    /// Two tiles a row; one a row at accessibility text sizes, so numbers keep their size.
    @ViewBuilder
    private func tiles(_ items: [(title: String, value: String, color: Color)]) -> some View {
        let columns = dynamicTypeSize.isAccessibilitySize ? 1 : 2
        Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
            ForEach(Array(stride(from: 0, to: items.count, by: columns)), id: \.self) { start in
                GridRow {
                    ForEach(items[start..<min(items.count, start + columns)], id: \.title) { item in
                        VStack(alignment: .leading, spacing: -2) {
                            Text(item.title)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(item.color)
                            Text(item.value)
                                .font(.system(.title3).weight(.semibold).monospacedDigit())
                                .lineLimit(1)
                                .minimumScaleFactor(0.6)
                                .accessibilityIdentifier("field.\(item.title)")
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
    }

    /// The watch removes a recording once the iPhone holds all of it.
    private func refreshDelivery() {
        let name = summary.folder.lastPathComponent
        onPhone = !RecordingStore.list().contains { $0.folder.lastPathComponent == name }
    }
}

#Preview {
    WatchContentView()
}
