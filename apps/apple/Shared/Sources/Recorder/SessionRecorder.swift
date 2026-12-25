import CoreLocation
import Foundation
import HealthKit
import Observation
import WaterKit

#if os(iOS)
    import UIKit
#endif

/// Records a raw session (docs/formats.md) on whichever device runs it: GPS, 50 Hz
/// device motion, heart rate, heading, clock anchors, and manual events. GPS and heart
/// rate also feed WaterKit's `SessionEngine` for the live metrics on screen.
@MainActor
@Observable
final class SessionRecorder {
    enum State: Equatable {
        case idle
        case starting
        case recording(sessionId: UUID, startedAt: Date, sport: Sport)
        case stopping
    }

    struct Counts: Equatable {
        var gps = 0
        var motion = 0
        var hr = 0
        var heading = 0
        var marks = 0
        var dropped = 0
    }

    /// Device motion, Hz. Stroke detection averages motion into 40 ms bins and finds the
    /// same cycles at 50 Hz as at 100 Hz (docs/metrics.md "Strokes"), at half the samples.
    static let motionRate = 50.0
    static let flushInterval: Duration = .seconds(5)
    static let clockAnchorInterval: Duration = .seconds(60)

    /// A position for the live map.
    struct TrackPoint: Equatable {
        var latitude: Double
        var longitude: Double
    }

    /// The live map keeps at most this many points, thinning older ones evenly.
    static let maxTrackPoints = 2_000

    private(set) var state: State = .idle
    private(set) var counts = Counts()
    /// Live metrics while recording; after a stop, the final values for the summary.
    private(set) var metrics: LiveMetrics?
    /// Live paddle strokes for kayak, canoe and SUP (nil for other sports), updated about
    /// once a second; after a stop, the final values.
    private(set) var strokes: StrokeDetector.Metrics?
    #if os(watchOS)
        private(set) var windsurf: WindsurfAnalysis?
    #endif
    /// Paddling target zones (docs/metrics.md, "Paddling targets"), updated with the strokes.
    private(set) var targetZones = LiveTargets.Zones()
    /// Whether the last session's workout was saved to Apple Health.
    private(set) var savedToHealth = false
    /// Accepted positions for the live map, oldest first.
    private(set) var trackPoints: [TrackPoint] = []
    private(set) var lastError: String?
    /// The latest distance alert (the sport's "alert every N" setting), for a banner and
    /// a haptic. Not recorded: alerts are a display feature, not session data.
    private(set) var distanceAlert: DistanceAlertEvent?
    /// The latest windsurfing run callout, for a banner and the last run (docs/metrics.md,
    /// "Run callouts", "On screen"). Not recorded, like distance alerts.
    private(set) var runCallout: RunCalloutEvent?
    /// The latest paddling target cue, for a banner where the badge is not on screen. Not
    /// recorded.
    private(set) var targetCue: TargetCueEvent?
    /// The latest lap or timed cue held back by what owns the audio (or water lock), for a
    /// short note. Distance alerts and run callouts carry their own outcome.
    private(set) var mutedCue: MutedCueEvent?
    /// This recording has spoken cues on, or paddling targets set: the live cue status.
    private(set) var hasSpokenCues = false
    private(set) var hasTargets = false
    /// Bearing, distance and time back to the launch point while its fix is fresh
    /// (docs/metrics.md "Back to launch"). Not recorded: a display feature, and not for
    /// navigation.
    private(set) var backToLaunch: BackToLaunchReadings?
    /// How many times the turnaround alert has fired this session (docs/metrics.md
    /// "Turnaround alert"); nil when the sport has it off. Not recorded.
    private(set) var turnaroundAlerts: Int?
    /// The user tapped "Heading back" on the turnaround alert, here or on a mirroring
    /// iPhone: no more alerts this session.
    private(set) var turnaroundHeadedBack = false
    /// Sailing: distance, bearing, VMG and time to the pinged windward mark and the laylines,
    /// while the fix is fresh (docs/metrics.md "Windward mark and laylines"). Not for
    /// navigation. The mark itself is recorded (`markPing` events).
    private(set) var windwardMark: WindwardMarkReadings?

    /// `windwardMark` as it stands at `now`: its laylines checked against the hold's deadline
    /// on the continuous clock at the moment of asking, so a screen drawn after the deadline
    /// (on waking, before `refreshWindwardMark` runs) never shows a cached layline.
    func windwardMark(at now: ContinuousClock.Instant) -> WindwardMarkReadings? {
        windwardMark?.asOf(now, holdUntil: windHoldUntil)
    }

    /// When the hold on the user's wind ends, on the continuous clock; nil without one.
    var windHoldUntil: ContinuousClock.Instant? {
        markTracker?.holdUntil.flatMap { until in holdClock.map { $0.instant(until) } }
    }
    /// Whether there is a mark, a ping in progress or just failed, and the user's wind.
    private(set) var markStatus = WindwardMarkStatus()
    /// Asking where the wind is from: after a good ping, or from the Mark page.
    private(set) var windPrompt: WindPrompt?
    /// The latest layline cue, for a banner.
    private(set) var laylineAlert: LaylineAlertEvent?
    /// Called with the session folder after a recording stops.
    var onFinish: ((URL) -> Void)?

    private let healthStore = HKHealthStore()
    /// Answers `workoutRecovery` in HealthKit's place, in tests.
    private let askForWorkout: (@Sendable (@escaping WorkoutRecovery<HKWorkoutSession>.Reply) -> Void)?
    private var writers: [RawFormat.Stream: RawStreamWriter] = [:]
    private var meta: RawFormat.Meta?
    private var folder: URL?
    private var location: LocationSource?
    private var motion: MotionSource?
    private var heading: HeadingSource?
    private var workout: WorkoutSource?
    /// The workout session held in its prepared state during a countdown; `start` begins it.
    private var prepared: (id: UUID, sport: Sport, workout: WorkoutSource)?
    /// Identifies the latest `prepare` call, so one that finishes after a cancel or start
    /// does not leave a session behind.
    private var prepareID: UUID?
    private var serviceSession: CLServiceSession?
    #if os(iOS)
        private var backgroundActivity: CLBackgroundActivitySession?
        /// The session was resumed before the app was on screen, where Core Location may not let
        /// `backgroundActivity` take effect: a new one is made once it is.
        private var renewsBackgroundActivity = false
        /// A resumed session has no position yet, and why that may last.
        private enum PositionWait {
            case waiting
            /// Core Location holds positions back until the app is opened.
            case notInUse
        }
        private var positionWait: PositionWait?
        /// Shown instead of "Recording" until a resumed session's first position (#423): after a
        /// relaunch in the background there may be none until the app is opened.
        var positionNote: String? {
            switch positionWait {
            case .waiting: "Waiting for GPS"
            case .notInUse: "Open MadeGood for GPS"
            case nil: nil
            }
        }
    #endif
    private var loops: [Task<Void, Never>] = []
    /// A workout failure reported while `start()` was still running.
    /// With the session it was about, so a session that `start` replaced afterwards (an
    /// ended prepared one) does not fail the start.
    private var startupInterruption: (message: String, source: WorkoutSource, generation: Int)?
    private var clockObserver: (any NSObjectProtocol)?
    /// The recording's monotonic clock; its uptime reading stays in memory.
    private var monotonicClock: RecorderClock?
    private var engine: SessionEngine?
    private var liveStrokes: LiveStrokes?
    private var liveSport: Sport?
    #if os(iOS)
        private let liveActivity = SessionActivityController()
    #endif
    /// The session the engine belongs to. Sensor callbacks carry the session they came
    /// from, so a late one from an earlier session never reaches this engine.
    private var liveSession: UUID?
    /// GPS fixes waiting for the motion analysis to catch up, and events behind them
    /// (`FixHold`).
    private enum Held {
        case fix(RawFormat.GPSLine)
        case event(SessionEvent)
    }
    private var heldFixes = FixHold<Held>()
    /// Unix time of the session start; engine times are seconds since it.
    private var startUnix = 0.0
    /// The windward mark's hold clock this recording, which counts the device's sleep.
    private var holdClock: HoldClock?
    /// Refreshes the windward mark's readings the moment the hold on the user's wind ends.
    private var holdExpiry: (until: Double, task: Task<Void, Never>)?
    /// The stop's time on the engine's clock while `stop()` runs, nil otherwise.
    private var stoppedAt: Double?
    /// Fixes and the workout's heart-rate readings not yet read by the engine.
    private var fixInbox = DeliveryInbox<RawFormat.GPSLine>()
    private var heartRateInbox = DeliveryInbox<RawFormat.HRLine>()
    /// How many of the engine's generated events are already in events.ndjson.
    private var writtenGeneratedEvents = 0

    /// The latest new personal record, for the watch's banner (its haptic plays when it is
    /// set; it is never spoken). Never set on the iPhone (`playsLiveRecordAlerts`). Not
    /// recorded: a display feature.
    private(set) var personalRecordAlert: PersonalRecordAlertEvent?

    struct PersonalRecordAlertEvent: Equatable, Identifiable {
        /// Numbered with the cue events below.
        var id: Int
        var alert: PersonalRecordAlert
    }

    struct DistanceAlertEvent: Equatable, Identifiable {
        /// Counts alerts in the session, so the same distance twice is still a change.
        var id: Int
        /// The milestone reached, m.
        var distance: Double
        /// What became of its spoken cue.
        var cue: CueOutcome = .notSpoken

        /// What the watch's and the iPhone's live screens do when `distanceAlert` changes:
        /// play the alert's haptic, through `HapticGate`, which drops it after a
        /// man-overboard press that released the fix passing the milestone (#296).
        @MainActor
        static func changed(to alert: Self?, haptics: HapticGate = .shared) {
            if alert != nil { haptics.play(.distanceAlert) }
        }
    }

    /// Runs called out together (normally one).
    struct RunCalloutEvent: Equatable, Identifiable {
        /// Counts banner events in the session, so each callout is a change.
        var id: Int
        var callouts: [RunCallout]
        /// What became of the sentence.
        var cue: CueOutcome
    }

    /// A target cue as its haptic played.
    struct TargetCueEvent: Equatable, Identifiable {
        var id: Int
        var metric: LiveTargets.Metric
        var cue: TargetCue
        /// The metric's value when judged: spm, or m/s.
        var value: Double?
    }

