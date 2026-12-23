import SwiftUI
import WatchKit

/// watchOS relaunches an app that crashed during a workout and asks it here to take the
/// workout back.
final class WatchAppDelegate: NSObject, WKApplicationDelegate {
    func handleActiveWorkoutRecovery() {
        SessionController.shared.recoverSession(requested: true)
    }
}

@main
struct MadeGoodWatchApp: App {
    @WKApplicationDelegateAdaptor(WatchAppDelegate.self) private var delegate
    @Environment(\.scenePhase) private var scenePhase

    init() {
        UserSettings.resetIfRequested()
        UserSettings.migrate()
        RecordingStore.removeStaleStagingFiles()
        // Before the transfer starts: a session still running is not an interrupted recording.
        SessionController.shared.recoverSession()
        // Activating also re-sends recordings the phone has not received yet. Runs for
        // background launches too, before any background task below.
        RecordingTransfer.shared.activate()
    }

    var body: some Scene {
        WindowGroup {
            WatchContentView()
                .onChange(of: scenePhase) { _, phase in
                    // Leaving with recordings still to send, or back after a request failed:
                    // make sure a wake is asked for.
                    if phase != .inactive { RecordingTransfer.shared.scheduleRefreshIfPending() }
                }
                // On screen (also with the wrist lowered, still the frontmost app), recordings
                // go by message while the iPhone is reachable; in the background, as files.
                .onChange(of: scenePhase, initial: true) { _, phase in
                    RecordingTransfer.shared.setForeground(phase != .background)
                    if phase == .active { SessionController.shared.appBecameActive() }
                    #if MADEGOOD_VOYAGES
                        // The route the iPhone is following (#381) and the voyage it records
                        // (#126), if any.
                        if phase == .active {
                            RouteGlanceModel.shared.request()
                            VoyageGlanceModel.shared.request()
                        }
                    #endif
                }
        }
        // The phone's acknowledgments wake a suspended app; each one queues the next parts
        // of the recording. The task ends once everything delivered has been handled.
        .backgroundTask(.watchConnectivity) {
            await RecordingTransfer.shared.finishBackgroundDelivery()
        }
        // Asked for while recordings wait (`TransferPolicy.nextRefresh`): retries failed
        // and stuck transfers when no acknowledgment wakes the app.
        .backgroundTask(.appRefresh(TransferPolicy.refreshIdentifier)) {
            await RecordingTransfer.shared.resumeFromRefresh()
        }
    }
}
