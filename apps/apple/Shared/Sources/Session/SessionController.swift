import Foundation
import HealthKit
import Observation
import WaterKit

#if os(iOS)
    import UIKit
#endif

/// Starts sessions on either device: through the sport's countdown when it has one, then
/// the recorder. One shared instance, so the UI and App Intents (Shortcuts, the Action
/// button) drive the same session.
@MainActor
@Observable
final class SessionController {
    static let shared = SessionController()

    let recorder: SessionRecorder
    /// The countdown in progress, before recording starts.
    private(set) var countdown: Countdown? {
        didSet {
            #if os(iOS)
                // A locked iPhone suspends the app, which would delay the countdown's
                // buzzes and the start, so the screen stays on until recording starts.
                UIApplication.shared.isIdleTimerDisabled = countdown != nil
            #endif
        }
    }
    /// The sport of the session being recorded or counted down to, or last recorded.
    private(set) var sport: Sport?
    /// Called with the sport, its final metrics and the folder after a recording stops.
    var onFinish: ((Sport, LiveMetrics?, URL) -> Void)?

    struct Countdown: Equatable {
        /// Tells this countdown from a later one for the same sport.
        var id = UUID()
        var sport: Sport
        var timer: StartCountdown
        /// Rounding to the minute matters at race starts (sailing).
        var canSync: Bool

        /// A confirmation may arrive between the deadline and the next timer tick.
        func canStop(requestedID: UUID, at time: Double) -> Bool {
            id == requestedID && timer.remaining(at: time) > 0
        }
    }

    private var ticker: Task<Void, Never>?

    #if os(iOS)
        private let protectedData: ProtectedData

        /// Tests make their own, around a recorder with a stand-in for HealthKit.
        init(recorder: SessionRecorder = SessionRecorder(), protectedData: ProtectedData = ProtectedData()) {
            self.recorder = recorder
            self.protectedData = protectedData
            observeRecorder()
            recorder.isCountingDown = { [weak self] in self?.countdown != nil }
        }
    #else
        private init() {
            recorder = SessionRecorder()
            observeRecorder()
        }
    #endif

    private func observeRecorder() {
        recorder.onFinish = { [weak self] folder in
            guard let self, let sport = self.sport else { return }
            let metrics = self.recorder.metrics
            if let metrics {
                SettingsStore.shared.recordSession(sport, distance: metrics.distance, date: Date())
            }
            #if os(watchOS)
                // A session recovered in the background can end before any screen appears.
                if self.onFinish == nil { RecordingTransfer.shared.send(folder: folder) }
            #endif
            self.onFinish?(sport, metrics, folder)
        }
    }

    private var isBusyLocally: Bool { countdown != nil || recorder.state != .idle }

    #if os(iOS)
        var watchWorkout: WorkoutMirrorSnapshot? {
            guard !isBusyLocally else { return nil }
            return WatchWorkoutMirror.shared.connectedSnapshot
        }
    #endif

    var isBusy: Bool {
        #if os(iOS)
            isBusyLocally || WatchWorkoutMirror.shared.isAttached
        #else
            isBusyLocally
        #endif
    }

    /// Starts `sport`, through its countdown if it has one. Ignored while busy.
    /// `fromActionButton`: the workout session runs from the press, even during the
    /// countdown, as Apple requires of the Action button's start intent.
    func begin(_ sport: Sport, fromActionButton: Bool = false) {
        guard !isBusy else { return }
        self.sport = sport
        SettingsStore.shared.markUsed(sport)
        let settings = SettingsStore.shared[sport]
        guard var seconds = settings.countdownSeconds else {
            startRecording(sport)
            return
        }
        #if DEBUG
            // UI tests shorten the countdown: `-demoCountdownSeconds 5` with -demoSession.
            if DemoFeed.isEnabled,
                let override = UserDefaults.standard.object(forKey: "demoCountdownSeconds") as? String,
                let value = Double(override)
            {
                seconds = value
            }
        #endif
        let countdownID = UUID()
        countdown = Countdown(
            id: countdownID, sport: sport, timer: StartCountdown(duration: seconds, startingAt: Self.now), canSync: sport == .sailing)
        Haptics.play(.countdownStarted)
        if sport == .sailing {
            // The start line needs positions before recording starts.
            StartLineController.shared.countdownBegan { [weak self] in
                self?.countdown?.timer.remaining(at: Self.now) ?? 0
            }
        }
        runTicker()
        // On the watch, a prepared workout session keeps the app running with the wrist
        // down, so the buzzes and the start stay on time.
        Task { [weak self] in
            guard let self,
                let prepareID = await self.recorder.prepare(sport: sport, startWorkout: fromActionButton)
            else { return }
            // Canceled before the session was ready: don't leave it running. Only this
            // preparation is ended; a newer countdown's is left alone.
            if self.countdown?.id != countdownID { self.recorder.cancelPrepared(prepareID) }
        }
    }