    /// A lap or timed cue that was held back.
    struct MutedCueEvent: Equatable, Identifiable {
        var id: Int
        var reason: CueMuteReason
    }

    /// Numbers the cue events above.
    private var cueEvents = 0
    private func nextCueEvent() -> Int {
        cueEvents += 1
        return cueEvents
    }

    /// Notes a lap or timed cue held back, for the live screens.
    private func noteMuted(_ outcome: CueOutcome?) {
        guard case .muted(let reason) = outcome else { return }
        mutedCue = MutedCueEvent(id: nextCueEvent(), reason: reason)
    }

    /// A layline cue as its haptic played.
    struct LaylineAlertEvent: Equatable, Identifiable {
        /// Counts banner events in the session, so the same layline twice is still a change.
        var id: Int
        var side: LaylineSide
        /// The distance to the mark, m.
        var distance: Double
        /// What became of the sentence.
        var cue: CueOutcome
        /// The wind the layline was laid on, degrees true: its banner goes once the readings
        /// show another wind or none.
        var windFrom: Double? = nil
        /// When the hold on that wind ends, on the continuous clock: its banner goes then,
        /// whatever the readings show.
        var holdUntil: ContinuousClock.Instant? = nil
    }

    private var distanceAlertTracker: DistanceAlert?
    /// Spoken cues for this recording; nil when the sport has them off.
    private var cues: SessionCues?
    private var liveTargets: LiveTargets?
    private var returnToLaunch: ReturnToLaunch?
    private var turnaround: TurnaroundAlert?
    /// The session's running bests against the personal records (docs/metrics.md "New
    /// record alert"); nil on the iPhone and when the sport's record alert is off. Not
    /// observed, and only ever mutated in place, never copied out and back at each fix.
    /// Internal so tests can install one.
    @ObservationIgnored var recordAlerts: SessionRecordAlerts?
    /// Whether this device plays live record alerts: the watch only (a haptic and a banner).
    /// An iPhone recording shows its records in the session summary and the records page.
    nonisolated static var playsLiveRecordAlerts: Bool {
        #if os(watchOS)
            true
        #else
            false
        #endif
    }
    /// Set the moment any safety event fires on this device during this recording (a
    /// man-overboard press or a "Turn back": `SafetyEvents`), and never cleared before the
    /// next recording. From then on no record alert plays, and a record banner showing comes
    /// down; records are still computed, saved and shown in the session summary
    /// (docs/metrics.md "New record alert"). Observed: the live banners drop a record banner
    /// when it sets.
    private(set) var safetyLatched = false
    /// `SafetyEvents.count` when this recording started.
    @ObservationIgnored private var safetyEventsAtStart = 0
    /// The windward mark, for sports that track sailing.
    private var markTracker: WindwardMarkTracker?
    /// Finishes a ping whose window ends without a fix to close it.
    private var pingTimer: Task<Void, Never>?
    /// What a recovery needs besides the recording (#315, #423), kept in its folder as it
    /// changes; nil for an iPhone session with no workout, which HealthKit can't hand back.
    @ObservationIgnored private var liveState: SessionLiveState?
    /// Lines in the recording before this launch, for `counts`.
    @ObservationIgnored private var recoveredCounts = Counts()

    init(askForWorkout: (@Sendable (@escaping WorkoutRecovery<HKWorkoutSession>.Reply) -> Void)? = nil) {
        self.askForWorkout = askForWorkout
    }

    var isRecording: Bool {
        if case .recording = state { true } else { false }
    }

    /// A new recording's alerts, cues, targets and safety latch, all clear. Live record
    /// alerts only where `liveRecordAlerts` (the watch).
    private func startAlerts(
        sport: Sport, settings: SportSettings, records: @escaping @MainActor () -> [PersonalRecordKind: Double],
        haptic: @escaping @MainActor (Haptics.Event) -> Void = { Haptics.play($0) }, speaker: CueSpeaker? = nil,
        liveRecordAlerts: Bool = SessionRecorder.playsLiveRecordAlerts
    ) {
        distanceAlert = nil
        clearCueEvents()
        distanceAlertTracker = DistanceAlert(interval: settings.distanceAlertMetres(for: sport))
        cues = SessionCues(sport: sport, settings: settings, speaker: speaker)
        recordAlerts =
            liveRecordAlerts
            ? SessionRecordAlerts(sport: sport, settings: settings, records: records, haptic: haptic) : nil
        resetSafetyLatch()
        personalRecordAlert = nil
        let targets = LiveTargets(settings: settings, sport: sport)
        liveTargets = targets.isEmpty ? nil : targets
        hasSpokenCues = cues != nil
        hasTargets = liveTargets != nil
        if hasSpokenCues { CueSpeaker.shared.refreshMuteReason() }
        targetZones = LiveTargets.Zones()
        returnToLaunch = ReturnToLaunch()
        turnaround = TurnaroundAlert(budget: settings.turnaroundSeconds, config: .standard(for: sport))
        turnaroundAlerts = turnaround == nil ? nil : 0
        turnaroundHeadedBack = false
        backToLaunch = nil
        markTracker = UserSettings.profile(for: sport).tracksSailing ? WindwardMarkTracker() : nil
        windwardMark = nil
        markStatus = WindwardMarkStatus()
        windPrompt = nil
        laylineAlert = nil
        pingTimer?.cancel()
    }

    // MARK: Start

    /// For a countdown: puts a workout session for `sport` into its prepared state, which
    /// keeps the watch app running (and its countdown haptics on time) with the wrist
    /// down. `start` begins this session; `cancelPrepared` ends it. Returns this
    /// preparation's ID for `cancelPrepared(_:)`, or nil if it did nothing.
    /// `startWorkout` also starts the session's activity now (an Action button press must
    /// start a workout within 30 s); data is still collected only from `start`.
    @discardableResult
    func prepare(sport: Sport, startWorkout: Bool = false) async -> UUID? {
        guard state == .idle, WorkoutSource.isAvailable, !DemoFeed.isEnabled else { return nil }
        cancelPrepared()
        let id = UUID()
        prepareID = id
        if !startWorkout {
            // Asks for Health access before the start, so the prompt never delays it.
            try? await WorkoutSource.requestAuthorization(store: healthStore)
            guard prepareID == id, state == .idle else { return nil }
        }
        prepareID = nil
        let workout = makeWorkout()
        do {
            try workout.prepare(sport: sport, startActivity: startWorkout)
            prepared = (id, sport, workout)
        } catch {
            // Not fatal: `start` creates the session itself.
            print("SessionRecorder: preparing the workout failed: \(error)")
        }
        // The Action button needs the workout running first: a permission prompt (say, for
        // a type a later version adds) must not hold it past Apple's 30 s.
        if startWorkout { try? await WorkoutSource.requestAuthorization(store: healthStore) }
        return id
    }

    /// Ends the prepared workout session (or the pending preparation) if it is the one
    /// `prepare` returned `id` for; a newer one is left alone.
    func cancelPrepared(_ id: UUID) {
        guard prepared?.id == id || prepareID == id else { return }
        cancelPrepared()
    }

    /// Ends any prepared workout session (the countdown was canceled).
    func cancelPrepared() {
        prepareID = nil
        prepared?.workout.cancel()
        prepared = nil
    }

    /// The prepared workout if it is for `sport`; any other is ended.
    private func takePrepared(for sport: Sport) -> WorkoutSource? {
        prepareID = nil
        guard let prepared else { return nil }
        self.prepared = nil
        if prepared.sport == sport { return prepared.workout }
        prepared.workout.cancel()
        return nil
    }

    private func makeWorkout() -> WorkoutSource {
        WorkoutSource(store: healthStore) { [weak self] source, message, generation in
            Task { @MainActor in
                // Queued before a replacement session started: not about the current one.
                guard source.isCurrent(generation: generation) else { return }
                await self?.workoutInterrupted(message, source: source, generation: generation)
            }
        } onRemoteData: { [weak self] packets in
            Task { @MainActor in self?.receiveFromMirror(packets) }
        }
    }

    /// Commands from the iPhone mirroring this recording (`WorkoutMirrorCommand`), for this
    /// session only.
    private func receiveFromMirror(_ packets: [Data]) {
        let decoder = JSONDecoder()
        for packet in packets {
            guard let command = try? decoder.decode(WorkoutMirrorCommand.self, from: packet),
                command.sessionID == liveSession
            else { continue }
            switch command.kind {
            case .turnaroundHeadingBack: headBackFromTurnaround(confirm: false)
            }
        }
    }

    /// Reserve the recorder synchronously before authorization or any other async work.
    func start(sport: Sport) {
        guard state == .idle else { return }
        state = .starting
        Task { await startRecording(sport: sport) }
    }

