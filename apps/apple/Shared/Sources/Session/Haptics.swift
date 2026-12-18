import Foundation

#if os(watchOS)
    import WatchKit
#else
    import AudioToolbox
    import UIKit
#endif

/// Haptics for countdowns, laps and alerts, on the watch's Taptic Engine or the iPhone's.
/// Every haptic goes through `HapticGate`, so a routine buzz never cuts off a safety one.
enum Haptics {
    enum Event {
        case countdownStarted
        case countdownMinute
        case countdownSecond
        case sync
        case recordingStarted
        /// A Pause or Resume press during a recording (watch controls, Action + Side).
        case paused
        case resumed
        case lap
        case distanceAlert
        case mark
        case manOverboard
        /// A man-overboard press marked nothing: every mark slot is taken.
        case manOverboardRefused
        /// The iPhone's anchor alarm could not arm its system alarm (`AnchorWatch`).
        case anchorAlarm
        /// Over the start line at the gun (OCS).
        case overTheLine
        /// The turnaround alert: time to head back to launch.
        case turnBack
        /// "Heading back" on the turnaround alert: confirms it is off for the session.
        case headingBack
        /// A windsurfing run ended (run callouts).
        case runEnd
        /// A windsurfing run ended with a new best: distinct from `runEnd`.
        case runBest
        /// A live best beat a personal record (all-time), on the watch: one success haptic,
        /// played once through the gate like every routine one, with nothing deferred that
        /// could follow a safety haptic. The iPhone never plays it.
        case personalRecord
        /// The press did nothing it could confirm.
        case failure
        /// A paddling target: the live value fell below its range, rose above it, or came
        /// back (soft).
        case targetLow
        case targetHigh
        case targetBack
        /// Sailing: the boat reached a layline to the windward mark.
        case layline
        /// Following a route (iPhone): off course or lost GPS (`RouteAlarms`).
        case routeWarning
        /// Following a route (iPhone): a waypoint or the route's end reached.
        case routeArrival
        /// A one-tap log entry from the watch was saved on the iPhone (#126).
        case logged

        /// Man overboard, the anchor alarm and the turnaround alert (its alert and its
        /// "Heading back") are safety haptics; everything else is routine (`HapticGate`). A
        /// new safety haptic is added to the first case.
        var priority: HapticPriority {
            switch self {
            case .manOverboard, .manOverboardRefused, .anchorAlarm, .turnBack, .headingBack:
                .safety
            case .countdownStarted, .countdownMinute, .countdownSecond, .sync, .recordingStarted, .paused,
                .resumed, .lap, .distanceAlert, .mark, .overTheLine, .runEnd, .runBest, .personalRecord, .failure,
                .targetLow, .targetHigh, .targetBack, .layline, .routeWarning, .routeArrival, .logged:
                .routine
            }
        }
    }

    /// Plays `event` unless `HapticGate` drops it. Returns whether it played.
    @MainActor
    @discardableResult
    static func play(_ event: Event) -> Bool {
        HapticGate.shared.play(event)
    }

    /// Plays `event` on the Taptic Engine at once, with no gate: only `HapticGate` calls it.
    @MainActor
    static func perform(_ event: Event) {
        #if os(watchOS)
            let type: WKHapticType =
                switch event {
                case .countdownStarted, .recordingStarted, .resumed: .start
                case .paused: .stop
                case .countdownMinute, .distanceAlert, .manOverboard, .runEnd, .anchorAlarm: .notification
                case .countdownSecond, .lap, .mark: .click
                case .runBest, .headingBack, .personalRecord: .success
                case .sync: .directionUp
                case .failure, .overTheLine, .manOverboardRefused: .failure
                case .targetLow: .directionDown
                case .targetHigh: .directionUp
                case .targetBack: .click
                case .turnBack: .retry
                case .layline: .navigationGenericManeuver
                case .routeWarning: .retry
                case .routeArrival, .logged: .success
                }
            WKInterfaceDevice.current().play(type)
        #else
            switch event {
            case .countdownStarted, .recordingStarted, .distanceAlert, .runBest, .headingBack, .personalRecord:
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            case .runEnd, .paused, .resumed:
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            case .manOverboard, .turnBack:
                UINotificationFeedbackGenerator().notificationOccurred(.warning)
            case .failure, .overTheLine, .manOverboardRefused:
                UINotificationFeedbackGenerator().notificationOccurred(.error)
            case .anchorAlarm:
                AudioServicesPlayAlertSound(kSystemSoundID_Vibrate)
            case .countdownMinute, .sync:
                UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
            case .countdownSecond, .lap, .mark:
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            case .targetLow:
                UINotificationFeedbackGenerator().notificationOccurred(.warning)
            case .targetHigh:
                UIImpactFeedbackGenerator(style: .rigid).impactOccurred(intensity: 1)
            case .targetBack:
                UIImpactFeedbackGenerator(style: .soft).impactOccurred()
            case .layline:
                UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
            case .routeWarning:
                UINotificationFeedbackGenerator().notificationOccurred(.warning)
            case .routeArrival, .logged:
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            }
        #endif
    }
}