    /// Rounds the countdown to the nearest minute (the start signal).
    func sync() {
        guard var countdown else { return }
        countdown.timer.sync(at: Self.now)
        self.countdown = countdown
        Haptics.play(.sync)
        if countdown.timer.isFinished(at: Self.now) { finishCountdown(atGun: true) }
    }

    /// Skips the rest of the countdown and starts recording now.
    func startNow() {
        guard countdown != nil else { return }
        finishCountdown(atGun: false)
    }

    func cancelCountdown() {
        ticker?.cancel()
        ticker = nil
        if countdown?.sport == .sailing { StartLineController.shared.countdownEnded(gunDeadline: nil) }
        countdown = nil
        recorder.cancelPrepared()
    }

    func lap() {
        guard recorder.isRecording else { return }
        recorder.lap()
        Haptics.play(.lap)
    }

    /// Marks man-overboard (PLAN §5) at any time: during a recording, a countdown, a
    /// mirrored watch session or none. The mark comes from `ManOverboard`'s latest
    /// position (a session's fixes, or its own location updates); with none yet, it
    /// marks the first fix to arrive. The `mob` event goes into the local recording only
    /// when there is one.
    @discardableResult
    func markManOverboard() -> ManOverboard.MarkResult {
        let recorder = recorder
        return Self.pressManOverboard(
            ManOverboard.shared, cues: .shared, haptics: .shared,
            releaseHeldFixes: recorder.isRecording ? { recorder.releaseHeldFixes() } : nil,
            record: { if recorder.isRecording { recorder.recordManOverboard($0) } })
    }

    /// The press itself, with what it touches passed in (tests use fakes).
    /// `releaseHeldFixes` is nil when nothing is recording.
    static func pressManOverboard(
        _ manOverboard: ManOverboard, cues: CueSpeaker, haptics: HapticGate,
        releaseHeldFixes: (() -> Void)?, record: (ManOverboard.MarkResult) -> Void
    ) -> ManOverboard.MarkResult {
        // Man-overboard owns the audio and the Taptic Engine: a spoken cue stops
        // mid-sentence, and no cue or routine haptic starts while the held fixes are
        // released (one can pass a distance alert) before the mark is active, so the mark
        // and its haptic never wait on the audio session or get cut off (`HapticGate`).
        let result = haptics.holdingRoutine {
            cues.holdingCues {
                // A safety event, refused or not, before the held fixes are released: they
                // can carry a record the recording must no longer announce (`SafetyEvents`).
                SafetyEvents.fire()
                // Fixes held for the motion analysis (`FixHold`) are newer than the latest
                // position; a press at the mark limit marks nothing and leaves them.
                if let releaseHeldFixes, manOverboard.marks.count < ManOverboard.markLimit {
                    releaseHeldFixes()
                }
                return manOverboard.press()
            }
        }
        // At the mark limit nothing was marked: ManOverboard has said so with a failure buzz.
        guard result != .full else { return result }
        record(result)
        haptics.play(.manOverboard)
        return result
    }