    private func startRecording(sport: Sport) async {
        let preparedWorkout = takePrepared(for: sport)
        startupInterruption = nil
        lastError = nil
        counts = Counts()
        recoveredCounts = Counts()

        // Ask for location while the app is in use (shows the prompt the first time).
        let demo = DemoFeed.isEnabled
        if !demo { serviceSession = CLServiceSession(authorization: .whenInUse) }
        if WorkoutSource.isAvailable, !demo {
            do {
                try await WorkoutSource.requestAuthorization(store: healthStore)
            } catch {
                lastError = "Health access failed: \(error.localizedDescription)"
            }
        }

        #if os(iOS)
            // A watch workout can attach while the phone is asking for authorization.
            if WatchWorkoutMirror.shared.isAttached {
                preparedWorkout?.cancel()
                serviceSession?.invalidate()
                serviceSession = nil
                state = .idle
                return
            }
        #endif

        let sessionId = UUID()
        let startedAt = Date()
        let recorderClock = RecorderClock(startedAt: startedAt, uptime: ProcessInfo.processInfo.systemUptime)
        let holdClock = HoldClock()
        let folder = RecordingStore.folder(for: sessionId)
        // Before the folder exists, so the watch never sends or deletes it while recording.
        RecordingTransfer.shared.markActive(folder, true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            lastError = "Could not create the recording folder: \(error.localizedDescription)"
            RecordingTransfer.shared.markActive(folder, false)
            preparedWorkout?.cancel()
            state = .idle
            return
        }
        self.folder = folder

        // The session's monotonic clock (raw format 2): boot-time readings become absolute
        // times from here on, and only those are written (docs/formats.md, "Clocks").
        let clock = recorderClock.base
        monotonicClock = recorderClock
        self.holdClock = holdClock
        // A watch writes a version its phone reads (docs/formats.md, "Which version a device
        // writes"); every file of the recording uses the same one.
        let version = RecordingTransfer.recordingVersion()
        let profile = UserSettings.profile(for: sport)
        let meta = RawFormat.Meta(
            sessionId: sessionId, sport: sport, startedAt: clock.startUnix,
            device: DeviceInfo.current, app: DeviceInfo.app,
            requestedRates: ["gps": 1, "motion": Self.motionRate, "heading": 1 / RawFormat.Resolution.headingInterval],
            version: version, analysisSettings: .init(profile: profile))
        self.meta = meta
        writeMeta()
        // The live distance bests only feed the watch's new record alert (session detail
        // replays them): on the iPhone, or with the alert off, the engine does not track them.
        var liveProfile = profile
        liveProfile.tracksDistanceBests =
            profile.tracksDistanceBests && Self.playsLiveRecordAlerts && UserSettings.settings(for: sport).recordAlert
        engine = SessionEngine(profile: liveProfile)
        liveSession = sessionId
        heldFixes = FixHold()
        startUnix = clock.startUnix
        stoppedAt = nil
        let fixInbox = DeliveryInbox<RawFormat.GPSLine>()
        let heartRateInbox = DeliveryInbox<RawFormat.HRLine>()
        self.fixInbox = fixInbox
        self.heartRateInbox = heartRateInbox
        writtenGeneratedEvents = 0
        metrics = engine?.snapshot
        let liveStrokes = sport.isPaddling ? LiveStrokes(sport: sport, clock: clock) : nil
        self.liveStrokes = liveStrokes
        strokes = liveStrokes?.snapshot()
        #if os(watchOS)
            windsurf = nil
        #endif
        trackPoints = []
        // Read at every check, not once: records the iPhone sends mid-session count at once.
        startAlerts(
            sport: sport, settings: UserSettings.settings(for: sport),
            records: { PersonalRecordsStore.shared.records(for: sport) })
        // Before the workout starts: from then on HealthKit can hand it back.
        liveState = SessionLiveState(turnaroundBudget: turnaround?.budget)
        liveState?.save(to: folder)

        let writers = Dictionary(
            uniqueKeysWithValues: RawFormat.Stream.allCases.map {
                ($0, RawStreamWriter(stream: $0, folder: folder, version: version))
            })
        self.writers = writers

        // A workout session keeps the app running with the screen off (watch and iPhone).
        if WorkoutSource.isAvailable, !demo, let hrWriter = writers[.hr] {
            let workout = preparedWorkout ?? makeWorkout()
            do {
                try await workout.start(
                    sport: sport, sessionID: sessionId, at: startedAt, writer: hrWriter, clock: recorderClock
                ) { [weak self] line in
                    heartRateInbox.post(line)
                    Task { @MainActor in self?.ingestDeliveredHeartRate(session: sessionId) }
                }
                if let interruption = startupInterruption,
                    interruption.source.isCurrent(generation: interruption.generation)
                {
                    // It failed while starting; don't rely on it.
                    await workout.stop(at: Date())
                    lastError = interruption.message
                } else {
                    self.workout = workout
                }
            } catch {
                workout.cancel()
                lastError = "Workout session failed: \(error.localizedDescription)"
            }
        }
        #if os(iOS)
            // Collection startup also suspends. No local samples have started yet, so
            // hand the UI to the watch if its mirror attached in that window.
            if WatchWorkoutMirror.shared.isAttached {
                await workout?.stop(at: Date())
                workout = nil
                abandonStart(folder: folder)
                return
            }
            // Health access refused, say: after a crash there is nothing to go on with, so the
            // recording is not held back to ask.
            if workout == nil, !demo {
                liveState = nil
                SessionLiveState.remove(from: folder)
            }
        #endif
        #if os(watchOS)
            // Without a workout the watch suspends the app when the wrist drops, so a
            // recording would silently stop. Don't start one.
            if workout == nil, !demo {
                if lastError == nil {
                    lastError = "Health is unavailable, so the watch can't record in the background."
                }
                abandonStart(folder: folder)
                return
            }
        #endif
        #if os(iOS)
            // Not for the demo feed: a background activity session asks for location the
            // first time, which interrupted synthetic UI tests with the system prompt.
            if !demo { backgroundActivity = CLBackgroundActivitySession() }
        #endif

        startSensors(session: sessionId, sport: sport, clock: recorderClock)

        writers[.events]?.append(RawFormat.EventLine(ts: clock.startUnix, mono: clock.startUnix, type: .start))
        if sport == .sailing {
            // The start line in use, pinged during the countdown (docs/formats.md, events).
            for ping in StartLineController.shared.pingsToRecord {
                writers[.events]?.append(
                    RawFormat.EventLine(
                        ts: clock.startUnix, mono: clock.startUnix, type: .linePing, data: ping.eventData(age: clock.startUnix - ping.time)))
            }
        }
        startLoops()
        state = .recording(sessionId: sessionId, startedAt: startedAt, sport: sport)
        liveSport = sport
        #if os(iOS)
            liveActivity.start(sport: sport, startedAt: startedAt)
        #elseif os(watchOS)
            if let primary = workout?.sessionForMirroring {
                startMirroring(primary, sessionID: sessionId, sport: sport)
            }
        #endif
    }

    /// Starts the location, motion and heading streams, or the demo feed in their place.
    /// `resumedAt`: a recovered session's, on the monotonic clock; the demo and the fixes
    /// taken start there.
    private func startSensors(session: UUID, sport: Sport, clock: RecorderClock, resumedAt: Double? = nil) {
        guard !DemoFeed.isEnabled else {
            startDemoFeed(session: session, sport: sport, resumedAt: resumedAt)
            return
        }
        let fixInbox = fixInbox
        if let writer = writers[.gps] {
            let location = LocationSource(
                writer: writer, clock: clock, notBefore: resumedAt ?? -.infinity,
                onFix: { [weak self] line in
                    fixInbox.post(line)
                    Task { @MainActor in self?.ingestDeliveredFixes(session: session) }
                },
                onIssue: { issue in
                    // MOB surfaces say why fixes stopped (PLAN §5).
                    Task { @MainActor in ManOverboard.shared.setRecorderLocationIssue(issue) }
                },
                onNotInUse: { [weak self] notInUse in
                    #if os(iOS)
                        Task { @MainActor in self?.positionsHeldBack(notInUse, session: session) }
                    #endif
                })
            location.start()
            self.location = location
        }
        if let writer = writers[.motion] {
            let motion = MotionSource(writer: writer, clock: clock.base) { [liveStrokes] line in liveStrokes?.ingest(line) }
            motion.start(rate: Self.motionRate)
            self.motion = motion
        }
        if let writer = writers[.heading] {
            let heading = HeadingSource(writer: writer, clock: clock)
            heading.start()
            self.heading = heading
        }
    }

    // MARK: Recovery (#315, #423)

    /// Holds the recorder while HealthKit is asked for the workout of a session the app was
    /// recording when it stopped, so nothing else starts. `recover` or `endRecovery` follows.
    func beginRecovery() -> Bool {
        guard state == .idle else { return false }
        cancelPrepared()
        startupInterruption = nil
        lastError = nil
        state = .starting
        #if os(iOS)
            holdLocation()
        #endif
        return true
    }

    #if os(iOS)
        /// Takes the location sessions the app had when it stopped back at once, before
        /// HealthKit is asked: Core Location ends a background activity session that is not
        /// resumed immediately at the next launch, and then no position arrives until the app
        /// is opened. Not before the user has allowed location: that would ask.
        private func holdLocation() {
            guard !DemoFeed.isEnabled, Self.isLocationAuthorized else { return }
            serviceSession = CLServiceSession(authorization: .whenInUse)
            backgroundActivity = CLBackgroundActivitySession()
        }

        private func releaseLocation() {
            backgroundActivity?.invalidate()
            backgroundActivity = nil
            serviceSession?.invalidate()
            serviceSession = nil
        }

        private static var isLocationAuthorized: Bool {
            [.authorizedAlways, .authorizedWhenInUse].contains(CLLocationManager().authorizationStatus)
        }

        private func renewBackgroundActivity() {
            let old = backgroundActivity
            backgroundActivity = CLBackgroundActivitySession()
            old?.invalidate()
        }

        /// Core Location holds a resumed session's positions back, or no longer does.
        private func positionsHeldBack(_ held: Bool, session: UUID) {
            guard session == liveSession, positionWait != nil else { return }
            positionWait = held ? .notInUse : .waiting
        }

        /// What a session resumed in the background could not have yet.
        func appBecameActive() {
            guard case .recording(_, let startedAt, let sport) = state else { return }
            if renewsBackgroundActivity {
                renewsBackgroundActivity = false
                renewBackgroundActivity()
            }
            liveActivity.appBecameActive(metrics, sport: sport, startedAt: startedAt, note: positionNote)
        }

        /// Ends the Live Activity of a session that does not go on.
        func endLeftoverActivities() { liveActivity.endLeftovers() }
    #endif

    /// The workout HealthKit kept running. A countdown's prepared one, or one about to be,
    /// is in use too.
    @ObservationIgnored private(set) lazy var workoutRecovery = WorkoutRecovery<HKWorkoutSession>(
        ask: { [healthStore, askForWorkout] answer in
            if let askForWorkout { return askForWorkout(answer) }
            // `-demoRecoverWaits`: no answer.
            if !DemoFeed.isEnabled { WorkoutSource.askForActiveSession(store: healthStore, answer: answer) }
        },
        isInUse: { [weak self] in self?.holdsWorkout ?? false },
        end: { $0.end() },
        needsAnswer: UserDefaults.standard.bool(forKey: Self.workoutNeedsAnswerKey),
        save: { if !DemoFeed.isEnabled { UserDefaults.standard.set($0, forKey: Self.workoutNeedsAnswerKey) } })

    /// `WorkoutRecovery.needsAnswer`, kept because the next launch has no recording to go on
    /// with and so would not ask.
    private static let workoutNeedsAnswerKey = "recorder.workoutNeedsAnswer"

    /// Whether a workout session of this recorder's exists or is on its way.
    var holdsWorkout: Bool {
        state != .idle || workout != nil || prepared != nil || prepareID != nil || isCountingDown()
    }

