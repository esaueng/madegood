import SwiftUI

@main
struct MadeGoodApp: App {
    @UIApplicationDelegateAdaptor(VoyageLaunchDelegate.self) private var voyageDelegate
    @Environment(\.scenePhase) private var scenePhase
    @State private var demoLibrary = SessionLibrary()
    private let demoSeedFailed: Bool

    init() {
        // Large titles set tight, as the website's headings are.
        UINavigationBar.appearance().largeTitleTextAttributes = [.kern: -0.9]
        // Share sheets from an earlier run are gone; so is any need for their files.
        ExportFiles.removeAll()
        #if DEBUG && MADEGOOD_VOYAGES
            VoyageRecorder.forgetTestLibraryIfRequested()
            DemoInstrumentLink.prepareIfRequested()
        #endif
        if DemoOffWater.storage != nil {
            do {
                try DemoOffWater.seedIfRequested()
                demoSeedFailed = false
            } catch {
                demoSeedFailed = true
            }
            return
        }
        demoSeedFailed = false
        // HealthKit can launch the phone in the background to deliver a mirror.
        _ = WatchWorkoutMirror.shared
        UserSettings.resetIfRequested { WeatherDiskCache.shared.remove(.conditions) }
        UserSettings.migrate()
        _ = PhoneWeather.shared
        AppleWeatherAttribution.prune()
        _ = AnchorWatch.shared
        CueSpeaker.shared.isAnchorAlarmSounding = { AnchorWatch.shared.ownsAudio }
        // Staging copies of an interrupted transfer are never part of a recording.
        RecordingStore.removeStaleStagingFiles()
        // Before anything reads the library: a session still running is not a finished
        // recording (#423).
        SessionController.shared.recoverSession()
        // Prepared copies for sharing of recordings deleted since (or by an older build).
        Task.detached(priority: .utility) {
            ZipExport.prunePrepared(keeping: Set(RecordingStore.list().map(\.folder.lastPathComponent)))
        }
        // Receive recordings from the watch, including ones sent while the app was closed.
        RecordingTransfer.shared.activate()
        // iCloud sync, if it is on (docs/device-sync.md). A silent push can launch the app
        // in the background for it.
        SyncModel.shared.start()
        DemoHistory.seedIfRequested()
        #if MADEGOOD_VOYAGES
            // The boat's instruments, if Voyages > Instruments is on.
            InstrumentFeed.shared.resume()
        #endif
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if demoSeedFailed {
                    ContentUnavailableView(
                        "Can't create the synthetic recording", systemImage: "exclamationmark.triangle")
                } else if DemoOffWater.storage != nil {
                    HistoryView(library: demoLibrary)
                } else {
                    ContentView()
                        .onChange(of: scenePhase) { _, phase in
                            if phase == .active {
                                PhoneWeather.shared.prune()
                                AppleWeatherAttribution.prune()
                                LocalWeather.shared.prune()
                                AnchorWatch.shared.becameActive()
                                SessionController.shared.appBecameActive()
                                // Removes deleted sessions from Spotlight, retrying any that failed.
                                SessionSpotlight.shared.requestPass()
                                // Catch up with other devices; a key may have arrived.
                                SyncModel.shared.refresh()
                                #if MADEGOOD_VOYAGES
                                    // Retry a failed instrument connection now.
                                    InstrumentFeed.shared.resume()
                                #endif
                                // Joins of watch recordings that ran out of background time.
                                Task.detached(priority: .utility) {
                                    RecordingTransfer.shared.finishInterruptedJoins()
                                }
                            } else {
                                AnchorWatch.shared.becameInactive()
                                // Nearby sync runs only in the foreground.
                                if phase == .background { SyncModel.shared.enteredBackground() }
                            }
                        }
                }
            }
            .modifier(FollowsAppearance())
        }
    }
}
