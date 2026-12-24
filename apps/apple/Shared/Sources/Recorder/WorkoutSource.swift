import CoreLocation
import Foundation
import HealthKit
import Synchronization
import WaterKit

/// Runs an `HKWorkoutSession` so the app keeps recording in the background (and the watch
/// keeps its sensors on), and logs heart rate from the live workout builder.
///
/// At the end the workout is saved to Apple Health with its route and heart rate, or
/// discarded, per the sport's setting (`UserSettings.savesWorkout`). The raw recording is
/// kept either way.
///
/// A countdown can `prepare` the session first: it stays in its prepared state (sensors
/// on, the app kept running with the wrist down, nothing collected) until `start` begins
/// the same session, or `cancel` ends it. A countdown started by the Action button also
/// starts the session's activity at once (Apple requires a running workout within 30 s
/// of the press); collection, and so the saved workout, still begins at `start`.
final class WorkoutSource: NSObject, HKWorkoutSessionDelegate, HKLiveWorkoutBuilderDelegate, Sendable {
    private struct Recording {
        let id: UUID
        let startedAt: Date
        var pause = WorkoutPause()
        // Keep accepted fixes until stop: insertion into HealthKit is irreversible, but
        // auto-pause and transport detection can exclude fixes already seen.
        var route: [RawFormat.GPSLine]?
    }

    private let store: HKHealthStore
    private let lastHeartRateDate = Mutex<Date?>(nil)
    private let state = Mutex<(session: HKWorkoutSession?, builder: HKLiveWorkoutBuilder?)>((nil, nil))
    /// Counts the sessions this source has run, so an interruption handled later (after an
    /// actor hop) can tell whether it is about the session that is current now.
    private let generation = Mutex(0)
    private let recording = Mutex<Recording?>(nil)
    private let isStopping = Mutex(false)
    /// Called (on an arbitrary queue) if the workout fails or ends without `stop`, which
    /// means the app no longer has guaranteed background time. Carries the session's
    /// generation; check it with `isCurrent(generation:)` before acting.
    private let onInterruption: @Sendable (WorkoutSource, String, Int) -> Void
    /// Where heart rate goes once `start` has run: the raw writer, and a callback (on an
    /// arbitrary queue) for live analysis, both or neither (`DeliveryGate`). `stop` closes it
    /// once collection has ended.
    private let heartRateSink = Mutex<(clock: RecorderClock?, gate: DeliveryGate<RawFormat.HRLine>)?>(nil)
    /// Called (on an arbitrary queue) with data the mirroring iPhone sent to the current
    /// session (`WorkoutMirrorCommand`).
    private let onRemoteData: @Sendable ([Data]) -> Void

    init(
        store: HKHealthStore, onInterruption: @escaping @Sendable (WorkoutSource, String, Int) -> Void,
        onRemoteData: @escaping @Sendable ([Data]) -> Void = { _ in }
    ) {
        self.store = store
        self.onInterruption = onInterruption
        self.onRemoteData = onRemoteData
    }

    static var isAvailable: Bool { HKHealthStore.isHealthDataAvailable() }

    static func requestAuthorization(store: HKHealthStore) async throws {
        let heartRate = HKQuantityType(.heartRate)
        try await store.requestAuthorization(
            toShare: [HKObjectType.workoutType(), HKSeriesType.workoutRoute()], read: [heartRate])
    }

    /// Creates the session for `sport` and moves it to the prepared state, for a countdown;
    /// with `startActivity`, on to running without collecting anything yet.
    func prepare(sport: Sport, startActivity: Bool = false) throws {
        let (session, builder) = try makeSession(sport: sport)
        install(session, builder)
        session.prepare()
        if startActivity { session.startActivity(with: Date()) }
    }