    /// Whether a countdown runs, whose workout may not be prepared yet or could not be. Set on
    /// the iPhone by `SessionController`.
    @ObservationIgnored var isCountingDown: () -> Bool = { false }

    func endRecovery() {
        guard state == .starting else { return }
        #if os(iOS)
            releaseLocation()
        #endif
        state = .idle
    }

    /// Goes on with the recording in `folder`, under the same session ID, with the workout
    /// HealthKit kept running (docs/formats.md, "Continuing a recording"). False when it can't,
    /// with the recording as any interrupted one and the workout ended and not saved.
    /// Follows `beginRecovery`; the folder is already marked active.
    /// Without a workout only for the demo feed and tests, which pass `sensors` false and can
    /// end it with `checkWorkout`, called just before and just after the gap is written.
    func recover(
        _ folder: URL, workout session: HKWorkoutSession?, sensors: Bool = true,
        checkWorkout: () throws -> Void = {}
    ) async -> Bool {
        let workout = session.map { session in
            let workout = makeWorkout()
            workout.adopt(session)
            return workout
        }
        do {
            let meta = try RawSessionReader.readMeta(folder: folder)
            let startedAt = Date(timeIntervalSince1970: meta.startedAt)
            if let workout {
                guard workout.isWorkout(startedAt: startedAt) else { throw RecoveryError.anotherWorkout }
                try checkRunning(workout)
            }
            #if os(iOS)
                // Turning location off for the app is one way iOS ends it. Nothing would be
                // measured from here on.
                if sensors, !DemoFeed.isEnabled, !Self.isLocationAuthorized { throw RecoveryError.noLocation }
            #endif
            let settings = UserSettings.settings(for: meta.sport)
            let saved = SessionLiveState.load(from: folder)
            // The budget the session started with. A recording with no saved state (from an
            // earlier version of the app) takes the setting.
            let budget = saved.map(\.turnaroundBudget) ?? settings.turnaroundSeconds
            var turnaround = TurnaroundAlert(budget: budget, config: .standard(for: meta.sport))
            if let saved { turnaround?.progress = saved.turnaround }
            let alert = turnaround
            let distanceBests = Self.playsLiveRecordAlerts && settings.recordAlert
            let read = try await Task.detached(priority: .userInitiated) {
                try RebuiltSession(folder: folder, turnaround: alert, distanceBests: distanceBests)
            }.value
            // HealthKit can end the workout meanwhile. The recording then stays as it was.
            try checkWorkout()
            try checkRunning(workout)
            // The gap is on disk when this returns, before any sensor starts. HealthKit was
            // told of a pause or resume the moment it took effect, so its state wins over the
            // recording, which can have lost the last seconds before the app stopped.
            let rebuilt = try await Task.detached(priority: .userInitiated) {
                var rebuilt = read
                try rebuilt.goOn(paused: workout?.isPaused)
                return rebuilt
            }.value
            do {
                try checkWorkout()
                try checkRunning(workout)
            } catch {
                await Task.detached {
                    do { try rebuilt.gap?.undo() } catch {
                        print("SessionRecorder: the recording ends with the gap: \(error)")
                    }
                }.value
                throw error
            }
            // Nothing below can fail.
            var liveState = saved ?? SessionLiveState(turnaroundBudget: turnaround?.budget)
            liveState.recoveries += 1
            liveState.save(to: folder)
            self.liveState = liveState
            goOn(with: rebuilt, in: folder, workout: workout, settings: settings, sensors: sensors)
            return true
        } catch {
            print("SessionRecorder: recovering the session failed: \(error)")
            await workout?.stop(at: Date())
            return false
        }
    }

    /// Throws when HealthKit has ended the workout being recovered.
    private func checkRunning(_ workout: WorkoutSource?) throws {
        if let interruption = startupInterruption, interruption.source.isCurrent(generation: interruption.generation) {
            throw RecoveryError.workoutEnded(interruption.message)
        }
        if let workout, !workout.isActive { throw RecoveryError.workoutEnded("The workout is not running.") }
    }

    private enum RecoveryError: Error {
        /// HealthKit's workout is not this recording's.
        case anotherWorkout
        case workoutEnded(String)
        case noLocation
    }

    /// `startRecording` for a session that is already part recorded.
    private func goOn(
        with rebuilt: RebuiltSession, in folder: URL, workout: WorkoutSource?, settings: SportSettings,
        sensors: Bool
    ) {
        let meta = rebuilt.meta
        let (sessionId, sport) = (meta.sessionId, meta.sport)
        let startedAt = Date(timeIntervalSince1970: meta.startedAt)
        let clock = rebuilt.clock
        if sensors, !DemoFeed.isEnabled {
            #if os(iOS)
                // `beginRecovery` took them back at launch.
                if serviceSession == nil { serviceSession = CLServiceSession(authorization: .whenInUse) }
                if UIApplication.shared.applicationState == .active {
                    renewBackgroundActivity()
                } else {
                    if backgroundActivity == nil { backgroundActivity = CLBackgroundActivitySession() }
                    renewsBackgroundActivity = true
                }
            #else
                serviceSession = CLServiceSession(authorization: .whenInUse)
            #endif
        }

        let writers = Dictionary(
            uniqueKeysWithValues: RawFormat.Stream.allCases.map {
                ($0, RawStreamWriter(stream: $0, folder: folder, version: meta.version))
            })
        let resumed = rebuilt.resumed ?? clock.readNow()

        self.folder = folder
        self.meta = meta
        self.writers = writers
        monotonicClock = clock
        holdClock = HoldClock()
        engine = rebuilt.engine
        liveStrokes = rebuilt.liveStrokes
        liveSession = sessionId
        startUnix = meta.startedAt
        stoppedAt = nil
        heldFixes = FixHold()
        fixInbox = DeliveryInbox()
        let heartRateInbox = DeliveryInbox<RawFormat.HRLine>()
        self.heartRateInbox = heartRateInbox
        #if os(watchOS)
            windsurf = nil
        #endif
        trackPoints = []
        for line in rebuilt.route { appendTrackPoint(TrackPoint(latitude: line.lat, longitude: line.lon)) }
        recoveredCounts = Counts(
            gps: rebuilt.continuation.session.gps.count, motion: rebuilt.motionCount,
            hr: rebuilt.continuation.session.hr.count, heading: rebuilt.continuation.session.heading.count,
            marks: rebuilt.continuation.session.events.count { $0.type == .mark })
        counts = recoveredCounts
        writtenGeneratedEvents = rebuilt.writtenGeneratedEvents
        writeGeneratedEvents(rebuilt.engine.generatedEvents)

        restoreAlerts(from: rebuilt, settings: settings, elapsed: resumed.mono - startUnix)

        if let workout, let writer = writers[.hr] {
            workout.resume(
                sessionID: sessionId, startedAt: startedAt, route: rebuilt.route, pause: rebuilt.workoutPause,
                lastHeartRate: rebuilt.continuation.session.hr.last.map {
                    Date(timeIntervalSince1970: rebuilt.continuation.wallTime(at: $0.t))
                },
                writer: writer, clock: clock
            ) { [weak self] line in
                heartRateInbox.post(line)
                Task { @MainActor in self?.ingestDeliveredHeartRate(session: sessionId) }
            }
            self.workout = workout
        }
        #if os(iOS)
            positionWait = sensors ? .waiting : nil
        #endif
        if sensors { startSensors(session: sessionId, sport: sport, clock: clock, resumedAt: resumed.mono) }
        startLoops()
        state = .recording(sessionId: sessionId, startedAt: startedAt, sport: sport)
        liveSport = sport
        #if os(iOS)
            liveActivity.resume(metrics, sport: sport, startedAt: startedAt, note: positionNote)
        #elseif os(watchOS)
            if let primary = workout?.sessionForMirroring {
                startMirroring(primary, sessionID: sessionId, sport: sport)
            }
        #endif
    }

    /// The alerts, cues and aids as they stood: nothing already announced is announced again.
    private func restoreAlerts(from rebuilt: RebuiltSession, settings: SportSettings, elapsed: Double) {
        let sport = rebuilt.meta.sport
        startAlerts(
            sport: sport, settings: settings, records: { PersonalRecordsStore.shared.records(for: sport) })
        let metrics = rebuilt.engine.snapshot
        self.metrics = metrics
        updateStrokes()
        _ = distanceAlertTracker?.update(distance: metrics.distance)
        cues?.catchUp(to: metrics, elapsed: elapsed)
        recordAlerts?.catchUp(to: metrics)
        returnToLaunch = rebuilt.returnToLaunch
        turnaround = rebuilt.turnaround
        turnaroundAlerts = turnaround?.alerts
        turnaroundHeadedBack = turnaround?.headedBackAt != nil
        if liveState?.safetyLatched == true { latchSafety() }
        if markTracker != nil, let mark = rebuilt.windwardMark {
            // The user's wind is not recorded: the Mark page asks for it again.
            markTracker = WindwardMarkTracker(mark: mark)
            refreshMarkStatus()
        }
        refreshBackToLaunch()
    }

    /// Keeps what a recovery needs besides the recording, when it changed.
    private func saveLiveState() {
        guard var state = liveState, let folder else { return }
        state.turnaround = turnaround?.progress ?? state.turnaround
        state.safetyLatched = safetyLatched
        guard state != liveState else { return }
        liveState = state
        state.save(to: folder)
    }

    #if os(watchOS)
        private func startMirroring(_ primary: HKWorkoutSession, sessionID: UUID, sport: Sport) {
            loops.append(Task { [weak self] in
                guard !Task.isCancelled else { return }
                do {
                    try await primary.startMirroringToCompanionDevice()
                } catch {
                    // Recording and the eventual file handoff do not depend on a mirror.
                    return
                }

                let encoder = JSONEncoder()
                var sequence = self?.liveState?.firstMirrorSequence ?? 0
                while !Task.isCancelled {
                    // Stamped before the readings are aged, so both err old, never young.
                    let sentAt = Date()
                    guard let readings = self?.mirrorReadings(for: sessionID) else { return }
                    sequence += 1
                    let snapshot = WorkoutMirrorSnapshot(
                        sessionID: sessionID, sequence: sequence, sport: sport, sentAt: sentAt, readings: readings,
                        manOverboard: ManOverboard.shared.mark, manOverboardMarks: ManOverboard.shared.marks,
                        manOverboardCleared: ManOverboard.shared.clearedMarkIDs)
                    if let data = try? encoder.encode(snapshot) {
                        // HealthKit reconnects on its own. Send the latest snapshot on the
                        // next tick rather than replaying samples after a dropped link.
                        try? await primary.sendToRemoteWorkoutSession(data: data)
                    }
                    try? await Task.sleep(for: .seconds(1))
                }
            })
        }

