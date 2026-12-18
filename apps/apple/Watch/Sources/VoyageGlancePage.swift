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
            session.sendMessage(
                [VoyageGlance.requestKey: true],
                replyHandler: { reply in
                    guard let (received, order) = VoyageGlance.readOrdered(reply) else { return }
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { VoyageGlanceModel.shared.receive(received, order: order) }
                    }
                }, errorHandler: nil)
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
                Text(glance.voyageName.isEmpty ? "Voyage" : glance.voyageName)
                    .font(.headline)
                    .lineLimit(2)
                    .accessibilityIdentifier("voyage.name")
                Text(Self.phaseText(glance))
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(glance.phase == .underway ? Color.green : .secondary)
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
                        row("COG", glance.course.map { "\(LiveDisplay.course($0))T" } ?? "–", id: "voyage.course", dimmed: !fresh)
                    }
                }
                if let entry = glance.lastEntry {
                    VStack(alignment: .leading, spacing: 0) {
                        Text("Last entry")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Text("\(entry.title) · \(Date(timeIntervalSince1970: entry.time).formatted(.dateTime.hour().minute()))")
                            .font(.footnote)
                            .lineLimit(2)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("voyage.lastEntry")
                }
                if let receivedAt = model.receivedAt, now.timeIntervalSince(receivedAt) >= 90 {
                    Text("From iPhone \(RouteGlanceView.age(now.timeIntervalSince(receivedAt))) ago")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("voyage.old")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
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

        /// "Leg recording · Under way", or "Waiting to leave · Moored".
        static func phaseText(_ glance: VoyageGlance) -> String {
            let phase = glance.phase == .underway ? "Leg recording" : "Waiting to leave"
            return [phase, glance.status].compactMap { $0 }.joined(separator: " · ")
        }

        /// "Leg recording · 4.2 nm" for the start screen's card, or the problem.
        static func summary(_ glance: VoyageGlance) -> String {
            if let problem = glance.problem { return problem }
            guard glance.phase == .underway else { return phaseText(glance) }
            let distance = glance.legDistance.map { UserSettings.display(for: .sailing).distance($0) }
            return ["Leg recording", distance].compactMap { $0 }.joined(separator: " · ")
        }
    }

    #if DEBUG
        /// UI tests (`-demoVoyageGlance`, Debug builds): glances as the phone would send them
        /// for a synthetic voyage, with no phone: a leg under way, then a new log entry, then
        /// the arrival, moored and waiting to leave, `step` apart.
        @MainActor
        enum VoyageGlanceDemo {
            static var isEnabled: Bool { ProcessInfo.processInfo.arguments.contains("-demoVoyageGlance") }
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
                        fixAt: start, lastEntry: .init(title: "Engine off", time: start - 3600), problem: nil)
                    model.receive(.glance(glance))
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
        }
    #endif
#endif