    /// Begins the workout: the prepared session if there is a usable one for `sport`,
    /// otherwise a new one. Heart rate goes to `writer` and `onHeartRate` from here on.
    func start(
        sport: Sport, sessionID: UUID, at date: Date, writer: RawStreamWriter, clock: RecorderClock? = nil,
        onHeartRate: @escaping @Sendable (RawFormat.HRLine) -> Void = { _ in }
    ) async throws {
        let gate = DeliveryGate<RawFormat.HRLine> { line in
            writer.append(line)
            onHeartRate(line)
        }
        heartRateSink.withLock { $0 = (clock, gate) }
        let activityType = Self.activityType(for: sport)
        let prepared = state.withLock { state -> (HKWorkoutSession, HKLiveWorkoutBuilder)? in
            guard let session = state.session, let builder = state.builder,
                Self.canStart(session.state) || Self.isRunningWithoutCollection(session.state, builder),
                session.workoutConfiguration.activityType == activityType
            else { return nil }
            return (session, builder)
        }
        let (session, builder): (HKWorkoutSession, HKLiveWorkoutBuilder)
        if let prepared {
            (session, builder) = prepared
        } else {
            // A prepared session that ended (or is for another sport) can't be started.
            let stale = state.withLock { state in
                let current = state.session
                state = (nil, nil)
                return current
            }
            stale?.end()
            (session, builder) = try makeSession(sport: sport)
            install(session, builder)
        }
        // An activity already started for the Action button keeps running; only collection
        // starts now, so the workout begins at zero, not at the countdown.
        if Self.canStart(session.state) { session.startActivity(with: date) }
        try await builder.beginCollection(at: date)
        let canSaveRoute = store.authorizationStatus(for: HKSeriesType.workoutRoute()) == .sharingAuthorized
        recording.withLock {
            $0 = Recording(id: sessionID, startedAt: date, route: canSaveRoute ? [] : nil)
        }
    }

    // MARK: Recovery (#315)

    /// Asks HealthKit for the workout it kept running when the app stopped. One that has ended
    /// counts as none.
    static func askForActiveSession(
        store: HKHealthStore, answer: @escaping @Sendable (Result<HKWorkoutSession?, any Error>) -> Void
    ) {
        // HealthKit answers on a queue of its own.
        store.recoverActiveWorkoutSession { @Sendable session, error in
            if let error { print("WorkoutSource: recovering the workout failed: \(error)") }
            answer(activeSession(session, error))
        }
    }

    /// HealthKit gives neither a session nor an error when there is no workout. An error says
    /// nothing about whether there is one. Nor does a session mirrored from the watch, which the
    /// iPhone can also hold: it is the watch's to run and to end (`WatchWorkoutMirror`), so it
    /// never leaves here.
    static func activeSession<Session: RecoverableWorkout>(
        _ session: Session?, _ error: (any Error)?
    ) -> Result<Session?, any Error> {
        guard let session else { return error.map { .failure($0) } ?? .success(nil) }
        guard session.type == .primary else { return .failure(MirroredWorkout()) }
        return .success(session.state == .ended ? nil : session)
    }

    /// HealthKit handed over the watch's workout, not this device's.
    struct MirroredWorkout: Error {}

    /// Takes over a recovered session. Apple asks for the builder's data source and both
    /// delegates to be set again as soon as it is received. Heart rate is delivered from
    /// `resume` on.
    func adopt(_ session: HKWorkoutSession) {
        let builder = session.associatedWorkoutBuilder()
        connect(session, builder, configuration: session.workoutConfiguration)
        install(session, builder)
    }

    /// Whether the adopted session is the workout of the recording that started at `date`:
    /// `start` begins both at the same moment. A countdown's early activity (Action button)
    /// starts the session before that, but not its collection.
    func isWorkout(startedAt date: Date) -> Bool {
        let (session, builder) = state.withLock { $0 }
        return [builder?.startDate, session?.startDate].contains { start in
            start.map { abs($0.timeIntervalSince(date)) < 1 } ?? false
        }
    }

    var isPaused: Bool { state.withLock { $0.session?.state == .paused } }