        /// The readings to send now. Back to launch is aged to the session clock now, not to
        /// the last tick.
        private func mirrorReadings(for sessionID: UUID) -> LiveReadings? {
            guard liveSession == sessionID, isRecording, let metrics, let clock = monotonicClock else { return nil }
            return LiveReadings.mirrored(
                metrics, strokes: strokes, targets: targetZones, returnToLaunch: returnToLaunch,
                turnaround: turnaround, turnaroundAlerts: turnaroundAlerts, windwardMark: markTracker,
                sessionTime: clock.readNow().mono - startUnix)
        }
    #endif

    /// Undoes a start that cannot continue: nothing has been recorded yet.
    private func abandonStart(folder: URL) {
        engine = nil
        liveStrokes = nil
        strokes = nil
        liveSession = nil
        metrics = nil
        writers = [:]
        meta = nil
        self.folder = nil
        liveState = nil
        try? FileManager.default.removeItem(at: folder)
        RecordingTransfer.shared.markActive(folder, false)
        serviceSession?.invalidate()
        serviceSession = nil
        state = .idle
    }

    /// The workout failed or ended on its own. On the watch that means no more background
    /// time, so the recording is finished cleanly with what it has; the iPhone keeps
    /// recording on its background location session and shows the warning.
    private func workoutInterrupted(_ message: String, source: WorkoutSource, generation: Int) async {
        if state == .starting {
            startupInterruption = (message, source, generation)
            return
        }
        guard isRecording else { return }
        lastError = message
        #if os(watchOS)
            await stop()
            lastError = message + " The recording was saved up to this point."
        #endif
    }

    // MARK: During

    func mark() {
        guard isRecording, let now = monotonicClock?.readNow() else { return }
        writers[.events]?.append(RawFormat.EventLine(ts: now.unix, mono: now.mono, type: .mark))
        counts.marks += 1
    }

    func lap() {
        guard isRecording else { return }
        // The lap this press closes, before the engine moves on to the next.
        let index = metrics?.currentLap.index ?? 1
        userEvent(.lap)
        noteMuted(cues?.lap(index: index, metrics: metrics, strokes: strokes))
    }

    /// Records a man-overboard press (PLAN §5, `SessionController.markManOverboard`) as a
    /// `mob` event with the marked position, how old it was, when it was measured
    /// relative to the press, its accuracy and whether the pin is approximate; or without
    /// a position when the press is still waiting for the first fix.
    func recordManOverboard(_ result: ManOverboard.MarkResult) {
        guard isRecording, let now = monotonicClock?.readNow() else { return }
        var data: [String: JSONValue]?
        if case .marked(let mark) = result {
            data = [
                "lat": .number(mark.latitude), "lon": .number(mark.longitude),
                "positionAge": .number((mark.positionAge * 10).rounded() / 10),
                "positionOffset": .number((mark.positionOffset * 10).rounded() / 10),
                "approximate": .bool(mark.isApproximatePin),
            ]
            if let accuracy = mark.positionAccuracy { data?["hacc"] = .number((accuracy * 10).rounded() / 10) }
        }
        writers[.events]?.append(RawFormat.EventLine(ts: now.unix, mono: now.mono, type: .mob, data: data))
        ingest(.event(SessionEvent(t: now.mono - startUnix, type: .mob, data: data)))
        // The wind question never stands between the sailor and the way back.
        dismissWindPrompt()
    }

    // MARK: Windward mark

    /// Whether this session can ping a windward mark (sports that track sailing).
    var canPingMark: Bool { isRecording && markTracker != nil }

    /// Pings the windward mark at the current position, averaged over the fixes from
    /// `PositionPingAverager.lookBack` before to `lookAhead` after the press, as the start
    /// line's ends. A good ping replaces the mark; a failed one keeps it.
    func pingMark() {
        guard isRecording, markTracker?.pending == nil, let now = monotonicClock?.readNow() else { return }
        markTracker?.startPing(at: now.mono - startUnix)
        markStatus.pingFailed = false
        refreshMarkStatus()
        Haptics.play(.mark)
        pingTimer?.cancel()
        pingTimer = Task { [weak self] in
            // A little past the window, for a fix still on its way.
            try? await Task.sleep(for: .seconds(PositionPingAverager.lookAhead + 1))
            guard !Task.isCancelled, let self, self.isRecording else { return }
            if let outcome = self.markTracker?.finishPing() { self.pingFinished(outcome) }
        }
    }

    /// Clears the mark (after the watch's confirmation), recording that it was cleared.
    func clearMark() {
        guard isRecording, markTracker?.mark != nil || markTracker?.pending != nil,
            let now = monotonicClock?.readNow()
        else { return }
        pingTimer?.cancel()
        markTracker?.clear()
        markStatus.pingFailed = false
        writers[.events]?.append(RawFormat.EventLine(ts: now.unix, mono: now.mono, type: .markPing))
        refreshWindwardMark()
        refreshMarkStatus()
    }

    private func pingFinished(_ outcome: WindwardMarkTracker.PingOutcome) {
        pingTimer?.cancel()
        switch outcome {
        case .marked(let mark):
            if let now = monotonicClock?.readNow() {
                // The mark in use from now on (docs/formats.md, events): session detail can
                // show it, and published recordings leave it out.
                writers[.events]?.append(
                    RawFormat.EventLine(ts: now.unix, mono: now.mono, type: .markPing, data: mark.eventData))
            }
            markStatus.pingFailed = false
            // The laylines need the user's wind: ask, offering the last choice.
            askWind()
        case .failed:
            markStatus.pingFailed = true
        }
        // Silent while safety owns the wrist: the Mark page still shows the result.
        Self.playPingResult(outcome, blockers: CueSpeaker.shared.blockers)
        refreshWindwardMark()
        refreshMarkStatus()
    }

    private func refreshMarkStatus() {
        let status = WindwardMarkStatus(
            hasMark: markTracker?.mark != nil, isPinging: markTracker?.pending != nil,
            pingFailed: markStatus.pingFailed, windSetting: markTracker?.windSetting)
        if status != markStatus { markStatus = status }
    }

    /// Asks where the wind is from, offering the end of the current estimate nearer the
    /// user's last choice (nothing preselected without one, or once the wind has shifted).
    /// Never while man overboard is active: a ping finishing after a MOB press asks nothing.
    func askWind() {
        guard isRecording, let markTracker, !ManOverboard.shared.isActive else { return }
        windPrompt = WindPrompt(
            id: (windPrompt?.id ?? 0) + 1, suggested: markTracker.suggestedWind(sailing: metrics?.sailing))
    }

    /// Sets the user's wind, degrees true (live session state only; nothing is recorded).
    func setWind(_ direction: Double) {
        // The clock before anything else runs: the hold is dated by the tap, not by the last
        // fix or a later stall, so its fixed deadline can only come early.
        let now = holdClock?.seconds()
        windPrompt = nil
        guard isRecording, markTracker != nil else { return }
        markTracker?.setWind(direction, at: now)
        refreshWindwardMark()
        refreshMarkStatus()
    }

    /// Skip: no wind, so no laylines and no cue until the user sets one. A setting from
    /// before a new ping is not carried over unasked.
    func skipWind() {
        // The clock first, as for `setWind`.
        let now = holdClock?.seconds()
        windPrompt = nil
        guard isRecording, markTracker?.windSetting != nil else { return }
        markTracker?.setWind(nil, at: now)
        refreshWindwardMark()
        refreshMarkStatus()
    }

    /// Closes the wind question without an answer, leaving the setting as it was: man
    /// overboard took over (`SessionPages` calls this whenever it becomes active).
    func dismissWindPrompt() { windPrompt = nil }

    /// Feeds an accepted fix to the windward mark with the live wind, and plays a layline cue.
    private func updateWindwardMark(accepted fix: GPSFix) {
        guard isRecording, markTracker != nil else { return }
        // A new GPS anchor rebases the layline cue (no crossing is heard across it). The hold
        // ends at the clock's time, not the fix's.
        let isAnchor = engine?.latestAcceptedIsAnchor ?? false
        let update = markTracker?.ingest(
            fix, sailing: metrics?.sailing, isAnchor: isAnchor, now: holdClock?.seconds())
        if let outcome = update?.ping { pingFinished(outcome) }
        if let cue = update?.cue, Self.markFeedbackAllowed(CueSpeaker.shared.blockers) {
            // Routine: `HapticGate` drops it while man overboard is active or a press runs.
            Haptics.play(.layline)
            let outcome = cues?.layline(cue, metrics: metrics) ?? .notSpoken
            laylineAlert = LaylineAlertEvent(
                id: nextCueEvent(), side: cue.side, distance: cue.distance, cue: outcome,
                windFrom: markTracker?.latest?.windFrom,
                holdUntil: windHoldUntil)
        }
        refreshWindwardMark()
    }

    /// The windward mark's feedback (a layline cue, a ping's result buzz) never competes
    /// with a safety state. Its haptics are routine, so `HapticGate` drops them while man
    /// overboard is active, while a press runs (it can release a held fix that finishes a
    /// ping or reaches a layline before its mark is active) and just after a safety haptic:
    /// a ping finishing after a MOB press never buzzes over its confirmation (Sol review of
    /// #306). The gate does not know the countdown or the anchor alarm, which hold the
    /// mark's feedback back here. The layline's speech has its own gate too (`SessionCues`).
    static func markFeedbackAllowed(_ blockers: SpokenCueBlockers) -> Bool {
        !(blockers.anchorAlarm || blockers.countdown)
    }

    /// Buzzes a finished ping's result (`.sync`, or `.failure`) through `haptics`, unless
    /// the mark's feedback is held back. Returns whether it played.
    @discardableResult
    static func playPingResult(
        _ outcome: WindwardMarkTracker.PingOutcome, blockers: SpokenCueBlockers, haptics: HapticGate = .shared
    ) -> Bool {
        guard markFeedbackAllowed(blockers) else { return false }
        return switch outcome {
        case .marked: haptics.play(.sync)
        case .failed: haptics.play(.failure)
        }
    }

