#if MADEGOOD_VOYAGES
    import Foundation
    import Observation
    import SwiftUI
    import WatchConnectivity
    import WaterKit

    /// The voyage the iPhone is recording, on the watch (#126): the latest `VoyageGlance` from
    /// the phone, kept for `VoyageGlance.keptFor` without news. While one is shown, the watch
    /// asks again every `refreshEvery`, as a moored voyage can go long without a change the
    /// phone sends by itself.
    @MainActor @Observable
    final class VoyageGlanceModel {
        static let shared = VoyageGlanceModel()

        private(set) var glance: VoyageGlance?
        private(set) var receivedAt: Date?

        @ObservationIgnored private var ordering = RouteGlanceOrdering()
        @ObservationIgnored private var expiry: Task<Void, Never>?
        @ObservationIgnored private var refresh: Task<Void, Never>?
        @ObservationIgnored private let clock: () -> Date

        static let refreshEvery: Duration = .seconds(60)

        init(clock: @escaping () -> Date = { Date() }) {
            self.clock = clock
        }

        /// A message from the phone; one older than the last taken (`order`) is dropped.
        func receive(_ received: VoyageGlance.Received, order: RouteGlance.Order? = nil) {
            guard ordering.accept(order, now: clock()) else { return }
            switch received {
            case .ended:
                clear()
            case .glance(let glance):
                self.glance = glance
                receivedAt = clock()
                expire()
                if refresh == nil { startRefreshing() }
            }
        }

        private func clear() {
            glance = nil
            receivedAt = nil
            expiry?.cancel()
            refresh?.cancel()
            refresh = nil
        }

        private func expire() {
            expiry?.cancel()
            expiry = Task { [weak self] in
                try? await Task.sleep(for: .seconds(VoyageGlance.keptFor))
                guard !Task.isCancelled else { return }
                self?.clear()
            }
        }

        private func startRefreshing() {
            refresh = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: Self.refreshEvery)
                    guard !Task.isCancelled else { return }
                    self?.request()
                }
            }
        }

        /// Asks the phone for the glance now: the watch app became active, or it is time.
        func request() {
            #if DEBUG
                if VoyageGlanceDemo.isEnabled { return }
            #endif
            let session = WCSession.default
            guard WCSession.isSupported(), session.activationState == .activated, session.isReachable else { return }
            PhoneMessage.send(
                [VoyageGlance.requestKey: true], over: session, read: { VoyageGlance.readOrdered($0) },
                onReply: { reply in
                    guard let (received, order) = reply else { return }
                    VoyageGlanceModel.shared.receive(received, order: order)
                })
        }
    }

    /// One-tap log entries from the watch (#126): the event, timed at the tap, sent to the
    /// iPhone as a message while it is in reach (the reply says whether it was saved), and
    /// queued (`transferUserInfo`) otherwise or when the message fails. Both carry the same
    /// entry ID, so the phone logs it once.
    @MainActor @Observable
    final class VoyageQuickLogModel {
        static let shared = VoyageQuickLogModel()

        enum Status: Equatable {
            case sending(VoyageLogKind)
            case saved(VoyageLogKind)
            /// Queued for when the iPhone is in reach.
            case queued(VoyageLogKind)
            case failed(VoyageLogKind, String)

            var text: String {
                switch self {
                case .sending(let kind): "Logging: \(kind.title)…"
                case .saved(let kind): "Logged: \(kind.title)"
                case .queued(let kind): "Queued: \(kind.title). It reaches iPhone when in range."
                case .failed(let kind, let why): "Not logged: \(kind.title). \(why)"
                }
            }
        }

        private(set) var status: Status?
        /// Which tap the status is for: a late reply to an earlier one doesn't replace it.
        @ObservationIgnored private var current: UUID?
        @ObservationIgnored private var clearing: Task<Void, Never>?

        /// How long a status shows.
        static let shownFor: Duration = .seconds(20)

        /// Logs `kind` now in the voyage `voyageID` (the glance's).
        func log(_ kind: VoyageLogKind, voyageID: UUID) {
            let entry = VoyageQuickEntry(
                id: UUID(), voyageID: voyageID, kind: kind, time: Date().timeIntervalSince1970)
            current = entry.id
            show(.sending(kind))
            #if DEBUG
                if VoyageGlanceDemo.isEnabled {
                    VoyageGlanceDemo.logged(entry)
                    finish(entry, .saved(kind))
                    return
                }
            #endif
            let session = WCSession.default
            guard WCSession.isSupported(), session.activationState == .activated else {
                finish(entry, .failed(kind, "Not connected to iPhone."))
                return
            }
            guard session.isReachable else {
                queue(entry, session: session)
                return
            }
            PhoneMessage.send(
                entry.message, over: session, read: { VoyageQuickEntry.outcome(of: $0) },
                onReply: { outcome in
                    let model = VoyageQuickLogModel.shared
                    switch outcome {
                    case .saved: model.finish(entry, .saved(kind))
                    case .refused(let why): model.finish(entry, .failed(kind, why))
                    // An iPhone build that doesn't take entries yet.
                    case nil: model.finish(entry, .failed(kind, "Update MadeGood on iPhone."))
                    }
                },
                onFailure: {
                    // Not delivered, or delivered with the reply lost: queued, and saved once.
                    VoyageQuickLogModel.shared.queue(entry, session: .default)
                })
        }

        private func queue(_ entry: VoyageQuickEntry, session: WCSession) {
            session.transferUserInfo(entry.message)
            finish(entry, .queued(entry.kind))
        }

        private func finish(_ entry: VoyageQuickEntry, _ status: Status) {
            guard current == entry.id else { return }
            show(status)
            switch status {
            case .saved: Haptics.play(.logged)
            case .queued: Haptics.play(.mark)
            case .failed: Haptics.play(.failure)
            case .sending: break
            }
        }

        private func show(_ status: Status) {
            self.status = status
            clearing?.cancel()
            clearing = Task { [weak self] in
                try? await Task.sleep(for: Self.shownFor)
                guard !Task.isCancelled else { return }
                self?.status = nil
            }
        }
    }

    /// `VoyageQuickLogList` for one voyage, as the iPhone last sent it. It closes once that
    /// voyage ended or another took its place: an entry must not go to the next one.
    struct VoyageQuickLogPage: View {
        let voyageID: UUID
        let model: VoyageGlanceModel
        @Environment(\.dismiss) private var dismiss

        var body: some View {
            if let glance = model.glance, glance.voyageID == voyageID {
                VoyageQuickLogList(glance: glance, model: .shared)
            } else {
                Color.clear.onAppear { dismiss() }
            }
        }
    }

    /// The one-tap events to log, in large targets for wet hands; a tap logs and goes back.
    struct VoyageQuickLogList: View {
        let glance: VoyageGlance
        let model: VoyageQuickLogModel
        @Environment(\.dismiss) private var dismiss

        var body: some View {
            List(VoyageQuickEntry.kinds(engineRunning: glance.engineRunning ?? false), id: \.self) { kind in
                Button {
                    model.log(kind, voyageID: glance.voyageID)
                    dismiss()
                } label: {
                    Label(kind.buttonTitle, systemImage: kind.symbol)
                        .font(.body.weight(.semibold))
                        .frame(minHeight: 44)
                }
                .accessibilityIdentifier("voyage.log.\(kind.rawValue)")
            }
            .navigationTitle("Log")
        }
    }

    /// On the start screen while the iPhone records a voyage, or waits to start its next leg:
    /// opens the glance (`open`).
    struct VoyageGlanceCard: View {
        let model: VoyageGlanceModel
        let open: () -> Void

        var body: some View {
            if let glance = model.glance {
                Button(action: open) {
                    VStack(alignment: .leading, spacing: 2) {
                        Label(glance.voyageName.isEmpty ? "Voyage" : glance.voyageName, systemImage: "sailboat.fill")
                            .font(.headline)
                            .lineLimit(1)
                        Text(VoyageGlanceView.summary(glance))
                            .font(.footnote)
                            .foregroundStyle(glance.problem == nil ? .secondary : Color.orange)
                            .lineLimit(2)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .accessibilityIdentifier("voyage.card")
            }
        }
    }

    /// The voyage: the leg recording (time and distance so far, speed and course over ground)
    /// or the wait for the next one, the latest log entry, and how old the phone's last word is.
    struct VoyageGlanceView: View {
        let model: VoyageGlanceModel
        var log: VoyageQuickLogModel = .shared
        @Environment(\.dismiss) private var dismiss

        private var display: LiveDisplay { UserSettings.display(for: .sailing) }

        var body: some View {
            if let glance = model.glance {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    content(glance, now: context.date)
                }
            } else {
                Text("No voyage recording on iPhone.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("voyage.none")
            }
        }

        private func content(_ glance: VoyageGlance, now: Date) -> some View {
            VStack(alignment: .leading, spacing: 6) {
                // First, for an emergency: marks the position, shows the way back and tells
                // the iPhone, which logs it in the voyage (`WatchManOverboardLink`).
                Button {
                    SessionController.shared.markManOverboard()
                    // The start screen gives way to the way back (`WatchContentView`), but not
                    // under this pushed page.
                    dismiss()
                } label: {
                    Label("MOB", systemImage: "figure.wave")
                        .font(.headline.weight(.heavy))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .tint(Theme.manOverboard)
                .buttonStyle(.borderedProminent)
                .accessibilityLabel("Man overboard")
                .accessibilityIdentifier("voyage.mob")
                Text(glance.voyageName.isEmpty ? "Voyage" : glance.voyageName)
                    .font(.headline)
                    .lineLimit(2)
                    .accessibilityIdentifier("voyage.name")
                Text(glance.phaseText)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(
                        glance.problem != nil ? Color.orange : glance.phase == .underway ? Color.green : .secondary
                    )
                    .accessibilityIdentifier("voyage.phase")
                if let problem = glance.problem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.orange)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("voyage.problem")
                }
                if glance.phase == .underway {
                    let fresh = glance.fixAt.map { now.timeIntervalSince1970 - $0 < VoyageGlance.fixFreshFor } ?? false
                    Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 4) {
                        row("Leg", legTime(glance, now: now), id: "voyage.legTime")
                        row("Distance", glance.legDistance.map(display.distance) ?? "–", id: "voyage.distance")
                        row("SOG", display.speed(glance.speed), id: "voyage.speed", dimmed: !fresh)
                        row(
                            "COG", glance.course.map { "\(LiveDisplay.course($0))T" } ?? "–", id: "voyage.course",
                            dimmed: !fresh)
                    }
                    // Figures from before recording stopped.
                    .opacity(glance.problem == nil ? 1 : 0.55)
                }
                if let entry = glance.lastEntry {
                    VStack(alignment: .leading, spacing: 0) {
                        Text("Last entry")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Text(
                            "\(entry.title) · \(Date(timeIntervalSince1970: entry.time).formatted(.dateTime.hour().minute()))"
                        )
                        .font(.footnote)
                        .lineLimit(2)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("voyage.lastEntry")
                }
                // Above the button, so it shows on coming back from the list.
                if let status = log.status {
                    Text(status.text)
                        .font(.footnote)
                        .foregroundStyle(statusColor(status))
                        .accessibilityIdentifier("voyage.log.status")
                }
                NavigationLink(value: WatchPage.voyageLog(glance.voyageID)) {
                    Label("Log Entry", systemImage: "square.and.pencil")
                }
                .accessibilityIdentifier("voyage.log")
                if let receivedAt = model.receivedAt, now.timeIntervalSince(receivedAt) >= 90 {
                    Text("From iPhone \(RouteGlanceView.age(now.timeIntervalSince(receivedAt))) ago")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("voyage.old")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }

        private func statusColor(_ status: VoyageQuickLogModel.Status) -> Color {
            switch status {
            case .saved: .green
            case .failed: .orange
            case .sending, .queued: .secondary
            }
        }

        private func row(_ title: String, _ value: String, id: String, dimmed: Bool = false) -> some View {
            GridRow {
                Text(title)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Text(value)
                    .font(.body.monospacedDigit().weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .opacity(dimmed ? 0.55 : 1)
                    .accessibilityIdentifier(id)
            }
            .accessibilityElement(children: .combine)
        }

        private func legTime(_ glance: VoyageGlance, now: Date) -> String {
            guard let start = glance.legStartedAt else { return "–" }
            let seconds = max(0, now.timeIntervalSince1970 - start)
            return Duration.seconds(seconds.rounded(.down)).formatted(
                .units(allowed: [.days, .hours, .minutes], width: .narrow))
        }

        /// "Leg recording · 4.2 nm" for the start screen's card, or the problem.
        static func summary(_ glance: VoyageGlance) -> String {
            if let problem = glance.problem { return problem }
            guard glance.phase == .underway else { return glance.phaseText }
            let distance = glance.legDistance.map { UserSettings.display(for: .sailing).distance($0) }
            return ["Leg recording", distance].compactMap { $0 }.joined(separator: " · ")
        }
    }

    #if DEBUG
        /// UI tests (`-demoVoyageGlance`, Debug builds): glances as the phone would send them
        /// for a synthetic voyage, with no phone: a leg under way, then a new log entry, then
        /// the arrival, moored and waiting to leave, `step` apart. With `-demoVoyageLog` the
        /// leg stays under way, and an entry logged on the watch is saved as the phone would.
        @MainActor
        enum VoyageGlanceDemo {
            static var isEnabled: Bool { ProcessInfo.processInfo.arguments.contains("-demoVoyageGlance") }
            static var staysUnderWay: Bool { ProcessInfo.processInfo.arguments.contains("-demoVoyageLog") }
            private static var task: Task<Void, Never>?
            /// Long enough for a UI test to open the glance and read each state.
            static let step: Duration = .seconds(8)

            static func startIfRequested(_ model: VoyageGlanceModel = .shared) {
                guard isEnabled, task == nil else { return }
                let voyage = UUID()
                task = Task {
                    let start = Date().timeIntervalSince1970
                    var glance = VoyageGlance(
                        voyageID: voyage, voyageName: "Demo passage", phase: .underway, status: "Under way",
                        legStartedAt: start - 2 * 3600 - 15 * 60, legDistance: 22_224, speed: 3.0866, course: 225,
                        fixAt: start, lastEntry: .init(title: "Engine off", time: start - 3600), problem: nil,
                        engineRunning: false)
                    model.receive(.glance(glance))
                    if staysUnderWay { return }
                    try? await Task.sleep(for: step)
                    let now = Date().timeIntervalSince1970
                    glance.lastEntry = .init(title: "Reefed", time: now)
                    glance.fixAt = now
                    model.receive(.glance(glance))
                    try? await Task.sleep(for: step)
                    glance.phase = .watching
                    glance.status = "Moored"
                    glance.legStartedAt = nil
                    glance.legDistance = nil
                    glance.speed = nil
                    glance.course = nil
                    glance.fixAt = nil
                    model.receive(.glance(glance))
                }
            }

            /// The voyage ends, or another takes its place, over any open page.
            static func end(_ model: VoyageGlanceModel = .shared) { model.receive(.ended) }
            static func startNext(_ model: VoyageGlanceModel = .shared) {
                model.receive(
                    .glance(
                        VoyageGlance(
                            voyageID: UUID(), voyageName: "Next passage", phase: .watching, status: "Moored",
                            engineRunning: false)))
            }

            /// The phone saved `entry`: its glance shows it as the latest.
            static func logged(_ entry: VoyageQuickEntry, model: VoyageGlanceModel = .shared) {
                guard var glance = model.glance, glance.voyageID == entry.voyageID else { return }
                glance.lastEntry = .init(title: entry.kind.title, time: entry.time)
                switch entry.kind {
                case .engineOn: glance.engineRunning = true
                case .engineOff: glance.engineRunning = false
                default: break
                }
                model.receive(.glance(glance))
            }
        }
    #endif
#endif