    /// The workout is under way, paused or not: not only prepared, and not stopped.
    var isActive: Bool { state.withLock { $0.session?.state == .running || $0.session?.state == .paused } }

    /// Goes on with the adopted session for the recording: `start`'s counterpart. `route` and
    /// `pause` are what the recording already holds, and `lastHeartRate` the start of its
    /// latest reading, so HealthKit's latest is not recorded twice.
    func resume(
        sessionID: UUID, startedAt: Date, route: [RawFormat.GPSLine], pause: WorkoutPause, lastHeartRate: Date?,
        writer: RawStreamWriter, clock: RecorderClock, onHeartRate: @escaping @Sendable (RawFormat.HRLine) -> Void
    ) {
        lastHeartRateDate.withLock { $0 = lastHeartRate }
        let canSaveRoute = store.authorizationStatus(for: HKSeriesType.workoutRoute()) == .sharingAuthorized
        recording.withLock {
            $0 = Recording(id: sessionID, startedAt: startedAt, pause: pause, route: canSaveRoute ? route : nil)
        }
        let gate = DeliveryGate<RawFormat.HRLine> { line in
            writer.append(line)
            onHeartRate(line)
        }
        heartRateSink.withLock { $0 = (clock, gate) }
    }

    /// Ends a session that was prepared but never started. Nothing is saved.
    func cancel() {
        let session = state.withLock { state in
            let current = state.session
            state = (nil, nil)
            return current
        }
        session?.end()
    }

    #if os(watchOS)
        /// The primary session is captured once for this recording's mirror task.
        var sessionForMirroring: HKWorkoutSession? { state.withLock { $0.session } }
    #endif

    private func install(_ session: HKWorkoutSession, _ builder: HKLiveWorkoutBuilder) {
        state.withLock { state in
            generation.withLock { $0 += 1 }
            state = (session, builder)
        }
    }

    /// Whether `generation` (from `onInterruption`) is the session running now.
    func isCurrent(generation value: Int) -> Bool {
        state.withLock { state in state.session != nil && generation.withLock { $0 } == value }
    }

    /// Only a session that has not run yet can start (`startActivity`).
    static func canStart(_ state: HKWorkoutSessionState) -> Bool {
        state == .notStarted || state == .prepared
    }

    /// A session whose activity started early (Action button countdown) and has not begun
    /// collecting: `start` can still use it.
    static func isRunningWithoutCollection(_ state: HKWorkoutSessionState, _ builder: HKLiveWorkoutBuilder) -> Bool {
        state == .running && builder.startDate == nil
    }

    private func makeSession(sport: Sport) throws -> (HKWorkoutSession, HKLiveWorkoutBuilder) {
        let configuration = HKWorkoutConfiguration()
        configuration.activityType = Self.activityType(for: sport)
        configuration.locationType = .outdoor

        let session = try HKWorkoutSession(healthStore: store, configuration: configuration)
        let builder = session.associatedWorkoutBuilder()
        connect(session, builder, configuration: configuration)
        return (session, builder)
    }

    private func connect(
        _ session: HKWorkoutSession, _ builder: HKLiveWorkoutBuilder, configuration: HKWorkoutConfiguration
    ) {
        builder.dataSource = HKLiveWorkoutDataSource(healthStore: store, workoutConfiguration: configuration)
        // A session pause/resume generates a matching event. The builder collects it
        // directly, including while the workout is mirrored.
        builder.shouldCollectWorkoutEvents = true
        session.delegate = self
        builder.delegate = self
    }

    /// Follows the engine's pause state at `time` (the engine's clock): the route's pause
    /// intervals always, and with `pausesSession` HealthKit's session too, whose pause and
    /// resume are dated when they are issued (`RecorderStop.WorkoutPauseUpdate`).
    @MainActor
    func updatePause(_ pause: LiveMetrics.PauseState, at time: Double, pausesSession: Bool = true) {
        guard let session = state.withLock({ $0.session }) else { return }
        recording.withLock {
            $0?.pause.update(
                pause, at: time, pause: { if pausesSession { session.pause() } },
                resume: { if pausesSession { session.resume() } })
        }
    }