    /// Every tick too, and at the instant the hold on the user's wind ends: it ends by the
    /// continuous clock, between fixes and ticks, and then for good until the user sets the
    /// wind again.
    private func refreshWindwardMark() {
        let now = holdClock?.seconds()
        if let now { markTracker?.advance(to: now) }
        // Fresh by the engine's clock; held by the continuous one.
        let readings = metrics.flatMap { WindwardMarkReadings(markTracker, at: $0.elapsed, continuous: now) }
        if readings != windwardMark { windwardMark = readings }
        scheduleHoldExpiry()
    }

    /// Wakes `refreshWindwardMark` the moment the hold on the user's wind ends.
    private func scheduleHoldExpiry() {
        let until = markTracker?.holdUntil
        guard until != holdExpiry?.until else { return }
        holdExpiry?.task.cancel()
        holdExpiry = nil
        guard let until, let instant = holdClock?.instant(until) else { return }
        let task = Task { @MainActor [weak self] in
            try? await Task.sleep(until: instant, clock: .continuous)
            guard !Task.isCancelled, let self, self.holdExpiry?.until == until else { return }
            self.holdExpiry = nil
            self.refreshWindwardMark()
        }
        holdExpiry = (until, task)
    }

    func pause() { userEvent(.pause) }

    func resume() { userEvent(.resume) }

    var isPaused: Bool {
        switch metrics?.pauseState {
        case .autoPaused, .manuallyPaused: true
        case .moving, nil: false
        }
    }

    private func userEvent(_ type: EventType) {
        guard isRecording, let now = monotonicClock?.readNow() else { return }
        userEvent(type, at: now)
    }

    /// The engine reads the event at once, or behind the fixes held for motion. It never waits
    /// for a fix still on its way (from Core Location, or in `fixInbox`): one measured before
    /// the tap goes back in its place when it comes (`SessionEngine.ingest`).
    private func userEvent(_ type: EventType, at now: RawFormat.ClockAnchor) {
        writers[.events]?.append(RawFormat.EventLine(ts: now.unix, mono: now.mono, type: type))
        ingest(.event(SessionEvent(t: now.mono - startUnix, type: type)))
        if type == .pause || type == .resume {
            liveStrokes?.userEvent(type)
            // At the press, not when the engine reads it: it may wait behind a held fix.
            liveTargets?.userEvent(type)
        }
    }

    // MARK: Live analysis

    // Callbacks are accepted from the start of `start()` until `stop()` has fed the engine
    // its stop event, so readings queued while starting or stopping are not lost.

    private func ingestFix(_ line: RawFormat.GPSLine, session: UUID) {
        let t = (line.mono ?? line.ts) - startUnix
        guard session == liveSession, engine != nil, RecorderStop.isUpToTheStop(t, stoppedAt: stoppedAt) else { return }
        #if os(iOS)
            if positionWait != nil { positionWait = nil }
        #endif
        heldFixes.hold(.fix(line), at: t)
        releaseFixes()
    }

    /// Passes every held fix to the engine now, for a man-overboard mark: it marks the
    /// latest position, ahead of live and session detail agreeing.
    func releaseHeldFixes() {
        releaseFixes(force: true)
    }

    /// Passes held fixes to the engine once the motion has caught up with them (`FixHold`).
    private func releaseFixes(force: Bool = false) {
        guard !heldFixes.isEmpty else { return }
        // Without a running motion stream there is no evidence to wait for.
        let motionTime = liveStrokes != nil && motion != nil ? liveStrokes?.motionTime ?? -.infinity : .infinity
        // On the engine's clock: monotonic seconds since the start.
        let now = monotonicClock.map { $0.readNow().mono - startUnix } ?? .infinity
        for held in heldFixes.release(motionTime: motionTime, now: now, force: force) {
            switch held {
            case .fix(let line): applyFix(line)
            case .event(let event): ingestNow(.event(event))
            }
        }
    }

    private func applyFix(_ line: RawFormat.GPSLine) {
        guard let before = engine?.snapshot.acceptedFixes else { return }
        // Paddling: the stroke rhythm and foot strikes found so far, which the engine reads
        // with this fix for moving time (docs/metrics.md "Moving time and auto-pause").
        if let activity = liveStrokes?.takeActivity(), !activity.isEmpty {
            engine.update { $0.ingest(activity: activity) }
        }
        let fix = GPSFix(
            t: (line.mono ?? line.ts) - startUnix, latitude: line.lat, longitude: line.lon, altitude: line.alt,
            horizontalAccuracy: line.hacc, verticalAccuracy: line.vacc, speed: line.spd,
            speedAccuracy: line.spdacc, course: line.crs, courseAccuracy: line.crsacc)
        // Back to launch and the turnaround alert see an accepted fix in `judgeAlerts`, ahead
        // of the record alert.
        ingestNow(.gps(fix), acceptedBefore: before)
        if let after = engine?.snapshot.acceptedFixes, after > before {
            updateWindwardMark(accepted: fix)
            appendTrackPoint(TrackPoint(latitude: line.lat, longitude: line.lon))
            workout?.addRouteFix(line)
            ManOverboard.shared.update(
                ManOverboard.Position(
                    latitude: line.lat, longitude: line.lon, at: Date(timeIntervalSince1970: line.ts),
                    speed: line.spd, course: line.crs, courseAccuracy: line.crsacc, accuracy: line.hacc))
            if StartLineController.shared.warning != nil {
                StartLineController.shared.recorded(
                    GPSFix(
                        t: line.ts, latitude: line.lat, longitude: line.lon, horizontalAccuracy: line.hacc,
                        speed: line.spd, course: line.crs))
            }
        }
    }

    private func ingestHeartRate(_ line: RawFormat.HRLine, session: UUID) {
        let t = (line.mono ?? line.ts) - startUnix
        guard session == liveSession, RecorderStop.isUpToTheStop(t, stoppedAt: stoppedAt) else { return }
        ingest(.hr(HRSample(t: t, bpm: line.bpm)))
    }

    /// The workout's readings in `heartRateInbox`, in the order it delivered them.
    private func ingestDeliveredHeartRate(session: UUID) {
        guard session == liveSession else { return }
        for line in heartRateInbox.take() { ingestHeartRate(line, session: session) }
    }

    /// The fixes in `fixInbox`, in the order they came.
    private func ingestDeliveredFixes(session: UUID) {
        guard session == liveSession else { return }
        for line in fixInbox.take() { ingestFix(line, session: session) }
    }

    /// Feeds the engine, stores any events it generated, and publishes the new metrics.
    private func ingest(_ sample: Sample) {
        // An event follows the fixes before it, as in session detail's replay: behind any
        // that are held.
        if case .event(let event) = sample, !heldFixes.isEmpty {
            heldFixes.hold(.event(event), at: event.t, waitsForMotion: false)
            metrics = published(engine?.snapshot)
            return
        }
        ingestNow(sample)
    }

    /// The engine's metrics, showing a pause or resume still held behind fixes.
    private func published(_ snapshot: LiveMetrics?) -> LiveMetrics? {
        guard var snapshot, !heldFixes.isEmpty else { return snapshot }
        let queued = heldFixes.items.compactMap { held -> EventType? in
            if case .event(let event) = held { event.type } else { nil }
        }
        snapshot.pauseState = snapshot.pauseState.after(queued: queued)
        return snapshot
    }

    /// `acceptedBefore`: for a fix, the engine's accepted fixes before it, to tell whether it
    /// accepted this one.
    private func ingestNow(_ sample: Sample, acceptedBefore: Int? = nil) {
        // In place: a copy of a still-stored engine would copy its growing buffers each fix.
        guard
            let (generated, snapshot) = engine.update({ engine in
                engine.ingest(sample)
                return (engine.generatedEvents, engine.snapshot)
            })
        else { return }
        writeGeneratedEvents(generated)
        metrics = published(snapshot)
        // HealthKit follows the engine's pause state at the sample's time, not the held tap
        // `published` shows: a pause held behind fixes reaches it when the engine reads it,
        // so the Health route's pauses are dated to the tap (HealthKit's own pause, to when
        // it is issued). Taps that `stop()` releases reach the route only; the stop itself
        // never resumes the workout.
        switch RecorderStop.workoutPauseUpdate(
            isRecording: isRecording, isStopping: state == .stopping, engineFinished: snapshot.isFinished)
        {
        case .none: break
        case .routeOnly: workout?.updatePause(snapshot.pauseState, at: sample.t, pausesSession: false)
        case .sessionAndRoute: workout?.updatePause(snapshot.pauseState, at: sample.t)
        }
        checkDistanceAlert()
        liveTargets?.observe(snapshot.pauseState)
        if isRecording {
            if let runs = cues?.update(metrics: snapshot) {
                var callouts = runs.callouts
                #if DEBUG && os(watchOS) && targetEnvironment(simulator)
                    if DemoFeed.runsEnabled, ProcessInfo.processInfo.arguments.contains("-demoRunBest"), !callouts.isEmpty {
                        callouts[0].isNewBest2s = true
                        if ProcessInfo.processInfo.arguments.contains("-demoDoubleDigitRun") {
                            callouts[0].number = 12
                        }
                    }
                #endif
                runCallout = RunCalloutEvent(id: nextCueEvent(), callouts: callouts, cue: runs.cue)
            }
            var accepted: GPSFix?
            if case .gps(let fix) = sample, let acceptedBefore, snapshot.acceptedFixes > acceptedBefore {
                accepted = fix
            }
            // Every sample: an accepted fix, a rejected one, a heart rate or an event.
            judgeAlerts(snapshot, accepted: accepted)
        }
        #if os(iOS)
            if let liveSport { liveActivity.update(metrics, sport: liveSport, note: positionNote) }
        #endif
    }

    /// Writes the engine's events that are not in events.ndjson yet.
    private func writeGeneratedEvents(_ generated: [SessionEvent]) {
        for event in generated.dropFirst(writtenGeneratedEvents) {
            writers[.events]?.append(
                RawFormat.EventLine(
                    ts: (monotonicClock?.readNow()).map { $0.unix + (startUnix + event.t - $0.mono) } ?? startUnix + event.t,
                    mono: startUnix + event.t, type: event.type, data: event.data))
        }
        writtenGeneratedEvents = generated.count
    }

