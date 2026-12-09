import Foundation

#if os(watchOS)
    import WatchKit
#else
    import UIKit
#endif

/// Haptics for countdowns, laps and alerts, on the watch's Taptic Engine or the iPhone's.
enum Haptics {
    enum Event {
        case countdownStarted
        case countdownMinute
        case countdownSecond
        case sync
        case recordingStarted
        case lap
        case distanceAlert
        case mark
        case manOverboard
        /// Over the start line at the gun (OCS).
        case overTheLine
        /// A windsurfing run ended (run callouts).
        case runEnd
        /// A windsurfing run ended with a new best: distinct from `runEnd`.
        case runBest
        /// The press did nothing it could confirm.
        case failure
        /// A paddling target: the live value fell below its range, rose above it, or came
        /// back (soft).
        case targetLow
        case targetHigh
        case targetBack
    }

    @MainActor
    static func play(_ event: Event) {
        #if os(watchOS)
            let type: WKHapticType =
                switch event {
                case .countdownStarted, .recordingStarted: .start
                case .countdownMinute, .distanceAlert, .manOverboard, .runEnd: .notification
                case .countdownSecond, .lap, .mark: .click
                case .runBest: .success
                case .sync: .directionUp
                case .failure, .overTheLine: .failure
                case .targetLow: .directionDown
                case .targetHigh: .directionUp
                case .targetBack: .click
                }
            WKInterfaceDevice.current().play(type)
        #else
            switch event {
            case .countdownStarted, .recordingStarted, .distanceAlert, .runBest:
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            case .runEnd:
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            case .manOverboard:
                UINotificationFeedbackGenerator().notificationOccurred(.warning)
            case .failure, .overTheLine:
                UINotificationFeedbackGenerator().notificationOccurred(.error)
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
            }
        #endif
    }
}