    func addRouteFix(_ fix: RawFormat.GPSLine) {
        recording.withLock { $0?.route?.append(fix) }
    }

    /// Ends the workout and saves it (with route and heart rate) or discards it.
    /// Returns whether a workout was saved to Health.
    @discardableResult
    func stop(
        at date: Date, endMono: Double? = nil, save: Bool = false, automaticPauses: [ClosedRange<Double>] = []
    ) async -> Bool {
        isStopping.withLock { $0 = true }
        let (session, builder) = state.withLock { state in
            let current = state
            state = (nil, nil)
            return current
        }
        guard let session, let builder else {
            closeHeartRate()
            return false
        }
        let recorded = recording.withLock { recording in
            let current = recording
            recording = nil
            return current
        }
        session.end()
        do {
            try await builder.endCollection(at: date)
        } catch {
            print("WorkoutSource: endCollection failed: \(error)")
        }
        // Readings delivered until now reach the recording and the callback both; later ones
        // neither, so what the recorder has read when this returns is what the recording has.
        closeHeartRate()
        guard save, let recorded else {
            builder.discardWorkout()
            return false
        }
        let workout: HKWorkout
        do {
            guard
                let saved = try await Self.finishPrimaryWorkout(
                    type: session.type, sessionID: recorded.id,
                    addMetadata: { try await builder.addMetadata($0) },
                    finish: { try await builder.finishWorkout() })
            else {
                builder.discardWorkout()
                return false
            }
            workout = saved
        } catch {
            print("WorkoutSource: saving the workout failed: \(error)")
            builder.discardWorkout()
            return false
        }
        if let route = recorded.route, !route.isEmpty {
            let excluded = recorded.pause.excludedIntervals(automatic: automaticPauses)
            await saveRoute(
                route, workout: workout, startMono: recorded.startedAt.timeIntervalSince1970,
                endMono: endMono ?? date.timeIntervalSince1970, excluding: excluded)
        }
        return true
    }

    /// Mirrored devices have no save path. A primary uses the recording UUID as the
    /// HealthKit sync identity, even if the app's own recording is transferred later.
    static func finishPrimaryWorkout<Workout>(
        type: HKWorkoutSessionType, sessionID: UUID,
        addMetadata: ([String: Any]) async throws -> Void, finish: () async throws -> Workout?
    ) async throws -> Workout? {
        guard type == .primary else { return nil }
        try await addMetadata([
            HKMetadataKeySyncIdentifier: sessionID.uuidString,
            HKMetadataKeySyncVersion: 1,
        ])
        return try await finish()
    }

    static func routeLocations(
        _ fixes: ArraySlice<RawFormat.GPSLine>, startMono: Double, endMono: Double, excluding pauses: [Range<Double>]
    ) -> [CLLocation] {
        fixes.compactMap { fix in
            // Match the engine's pause and stop clock. HealthKit still gets the fix's UTC timestamp.
            let mono = fix.mono ?? fix.ts
            let time = mono - startMono
            guard time >= 0, mono <= endMono,
                !pauses.contains(where: { $0.contains(time) })
            else { return nil }
            return SessionRecorder.location(fix)
        }
    }

    private func saveRoute(
        _ fixes: [RawFormat.GPSLine], workout: HKWorkout, startMono: Double, endMono: Double,
        excluding pauses: [Range<Double>]
    ) async {
        let builder = HKWorkoutRouteBuilder(healthStore: store, device: nil)
        var inserted = false
        do {
            let batchSize = 500
            for index in stride(from: 0, to: fixes.count, by: batchSize) {
                let batch = fixes[index..<min(index + batchSize, fixes.count)]
                let locations = Self.routeLocations(batch, startMono: startMono, endMono: endMono, excluding: pauses)
                guard !locations.isEmpty else { continue }
                try await builder.insertRouteData(locations)
                inserted = true
            }
            if inserted {
                try await builder.finishRoute(with: workout, metadata: nil)
            } else {
                builder.discard()
            }
        } catch {
            // Route sharing is optional. A route error does not undo the saved workout.
            print("WorkoutSource: saving the route failed: \(error)")
            builder.discard()
        }
    }

