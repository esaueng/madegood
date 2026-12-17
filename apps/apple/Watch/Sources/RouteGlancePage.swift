#if MADEGOOD_VOYAGES
    import Foundation
    import Observation
    import SwiftUI
    import WatchConnectivity
    import WaterKit

    /// The route the iPhone is following, on the watch (#381): the latest `RouteGlance` from
    /// the phone, kept for `RouteGlance.keptFor` without news, and each new alarm's haptic
    /// played once through `HapticGate` (routine: man overboard, the anchor alarm and their
    /// guard window drop it). Not for navigation.
    @MainActor @Observable
    final class RouteGlanceModel {
        static let shared = RouteGlanceModel()

        private(set) var glance: RouteGlance?
        private(set) var receivedAt: Date?
        /// Haptics played, for the demo's UI test.
        private(set) var hapticsPlayed = 0

        @ObservationIgnored private var judge = RouteAlarmJudge()
        @ObservationIgnored private var ordering = RouteGlanceOrdering()
        @ObservationIgnored private var expiry: Task<Void, Never>?
        @ObservationIgnored private let clock: () -> Date
        @ObservationIgnored private let playHaptic: @MainActor (Haptics.Event) -> Bool

        init(
            clock: @escaping () -> Date = { Date() },
            playHaptic: @escaping @MainActor (Haptics.Event) -> Bool = { Haptics.play($0) }
        ) {
            self.clock = clock
            self.playHaptic = playHaptic
        }

        /// A message from the phone; one older than the last taken (`order`) is dropped.
        func receive(_ received: RouteGlance.Received, order: RouteGlance.Order? = nil) {
            guard ordering.accept(order) else { return }
            switch received {
            case .ended:
                clear()
            case .glance(let glance):
                if let alarm = glance.alarm,
                    judge.shouldPlay(alarm, of: glance.followID, now: clock().timeIntervalSince1970),
                    playHaptic(alarm.haptic)
                {
                    hapticsPlayed += 1
                }
                self.glance = glance
                receivedAt = clock()
                expire()
            }
        }

        private func clear() {
            glance = nil
            receivedAt = nil
            expiry?.cancel()
        }

        private func expire() {
            expiry?.cancel()
            expiry = Task { [weak self] in
                try? await Task.sleep(for: .seconds(RouteGlance.keptFor))
                guard !Task.isCancelled else { return }
                self?.clear()
            }
        }

        /// Asks the phone for the glance now: the watch app became active.
        func request() {
            #if DEBUG
                if RouteGlanceDemo.isEnabled { return }
            #endif
            let session = WCSession.default
            guard WCSession.isSupported(), session.activationState == .activated, session.isReachable else { return }
            session.sendMessage(
                [RouteGlance.requestKey: true],
                replyHandler: { reply in
                    guard let received = RouteGlance.read(reply) else { return }
                    let order = RouteGlance.Order(of: reply)
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { RouteGlanceModel.shared.receive(received, order: order) }
                    }
                }, errorHandler: nil)
        }
    }

    /// On the start screen while the iPhone follows a route: opens the glance (`open`).
    struct RouteGlanceCard: View {
        let model: RouteGlanceModel
        let open: () -> Void

        var body: some View {
            if let glance = model.glance {
                Button(action: open) {
                    VStack(alignment: .leading, spacing: 2) {
                        Label(
                            glance.routeName.isEmpty ? "Route" : glance.routeName,
                            systemImage: "location.north.line.fill"
                        )
                        .font(.headline)
                        .lineLimit(1)
                        Text(RouteGlanceView.summary(glance))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .accessibilityIdentifier("route.card")
            }
        }
    }

    /// The next waypoint: bearing, distance, cross-track error with the side to steer, ETA,
    /// the alarm, and how old the phone's last word is.
    struct RouteGlanceView: View {
        let model: RouteGlanceModel

        private var display: LiveDisplay { UserSettings.display(for: .sailing) }

        var body: some View {
            if let glance = model.glance {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    content(glance, now: context.date)
                }
            } else {
                Text("Not following a route on iPhone.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("route.none")
            }
        }

        private func content(_ glance: RouteGlance, now: Date) -> some View {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text(glance.isFinished ? "Route finished" : "To \(Self.name(glance))")
                        .font(.headline)
                        .lineLimit(2)
                        .accessibilityIdentifier(glance.isFinished ? "route.finished" : "route.waypoint")
                    Spacer(minLength: 4)
                    Text("\(glance.waypointNumber)/\(glance.waypointCount)")
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                if let alarm = alarmText(glance) {
                    Label(
                        alarm, systemImage: glance.isGPSLost ? "location.slash.fill" : "exclamationmark.triangle.fill"
                    )
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.orange)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("route.alarm")
                }
                if !glance.isFinished {
                    Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 4) {
                        row("Bearing", glance.bearing ?? "–", id: "route.bearing")
                        row("Distance", glance.distance.map(display.distance) ?? "–", id: "route.distance")
                        row("XTE", crossTrackText(glance), id: "route.crossTrack")
                        row("ETA", etaText(glance.eta, now: now), id: "route.eta")
                    }
                    .opacity(glance.isStale || glance.isGPSLost ? 0.55 : 1)
                }
                if let receivedAt = model.receivedAt, now.timeIntervalSince(receivedAt) >= 10 {
                    Text("From iPhone \(Self.age(now.timeIntervalSince(receivedAt))) ago")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("route.old")
                }
                NotForNavigationLabel(inset: 0, identifier: "route.notForNavigation", wraps: true)
                #if DEBUG
                    if RouteGlanceDemo.isEnabled {
                        Text("\(model.hapticsPlayed)")
                            .font(.system(size: 1))
                            .opacity(0.01)
                            .accessibilityIdentifier("route.hapticsPlayed")
                    }
                #endif
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }

        private func row(_ title: String, _ value: String, id: String) -> some View {
            GridRow {
                Text(title)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Text(value)
                    .font(.body.monospacedDigit().weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .accessibilityIdentifier(id)
            }
            .accessibilityElement(children: .combine)
        }

        private func alarmText(_ glance: RouteGlance) -> String? {
            if glance.isGPSLost { return "iPhone GPS lost" }
            if glance.isOffCourse, let crossTrack = glance.crossTrack {
                let steer = glance.steer.map { $0 == .port ? " · steer port" : " · steer stbd" } ?? ""
                return "Off course · \(display.distance(crossTrack))\(steer)"
            }
            return nil
        }

        private func crossTrackText(_ glance: RouteGlance) -> String {
            guard let crossTrack = glance.crossTrack else { return "–" }
            guard let steer = glance.steer else { return "On the leg" }
            return "\(display.distance(crossTrack)) \(steer == .port ? "port" : "stbd")"
        }

        private func etaText(_ eta: Double?, now: Date) -> String {
            guard let eta else { return "–" }
            let date = Date(timeIntervalSince1970: eta)
            // As on the phone, no ETA 7 days or more ahead.
            let seconds = max(0, date.timeIntervalSince(now))
            guard seconds < 7 * 86_400 else { return "–" }
            let toGo = Duration.seconds(seconds.rounded()).formatted(
                .units(allowed: [.days, .hours, .minutes], width: .narrow))
            return "\(date.formatted(.dateTime.hour().minute())) · \(toGo)"
        }

        static func name(_ glance: RouteGlance) -> String {
            glance.waypointName.isEmpty ? "waypoint \(glance.waypointNumber)" : glance.waypointName
        }

        /// "To WP2 · 0.54 nm" for the start screen's card.
        static func summary(_ glance: RouteGlance) -> String {
            if glance.isFinished { return "Route finished" }
            let distance = glance.distance.map { UserSettings.display(for: .sailing).distance($0) }
            return ["To \(name(glance))", distance].compactMap { $0 }.joined(separator: " · ")
        }

        static func age(_ seconds: TimeInterval) -> String {
            Duration.seconds(seconds.rounded()).formatted(.units(allowed: [.minutes, .seconds], width: .narrow))
        }
    }

    #if DEBUG
        /// UI tests (`-demoRouteGlance`, Debug builds): glances as the phone would send them
        /// for a synthetic route, with no phone: on the leg, off course to the north of an
        /// eastbound leg (steer starboard), then the arrival at WP2, `step` apart.
        @MainActor
        enum RouteGlanceDemo {
            static var isEnabled: Bool { ProcessInfo.processInfo.arguments.contains("-demoRouteGlance") }
            private static var task: Task<Void, Never>?
            /// Long enough for a UI test to open the glance and read each state.
            static let step: Duration = .seconds(8)

            static func startIfRequested(_ model: RouteGlanceModel = .shared) {
                guard isEnabled, task == nil else { return }
                let follow = UUID()
                task = Task {
                    let start = Date().timeIntervalSince1970
                    var glance = RouteGlance(
                        followID: follow, routeName: "Demo follow", waypointName: "WP2", waypointNumber: 2,
                        waypointCount: 3, bearing: "090°T", distance: 1000, crossTrack: 0, steer: nil,
                        eta: start + 200, fixAt: start)
                    model.receive(.glance(glance))
                    try? await Task.sleep(for: step)
                    var now = Date().timeIntervalSince1970
                    glance.distance = 850
                    glance.crossTrack = 150
                    glance.steer = .starboard
                    glance.isOffCourse = true
                    glance.fixAt = now
                    glance.alarm = .init(
                        kind: .offCourse, sequence: 1, text: "Off course, 150 meters left of the leg. Steer starboard.",
                        at: now)
                    model.receive(.glance(glance))
                    try? await Task.sleep(for: step)
                    now = Date().timeIntervalSince1970
                    glance.waypointName = "WP3"
                    glance.waypointNumber = 3
                    glance.bearing = "000°T"
                    glance.distance = 600
                    glance.crossTrack = 0
                    glance.steer = nil
                    glance.isOffCourse = false
                    glance.eta = now + 120
                    glance.fixAt = now
                    glance.alarm = .init(kind: .arrival, sequence: 2, text: "Arrived at WP2. Next, WP3.", at: now)
                    model.receive(.glance(glance))
                }
            }
        }
    #endif
#endif