    /// Feeds an accepted fix to back to launch and the turnaround alert, with the engine's
    /// pause state at the fix (a pause tapped after it does not count, as in a session rebuilt
    /// after a crash) and its moving time (which says whether it bridged a gap, or how much of
    /// the step was paused).
    private func updateReturnToLaunch(accepted fix: GPSFix) {
        guard isRecording, let metrics else { return }
        let pauseState = engine?.latestAcceptedPauseState ?? metrics.pauseState
        returnToLaunch?.ingest(fix, pauseState: pauseState, movingTime: metrics.movingTime)
        turnaround?.ingest(fix, pauseState: pauseState, movingTime: metrics.movingTime)
        checkTurnaround(at: max(fix.t, metrics.elapsed))
        refreshBackToLaunch()
    }

    /// The readings from the latest estimate while its fix is fresh on the session clock.
    private func refreshBackToLaunch() {
        let readings = metrics.flatMap {
            BackToLaunchReadings(returnToLaunch, at: $0.elapsed, turnaround: turnaround)
        }
        if readings != backToLaunch { backToLaunch = readings }
    }

    /// Checks the turnaround alert at session time `t` (after each fix and each second, so
    /// it still fires when fixes stop). When it fires: a haptic and a spoken "Turn back", a
    /// safety cue that a routine cue never cuts off and that the countdown, man overboard and
    /// the anchor alarm still silence; the screens show the banner from `turnaroundAlerts`.
    /// A man-overboard mark, or a press that is releasing held fixes before its mark is
    /// set, comes first: the alert waits without using up a repeat, and this is decided
    /// before anything reads the audio route.
    private func checkTurnaround(at t: Double) {
        guard isRecording, var alert = turnaround else { return }
        let suppressed = CueSpeaker.shared.isHoldingCues || ManOverboard.shared.isActive
        let fired = alert.check(at: t, suppressed: suppressed)
        turnaround = alert
        guard fired else { return }
        turnaroundAlerts = alert.alerts
        // The safety haptic and speech first, then the latch.
        Haptics.play(.turnBack)
        CueSpeaker.shared.speak(BackToLaunchText.turnBack, priority: .safety)
        SafetyEvents.fire()
        saveLiveState()
    }

    /// The user dismissed the turnaround alert's banner: snoozed for 2 min, then it repeats
    /// while due (`TurnaroundAlert.dismiss`).
    func dismissTurnaround() {
        guard let now = metrics?.elapsed else { return }
        turnaround?.dismiss(at: now)
        saveLiveState()
    }

    /// The user tapped "Heading back" on the turnaround alert: no more alerts this session
    /// (`TurnaroundAlert.headBack`). A safety haptic confirms it on the device tapped
    /// (`confirm`), not on the watch when a mirroring iPhone sent it.
    func headBackFromTurnaround(confirm: Bool = true) {
        guard isRecording, let now = metrics?.elapsed, var alert = turnaround, alert.headedBackAt == nil else { return }
        alert.headBack(at: now)
        turnaround = alert
        guard alert.headedBackAt != nil else { return }
        turnaroundHeadedBack = true
        saveLiveState()
        refreshBackToLaunch()
        if confirm { Haptics.play(.headingBack) }
    }

    /// After each sample (an accepted or rejected fix, a heart rate, an event) and each
    /// tick, the one place this recording's alerts are judged, always in this order:
    /// 1. Safety: this update's turnaround check (`accepted`: the fix this sample added,
    ///    which back to launch and the alert take in first), which can fire a "Turn back".
    ///    A man-overboard press fires on its own, the moment it happens; both are counted in
    ///    `SafetyEvents`.
    /// 2. The latch: any safety event fired since the recording started sets
    ///    `safetyLatched`, for the rest of the recording. Each event also sets it the moment
    ///    it fires (`safetyEventFired`).
    /// 3. Records: a new record alert (`deliverRecordAlert`), only while the latch is still
    ///    clear. A record crossed on the same update as a "Turn back", or crossed earlier
    ///    and not yet announced, is silenced.
    /// Nothing else delivers a record alert: `PersonalRecordsAppTests` scans the sources
    /// for another path, and fails if records run ahead of the safety checks.
    func judgeAlerts(_ snapshot: LiveMetrics, accepted fix: GPSFix? = nil) {
        if let fix {
            updateReturnToLaunch(accepted: fix)
        } else {
            checkTurnaround(at: snapshot.elapsed)
        }
        if SafetyEvents.count != safetyEventsAtStart { latchSafety() }
        guard !safetyLatched else { return }
        deliverRecordAlert(snapshot)
    }

    /// Only `judgeAlerts` calls this, after the safety checks and the latch.
    private func deliverRecordAlert(_ snapshot: LiveMetrics) {
        // In place, not copied out and back: see `recordAlerts`.
        guard let alert = recordAlerts?.update(snapshot) else { return }
        personalRecordAlert = PersonalRecordAlertEvent(id: nextCueEvent(), alert: alert)
    }

    /// A new recording's latch, clear and counting safety events from now. From now on each
    /// event latches it as it fires.
    func resetSafetyLatch() {
        safetyLatched = false
        safetyEventsAtStart = SafetyEvents.count
        SafetyEvents.listen(self)
    }

    /// Sets the latch at once. The live banners observe `safetyLatched` and take a record
    /// banner down (`LiveBannerModel`).
    private func latchSafety() {
        guard !safetyLatched else { return }
        safetyLatched = true
        saveLiveState()
    }

    private func checkDistanceAlert() {
        guard isRecording, let distance = metrics?.distance,
            let reached = distanceAlertTracker?.update(distance: distance)
        else { return }
        // The cue first, so the banner knows whether it was spoken.
        let cue = cues?.distanceAlert(reached, metrics: metrics, strokes: strokes) ?? .notSpoken
        distanceAlert = DistanceAlertEvent(id: distanceAlertTracker?.count ?? 0, distance: reached, cue: cue)
    }

    /// Moves the engine's clock to now, so elapsed time and a stale speed update even when
    /// no sensor is reporting.
    private func tick() {
        guard isRecording, engine != nil, let clock = monotonicClock else { return }
        releaseFixes()
        advance(to: clock.readNow().mono - startUnix)
    }

    /// A tick at session time `now`.
    private func advance(to now: Double) {
        let snapshot = engine.update { engine in
            engine.advance(to: now)
            return engine.snapshot
        }
        metrics = published(snapshot)
        updateStrokes()
        noteMuted(cues?.tick(metrics: metrics, strokes: strokes))
        if hasSpokenCues { CueSpeaker.shared.refreshMuteReason() }
        updateTargets()
        if let snapshot { judgeAlerts(snapshot) }
        refreshBackToLaunch()
        refreshWindwardMark()
        #if os(iOS)
            if let liveSport { liveActivity.update(metrics, sport: liveSport, note: positionNote) }
        #endif
    }

    /// Judges the live stroke rate and Doppler speed against the sport's targets, once a
    /// second, and plays a cue when a confirmed zone changes. Never while paused, and any
    /// pause since the last tick restarts the settle time: a Pause or Resume press
    /// (`userEvent`, even while held behind a fix), each sample's state (`ingestNow`), or a
    /// new auto-pause. The countdown comes before recording starts, so it is never judged.
    private func updateTargets() {
        guard var targets = liveTargets, let metrics else { return }
        let cue = targets.tick(
            metrics: metrics, strokeRate: strokes?.strokeRate,
            pauseIntervals: engine?.autoPausedIntervals.count ?? 0, isRecording: isRecording)
        liveTargets = targets
        targetZones = targets.zones
        guard let cue else { return }
        Haptics.play(cue)
        if let metric = targets.lastCueMetric {
            targetCue = TargetCueEvent(
                id: nextCueEvent(), metric: metric, cue: cue,
                value: metric == .strokeRate ? strokes?.strokeRate : metrics.speed)
        }
    }

    /// Live strokes in moving time: not in the engine's auto-pauses or vehicle legs, as
    /// session detail counts them (docs/metrics.md "Strokes").
    private func updateStrokes() {
        guard let liveStrokes else { return }
        strokes = liveStrokes.snapshot(excluding: engine?.autoPausedIntervals ?? [])
    }