    static func activityType(for sport: Sport) -> HKWorkoutActivityType {
        switch sport {
        case .sailing: .sailing
        case .windsurfing: .waterSports
        case .motorboating: .other
        case .kayak, .canoe, .sup: .paddleSports
        }
    }

    // MARK: HKLiveWorkoutBuilderDelegate

    nonisolated func workoutBuilder(
        _ workoutBuilder: HKLiveWorkoutBuilder, didCollectDataOf collectedTypes: Set<HKSampleType>
    ) {
        let heartRate = HKQuantityType(.heartRate)
        guard collectedTypes.contains(heartRate), let sink = heartRateSink.withLock({ $0 }) else { return }
        // Read and delivered inside the gate: a callback already reading a sample when the
        // workout stops delivers it before `stop` closes the gate.
        sink.gate.send(making: { () -> RawFormat.HRLine? in
            guard let statistics = workoutBuilder.statistics(for: heartRate),
                let quantity = statistics.mostRecentQuantity(),
                let interval = statistics.mostRecentQuantityDateInterval()
            else { return nil }
            let isNew = lastHeartRateDate.withLock { last in
                guard last != interval.start else { return false }
                last = interval.start
                return true
            }
            guard isNew else { return nil }
            let bpm = quantity.doubleValue(for: HKUnit.count().unitDivided(by: .minute()))
            let timestamp = interval.start.timeIntervalSince1970
            return RawFormat.HRLine(ts: timestamp, mono: sink.clock?.sampleTime(unix: timestamp), bpm: bpm)
        })
    }

    private func closeHeartRate() {
        heartRateSink.withLock { $0?.gate.close() }
    }

    nonisolated func workoutBuilderDidCollectEvent(_ workoutBuilder: HKLiveWorkoutBuilder) {}

    // MARK: HKWorkoutSessionDelegate

    /// The generation of `session` if it is the current one. Callbacks from a session that
    /// was replaced, canceled or stopped are not interruptions.
    private nonisolated func currentGeneration(of session: HKWorkoutSession) -> Int? {
        state.withLock { state in state.session === session ? generation.withLock { $0 } : nil }
    }

    nonisolated func workoutSession(
        _ workoutSession: HKWorkoutSession, didChangeTo toState: HKWorkoutSessionState,
        from fromState: HKWorkoutSessionState, date: Date
    ) {
        guard toState == .ended || toState == .stopped, !isStopping.withLock({ $0 }),
            let generation = currentGeneration(of: workoutSession)
        else { return }
        onInterruption(self, "The workout session ended unexpectedly.", generation)
    }

    nonisolated func workoutSession(_ workoutSession: HKWorkoutSession, didFailWithError error: any Error) {
        guard !isStopping.withLock({ $0 }), let generation = currentGeneration(of: workoutSession) else { return }
        onInterruption(self, "The workout session failed: \(error.localizedDescription)", generation)
    }

    nonisolated func workoutSession(
        _ workoutSession: HKWorkoutSession, didReceiveDataFromRemoteWorkoutSession data: [Data]
    ) {
        guard currentGeneration(of: workoutSession) != nil else { return }
        onRemoteData(data)
    }
}

/// What `WorkoutSource.activeSession` reads of a session HealthKit hands back.
protocol RecoverableWorkout {
    var state: HKWorkoutSessionState { get }
    var type: HKWorkoutSessionType { get }
}

extension HKWorkoutSession: RecoverableWorkout {}