enum HapticPriority: Comparable {
    case routine
    case safety
}

/// The one place haptics are played; nothing else calls `WKInterfaceDevice.play` or a
/// UIKit feedback generator (`HapticGateTests` scans the sources) (docs/metrics.md, "Haptic priority"). On the watch a
/// second `WKInterfaceDevice.play` can cut off a haptic still playing, so a routine haptic
/// (a distance alert, run callout, target, lap or countdown buzz) must never follow a
/// safety one (man overboard, the anchor alarm, the turnaround alert and its "Heading back")
/// too closely:
///
/// - A safety haptic always plays at once, even over a routine one still playing.
/// - A routine haptic is dropped, not queued, while man overboard is active (a mark is set
///   or a press waits for a fix, as for spoken cues), while a man-overboard press is
///   running (`holdingRoutine`), and for `guardWindow` after any safety haptic.
///
/// Deciding reads only a counter, the monotonic clock and `ManOverboard.isActive`: no
/// audio route or session, so the man-overboard press stays fast.
@MainActor
final class HapticGate {
    static let shared = HapticGate()

    /// Seconds after a safety haptic in which routine ones are dropped. Longer than the
    /// watch's notification and failure patterns (under 1 s) with room for the view
    /// update that follows a press, where the watch plays a distance alert's haptic; short
    /// enough that a routine haptic after a cleared mark is not lost for long.
    nonisolated static let guardWindow: TimeInterval = 3

    /// Posted on the main actor right after a safety haptic plays, for work that must stop
    /// for it (a spoken voyage log entry stops listening).
    nonisolated static let safetyHapticPlayed = Notification.Name("MadeGood.safetyHapticPlayed")

    private let clock: () -> TimeInterval
    private let isSafetyActive: @MainActor () -> Bool
    private let player: @MainActor (Haptics.Event) -> Void
    /// `holdingRoutine` calls in progress.
    private var holds = 0
    /// When the last safety haptic played, on `clock`.
    private var lastSafety: TimeInterval?

    init(
        clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        isSafetyActive: @escaping @MainActor () -> Bool = { ManOverboard.shared.isActive },
        player: @escaping @MainActor (Haptics.Event) -> Void = { Haptics.perform($0) }
    ) {
        self.clock = clock
        self.isSafetyActive = isSafetyActive
        self.player = player
    }

    /// Whether a routine haptic would be dropped now.
    var isHoldingRoutine: Bool {
        if holds > 0 || isSafetyActive() { return true }
        guard let lastSafety else { return false }
        let since = clock() - lastSafety
        return since >= 0 && since < Self.guardWindow
    }

    /// Plays `event` now, or drops it: see the type's rules. Returns whether it played.
    @discardableResult
    func play(_ event: Haptics.Event) -> Bool {
        switch event.priority {
        case .safety:
            lastSafety = clock()
        case .routine:
            if isHoldingRoutine { return false }
        }
        player(event)
        #if MADEGOOD_VOYAGES
            // Only the voyage log listens (Debug builds, where voyages are on).
            if event.priority == .safety {
                NotificationCenter.default.post(name: Self.safetyHapticPlayed, object: nil)
            }
        #endif
        return true
    }

    /// Runs `body` with routine haptics dropped, for a man-overboard press: it can release
    /// held fixes, which can end a run or pass a distance alert, before its mark is active
    /// and its haptic plays.
    func holdingRoutine<T>(_ body: () throws -> T) rethrows -> T {
        holds += 1
        defer { holds -= 1 }
        return try body()
    }
}