    nonisolated static func location(_ line: RawFormat.GPSLine) -> CLLocation {
        CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: line.lat, longitude: line.lon),
            altitude: line.alt ?? 0, horizontalAccuracy: line.hacc ?? 0, verticalAccuracy: line.vacc ?? -1,
            course: line.crs ?? -1, courseAccuracy: line.crsacc ?? -1, speed: line.spd ?? -1,
            speedAccuracy: line.spdacc ?? -1, timestamp: Date(timeIntervalSince1970: line.ts))
    }

    private func appendTrackPoint(_ point: TrackPoint) {
        trackPoints.append(point)
        if trackPoints.count > Self.maxTrackPoints {
            // Keep the newest point and every other older one.
            let newest = trackPoints.removeLast()
            trackPoints = trackPoints.enumerated().filter { $0.offset.isMultiple(of: 2) }.map(\.element) + [newest]
        }
    }

    /// Feeds the synthetic route through the same path as real sensors (see `DemoFeed`),
    /// with synthetic wrist motion for paddling sports.
    private func startDemoFeed(session: UUID, sport: Sport, resumedAt: Double?) {
        let startMono = startUnix
        loops.append(
            Task { [weak self] in
                var motionUntil = resumedAt.map { $0 - startMono } ?? 0
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    guard let self, self.isRecording else { return }
                    guard let now = self.monotonicClock?.readNow() else { return }
                    var fix = DemoFeed.fix(at: now.mono, startUnix: self.startUnix, sport: sport)
                    var hr = DemoFeed.heartRate(at: now.mono, startUnix: self.startUnix)
                    fix.ts = now.unix
                    fix.mono = now.mono
                    hr.ts = now.unix
                    hr.mono = now.mono
                    self.writers[.gps]?.append(fix)
                    self.writers[.hr]?.append(hr)
                    if sport.isPaddling {
                        let elapsed = now.mono - self.startUnix
                        for line in DemoFeed.motion(sport: sport, from: motionUntil, to: elapsed, startMono: startMono) {
                            self.writers[.motion]?.append(line)
                            self.liveStrokes?.ingest(line)
                        }
                        motionUntil = elapsed
                    }
                    self.ingestFix(fix, session: session)
                    self.ingestHeartRate(hr, session: session)
                }
            })
    }

    private func startLoops() {
        loops.append(
            Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: Self.flushInterval)
                    guard let self else { return }
                    self.flushAll()
                    self.refreshCounts()
                }
            })
        loops.append(
            Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: Self.clockAnchorInterval)
                    self?.writeClockAnchor()
                }
            })
        loops.append(
            Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    self?.tick()
                }
            })
        clockObserver = NotificationCenter.default.addObserver(
            forName: .NSSystemClockDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.writeClockAnchor() }
        }
    }

    private func writeClockAnchor() {
        guard let monotonicClock else { return }
        writers[.clock]?.append(monotonicClock.readNow())
    }

    private func flushAll() {
        for writer in writers.values { writer.flush() }
    }

    private func refreshCounts() {
        func lines(_ stream: RawFormat.Stream) -> Int { writers[stream]?.status.lines ?? 0 }
        counts.gps = recoveredCounts.gps + lines(.gps)
        counts.motion = recoveredCounts.motion + lines(.motion)
        counts.hr = recoveredCounts.hr + lines(.hr)
        counts.heading = recoveredCounts.heading + lines(.heading)
        let statuses = writers.values.map(\.status)
        counts.dropped = statuses.reduce(0) { $0 + $1.dropped }
        if let error = statuses.compactMap(\.lastError).first {
            lastError = "Saving data failed (retrying): \(error)"
        }
    }

    // MARK: Stop

    func stop() async {
        guard isRecording, let stopped = monotonicClock?.readNow() else { return }
        let stoppingSport: Sport? = if case .recording(_, _, let sport) = state { sport } else { nil }
        state = .stopping
        stoppedAt = stopped.mono - startUnix
        let endedAt = Date(timeIntervalSince1970: stopped.unix)
        // End stops the recording's voice too: no cue from the fixes still to come, and
        // one being spoken stops and gives the audio back.
        cues = nil
        CueSpeaker.shared.stop()
        pingTimer?.cancel()

        for loop in loops { loop.cancel() }
        loops = []
        if let clockObserver { NotificationCenter.default.removeObserver(clockObserver) }
        clockObserver = nil
        let stoppedLocation = location?.stop()
        ManOverboard.shared.setRecorderLocationIssue(nil)
        motion?.stop()
        heading?.stop()
        await stoppedLocation?.value
        // Samples already in flight at `motion.stop()` reach the detector before its last bin
        // closes, as they reach the saved recording session detail reads, and before the
        // held fixes go to the engine.
        await motion?.drain()
        // The motion's last bins close and the held fixes and the taps behind them reach the
        // engine (and the route's pauses) before the workout reads the automatic pauses and
        // saves the route; the engine reads
        // the stop only after HealthKit's collection has ended and what it delivered, and any
        // fix still held, has reached the engine (`RecorderStop.run`).
        let saveWorkout = stoppingSport.map(UserSettings.savesWorkout) ?? false
        let stoppingWorkout = workout
        savedToHealth = await RecorderStop.run(
            finishMotion: { liveStrokes?.finish() },
            releaseHeld: {
                if let liveSession { ingestDeliveredFixes(session: liveSession) }
                releaseFixes(force: true)
            },
            automaticPauses: { saveWorkout ? engine?.autoPausedIntervals ?? [] : [] },
            stopWorkout: { automaticPauses in
                await stoppingWorkout?.stop(
                    at: endedAt, endMono: stopped.mono, save: saveWorkout, automaticPauses: automaticPauses) ?? false
            },
            ingestDelivered: { if let liveSession { ingestDeliveredHeartRate(session: liveSession) } },
            ingestStop: { ingest(.event(SessionEvent(t: stopped.mono - startUnix, type: .stop))) })
        #if os(iOS)
            releaseLocation()
            renewsBackgroundActivity = false
            positionWait = nil
        #endif
        serviceSession?.invalidate()
        serviceSession = nil

        updateStrokes()
        writers[.events]?.append(RawFormat.EventLine(ts: stopped.unix, mono: stopped.mono, type: .stop))
        #if os(iOS)
            if let liveSport { liveActivity.end(metrics, sport: liveSport) }
        #endif
        liveSport = nil
        writers[.clock]?.append(stopped)
        refreshCounts()
        let writers = Array(writers.values)
        let savedEverything = await Task.detached(priority: .userInitiated) {
            // Complete only if the final flush worked and nothing was ever dropped.
            writers.map { $0.flushAndWait() }.allSatisfy { $0 } && writers.allSatisfy { $0.status.dropped == 0 }
        }.value
        refreshCounts()

        // endedAt marks a clean, complete recording. If data is missing, leave it out so
        // readers treat the recording as interrupted.
        if savedEverything {
            meta?.endedAt = stopped.unix
            if let version = meta?.version, version >= 4 { meta?.endedMono = stopped.mono }
            writeMeta()
        } else {
            lastError = "Some data could not be saved or was dropped. The recording is marked as incomplete."
        }

        let folder = folder
        // On the watch, this session counts toward the records there until the iPhone's
        // include it. The iPhone computes its records from History.
        if Self.playsLiveRecordAlerts, let meta, let final = metrics {
            PersonalRecordsStore.shared.remember(
                PersonalRecordSession(
                    sessionId: meta.sessionId, sport: meta.sport, startedAt: meta.startedAt, metrics: final))
        }
        #if os(watchOS)
            if stoppingSport == .windsurfing, let folder, let profile = engine?.profile {
                // The transfer may remove the recording once it is inactive.
                windsurf = await Task.detached(priority: .userInitiated) { () -> WindsurfAnalysis? in
                    guard let session = try? RawSessionReader.read(folder: folder, includeMotion: false),
                        let selection = try? SessionSelection(session: session, profile: profile)
                    else { return nil }
                    return selection.windsurfAnalysis()
                }.value
            }
        #endif
        if let folder {
            SessionLiveState.remove(from: folder)
            RecordingTransfer.shared.markActive(folder, false)
        }
        liveState = nil
        location = nil
        motion = nil
        heading = nil
        workout = nil
        self.writers = [:]
        engine = nil
        liveStrokes = nil
        liveSession = nil
        stoppedAt = nil
        monotonicClock = nil
        holdClock = nil
        holdExpiry?.task.cancel()
        holdExpiry = nil
        distanceAlertTracker = nil
        distanceAlert = nil
        clearCueEvents()
        cues = nil
        recordAlerts = nil
        resetSafetyLatch()
        liveTargets = nil
        targetZones = LiveTargets.Zones()
        returnToLaunch = nil
        turnaround = nil
        turnaroundAlerts = nil
        turnaroundHeadedBack = false
        backToLaunch = nil
        meta = nil
        self.folder = nil
        state = .idle
        if let folder { onFinish?(folder) }
    }

    private func clearCueEvents() {
        runCallout = nil
        personalRecordAlert = nil
        targetCue = nil
        mutedCue = nil
        hasSpokenCues = false
        hasTargets = false
    }

    private func writeMeta() {
        guard let meta, let folder else { return }
        do {
            let data = try RawFormat.encodeMeta(meta)
            try data.write(to: folder.appendingPathComponent(RawFormat.metaFileName), options: .atomic)
        } catch {
            lastError = "Could not write meta.json: \(error.localizedDescription)"
        }
    }

    #if DEBUG
        // MARK: Tests

        /// Tests: a recording of `sport` with `settings`, its alerts, latch and turnaround as
        /// `startRecording` sets them, but no sensors, files, workout or clock. Fed only by
        /// the `ForTesting` calls below, through the recorder's own paths. Its cues
        /// speak through `speaker`; `liveRecordAlerts` as on the watch (true) or the iPhone.
        func startForTesting(
            sport: Sport, settings: SportSettings, records: @escaping @MainActor () -> [PersonalRecordKind: Double],
            haptic: @escaping @MainActor (Haptics.Event) -> Void, speaker: CueSpeaker? = nil,
            liveRecordAlerts: Bool = SessionRecorder.playsLiveRecordAlerts
        ) {
            let sessionId = UUID()
            engine = SessionEngine(sport: sport)
            liveSession = sessionId
            heldFixes = FixHold()
            fixInbox = DeliveryInbox()
            startUnix = 0
            stoppedAt = nil
            metrics = engine?.snapshot
            startAlerts(
                sport: sport, settings: settings, records: records, haptic: haptic, speaker: speaker,
                liveRecordAlerts: liveRecordAlerts)
            state = .recording(sessionId: sessionId, startedAt: Date(), sport: sport)
        }

        /// A fix as the location source delivers it (`ingestFix`), at session time `fix.t`.
        func ingestForTesting(_ fix: GPSFix) {
            guard let liveSession else { return }
            ingestFix(lineForTesting(fix), session: liveSession)
        }

        private func lineForTesting(_ fix: GPSFix) -> RawFormat.GPSLine {
            RawFormat.GPSLine(
                ts: startUnix + fix.t, mono: startUnix + fix.t, lat: fix.latitude, lon: fix.longitude, alt: fix.altitude,
                hacc: fix.horizontalAccuracy, vacc: fix.verticalAccuracy, spd: fix.speed,
                spdacc: fix.speedAccuracy, crs: fix.course, crsacc: fix.courseAccuracy)
        }

        /// The location source has delivered `fix`, off the main actor, and its hop there has
        /// not run (`deliveredFixesArriveForTesting`).
        func deliverForTesting(_ fix: GPSFix) { fixInbox.post(lineForTesting(fix)) }

        /// The hop of the fixes delivered.
        func deliveredFixesArriveForTesting() {
            if let liveSession { ingestDeliveredFixes(session: liveSession) }
        }

        /// A pause, resume or lap (`userEvent`) tapped at session time `t`.
        func userEventForTesting(_ type: EventType, at t: Double) {
            guard isRecording else { return }
            userEvent(type, at: RawFormat.ClockAnchor(unix: startUnix + t, mono: startUnix + t))
        }

        /// The once-a-second tick (`tick`), at session time `t`.
        func tickForTesting(at t: Double) {
            guard isRecording, engine != nil else { return }
            releaseFixes()
            advance(to: t)
        }
    #endif
}

extension SessionRecorder: SafetyEvents.Listener {
    /// A safety event fired on this device: the latch sets now, not at the next update.
    func safetyEventFired() { latchSafety() }
}