    /// One press of the Action button after the one that started the session: works the
    /// countdown, or runs the sport's chosen action while recording (`ActionButtonPress`).
    @discardableResult
    func actionButtonPressed() -> ActionButtonPress {
        let recordingSport: Sport? =
            if case .recording(_, _, let sport) = recorder.state { sport } else { nil }
        let press = ActionButtonPress.resolve(
            countingDown: countdown != nil, canSync: countdown?.canSync ?? false,
            isRecording: recorder.isRecording,
            action: UserSettings.settings(for: recordingSport ?? sport ?? .sailing).actionButton)
        switch press {
        case .syncCountdown: sync()
        case .startNow: startNow()
        case .lap: lap()
        case .mark:
            recorder.mark()
            Haptics.play(.mark)
        case .manOverboard: markManOverboard()
        case .ignore: break
        }
        return press
    }

    /// Monotonic seconds, so a clock change during the countdown cannot move the start.
    static var now: Double { ProcessInfo.processInfo.systemUptime }

    private func runTicker() {
        ticker?.cancel()
        ticker = Task { [weak self] in
            var previous = Self.now
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                guard let self, let countdown = self.countdown else { return }
                let now = Self.now
                if let cue = countdown.timer.cue(from: previous, to: now) {
                    switch cue {
                    case .minute: Haptics.play(.countdownMinute)
                    case .second: Haptics.play(.countdownSecond)
                    case .start: break  // played by finishCountdown
                    }
                }
                previous = now
                if countdown.timer.isFinished(at: now) {
                    self.finishCountdown(atGun: true)
                    return
                }
            }
        }
    }

    /// `atGun`: the countdown reached zero (by itself or a sync), rather than Start now.
    private func finishCountdown(atGun: Bool) {
        guard let countdown else { return }
        #if os(iOS)
            if WatchWorkoutMirror.shared.isAttached {
                cancelCountdown()
                return
            }
        #endif
        ticker?.cancel()
        ticker = nil
        if countdown.sport == .sailing {
            // The gun is the countdown's deadline (moved by a sync), not when this runs.
            StartLineController.shared.countdownEnded(gunDeadline: atGun ? countdown.timer.endsAt : nil)
        }
        self.countdown = nil
        Haptics.play(.recordingStarted)
        startRecording(countdown.sport)
    }

    private func startRecording(_ sport: Sport) {
        recorder.start(sport: sport)
    }

    // MARK: Recovery (#315, #423)

    /// Asking HealthKit for the workout of the session the app was recording when it stopped, or
    /// reading that recording back.
    private(set) var isRecovering = false
    /// HealthKit has not answered yet (`stopWaitingForWorkout`).
    private(set) var isWaitingForWorkout = false
    /// The workout is to be ended if the recording can't go on: the system asked for a recovery,
    /// so there is one, or the user declined to go on with it.
    private var endsUnusedWorkout = false

    #if os(iOS)
        /// Posted once a recording held back by `recoverSession` can't go on: History lists it
        /// from here on, as an interrupted one.
        static let didReleaseRecording = Notification.Name("SessionController.didReleaseRecording")
    #endif

    /// Goes on with the session the app was recording when it stopped (a crash, or the system
    /// ending it), if HealthKit still runs its workout. Otherwise the recording is kept as an
    /// interrupted one, which the watch sends.
    ///
    /// Called at every launch, before `RecordingTransfer` activates and, on the iPhone, before
    /// anything reads the library: the recording is marked active here and now, so it is never
    /// sent, listed or synced while this is undecided. The system also asks for it after a crash
    /// (`requested`: `handleActiveWorkoutRecovery` on the watch, `shouldHandleActiveWorkoutRecovery`
    /// on the iPhone), which not every relaunch gets. By then a recording not marked as running
    /// may already be on its way to the iPhone, so it is not reopened: only its workout is ended.
    ///
    /// A watch session the iPhone starts to mirror meanwhile changes nothing: the iPhone's own
    /// recording goes on as one the mirror joined later would, or the mirror shows once it is
    /// released.
    ///
    /// An iPhone launched after a restart, before it is first unlocked, can't read which recording
    /// it is: all marked ones are held back, and nothing is ended, until it can (`ProtectedData`).
    func recoverSession(requested: Bool = false) {
        if isRecovering, requested { endsUnusedWorkout = true }
        guard !isRecovering, !isBusyLocally else { return }
        #if os(iOS)
            let locked = SessionLiveState.locked(in: RecordingStore.root)
            if !locked.isEmpty { return recoverOnceUnlocked(locked, requested: requested) }
        #endif
        guard let folder = SessionLiveState.takeInterrupted(in: RecordingStore.root) else {
            #if os(iOS)
                recorder.endLeftoverActivities()
            #endif
            if requested { Task { await recorder.workoutRecovery.endUnused() } }
            return
        }
        guard beginRecovery(of: [folder], requested: requested) else { return }
        Task { await goOn(with: folder) }
    }

    #if os(iOS)
        /// Holds `folders` back until they can be read, and only then finds the one to go on with.
        /// One that still can't be is damaged, and is released like any other.
        private func recoverOnceUnlocked(_ folders: [URL], requested: Bool) {
            guard beginRecovery(of: folders, requested: requested) else { return }
            Task {
                await protectedData.waitUntilAvailable()
                let folder = SessionLiveState.takeInterrupted(in: RecordingStore.root)
                let others = folders.filter { $0.lastPathComponent != folder?.lastPathComponent }
                for other in others { RecordingTransfer.shared.markActive(other, false) }
                if !others.isEmpty { NotificationCenter.default.post(name: Self.didReleaseRecording, object: nil) }
                await goOn(with: folder)
            }
        }
    #endif

    /// Holds the recorder and `folders` while a recovery is undecided.
    private func beginRecovery(of folders: [URL], requested: Bool) -> Bool {
        guard recorder.beginRecovery() else { return false }
        isRecovering = true
        endsUnusedWorkout = requested
        for folder in folders { RecordingTransfer.shared.markActive(folder, true) }
        return true
    }

    /// Goes on with the recording in `folder`, or releases it and the recorder. Nil: there is none.
    private func goOn(with folder: URL?) async {
        var recovered = false
        if let folder { recovered = await recover(folder) }
        isRecovering = false
        guard !recovered else { return }
        recorder.endRecovery()
        if let folder {
            SessionLiveState.remove(from: folder)
            RecordingTransfer.shared.markActive(folder, false)
        }
        #if os(watchOS)
            RecordingTransfer.shared.sendAllPending()
        #else
            recorder.endLeftoverActivities()
            NotificationCenter.default.post(name: Self.didReleaseRecording, object: nil)
        #endif
        // HealthKit may not have handed it over in time. Not one a new session or countdown uses.
        if endsUnusedWorkout { await recorder.workoutRecovery.endUnused() }
    }

    /// The user would rather start a new session than wait for HealthKit: the recording is kept
    /// as an interrupted one and its workout ended. Too late once HealthKit's workout is taken.
    func stopWaitingForWorkout() {
        guard isWaitingForWorkout else { return }
        endsUnusedWorkout = true
        recorder.workoutRecovery.stopWaiting()
    }

    /// Ends a workout left over from before the app stopped, if HealthKit did not say in
    /// time whether there is one (#422). The recording it belonged to was sent or listed by then
    /// and is not reopened. Nothing waits for this: a session can start meanwhile.
    func appBecameActive() {
        #if os(iOS)
            recorder.appBecameActive()
        #endif
        guard !DemoFeed.isEnabled, WorkoutSource.isAvailable else { return }
        Task { await recorder.workoutRecovery.appBecameActive() }
    }

    private func recover(_ folder: URL) async -> Bool {
        var workout: HKWorkoutSession?
        if DemoFeed.isEnabled {
            if DemoFeed.recoveryWaits { _ = await workoutToRecover() }
            guard DemoFeed.recovers else { return false }
        } else {
            guard WorkoutSource.isAvailable else { return false }
            workout = await workoutToRecover()
            guard workout != nil else { return false }
        }
        guard await recorder.recover(folder, workout: workout) else { return false }
        if case .recording(_, _, let sport) = recorder.state { self.sport = sport }
        Haptics.play(recorder.isPaused ? .paused : .resumed)
        return true
    }

    private func workoutToRecover() async -> HKWorkoutSession? {
        isWaitingForWorkout = true
        defer { isWaitingForWorkout = false }
        return await recorder.workoutRecovery.session()
    }
}
