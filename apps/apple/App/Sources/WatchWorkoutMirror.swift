import Foundation
import HealthKit
import Observation
import WaterKit

/// Receives read-only live snapshots. The watch owns the recording and its lifecycle.
@MainActor
@Observable
final class WatchWorkoutMirror: NSObject, HKWorkoutSessionDelegate {
    static let shared = WatchWorkoutMirror()

    private enum Event: Sendable {
        case attached(HKWorkoutSession)
        case data(HKWorkoutSession, [Data])
        case disconnected(HKWorkoutSession)
        case stopped(HKWorkoutSession)
    }

    private let healthStore = HKHealthStore()
    private var session: HKWorkoutSession?
    private var state = WorkoutMirrorState()
    /// The session the user tapped "Heading back" for here, until the watch confirms it.
    private var pendingHeadingBack: UUID?
    nonisolated private let events: AsyncStream<Event>.Continuation

    var connectedSnapshot: WorkoutMirrorSnapshot? { state.connectedSnapshot }
    var lastConfirmed: WorkoutMirrorSnapshot? { state.lastConfirmed }
    var isAttached: Bool { state.isAttached }

    func isStale(at now: Date) -> Bool { state.isStale(at: now) }
    func dismissStale() { state.dismissIfStale(at: .now) }

    private override init() {
        let (stream, events) = AsyncStream.makeStream(of: Event.self)
        self.events = events
        super.init()
        guard HKHealthStore.isHealthDataAvailable(), !DemoFeed.isEnabled else { return }
        // Keep one ordered handoff from the HealthKit callbacks to the main actor.
        Task { [weak self] in
            for await event in stream { self?.handle(event) }
        }
        healthStore.workoutSessionMirroringStartHandler = { [weak self] session in
            guard let self, session.type == .mirrored,
                session.state != .ended, session.state != .stopped
            else { return }
            events.yield(.attached(session))
            session.delegate = self
        }
    }

    private func handle(_ event: Event) {
        switch event {
        case .attached(let source):
            session = source
            state.connect(ObjectIdentifier(source))
        case .data(let source, let packets):
            guard session === source else { return }
            let decoder = JSONDecoder()
            for packet in packets {
                if let snapshot = try? decoder.decode(WorkoutMirrorSnapshot.self, from: packet) {
                    receive(snapshot, from: ObjectIdentifier(source))
                }
            }
        case .disconnected(let source):
            close(source, stopped: false)
        case .stopped(let source):
            close(source, stopped: true)
        }
    }

    /// Sends "Heading back" for the watch's turnaround alert in `session`. It is resent with
    /// each new snapshot until one confirms it (`LiveReadings.turnaroundHeadedBack`) or
    /// another session starts, so a dropped message is not lost.
    func sendHeadingBack(session: UUID) {
        pendingHeadingBack = session
        sendPending()
    }

    private func sendPending() {
        guard let pending = pendingHeadingBack else { return }
        if let latest = state.lastConfirmed {
            guard latest.sessionID == pending else {
                pendingHeadingBack = nil
                return
            }
            if latest.readings.turnaroundHeadedBack == true {
                pendingHeadingBack = nil
                return
            }
        }
        guard let session,
            let data = try? JSONEncoder().encode(WorkoutMirrorCommand(sessionID: pending, kind: .turnaroundHeadingBack))
        else { return }
        Task { try? await session.sendToRemoteWorkoutSession(data: data) }
    }

    private func receive(_ snapshot: WorkoutMirrorSnapshot, from connection: ObjectIdentifier) {
        let before = state.lastConfirmed
        state.receive(snapshot, from: connection)
        guard let accepted = state.lastConfirmed, accepted != before else { return }
        sendPending()
        // A mark on the watch shows on the phone too, and stays until cleared (PLAN §5).
        // ManOverboard keeps, across relaunches, which watch marks it took (with the
        // sequence that delivered each) and which were cleared, by mark ID.
        if ManOverboard.shared.applyMirrored(
            accepted.watchMarks, clearedByWatch: accepted.manOverboardCleared, sessionID: accepted.sessionID,
            sequence: accepted.sequence)
        {
            Haptics.play(.manOverboard)
        }
    }

    private func close(_ source: HKWorkoutSession, stopped: Bool) {
        guard session === source else { return }
        let connection = ObjectIdentifier(source)
        if stopped {
            state.stop(connection)
        } else {
            state.disconnect(connection)
        }
        session = nil
    }

    #if DEBUG
        func seedDemoIfRequested() {
            guard DemoFeed.isEnabled, ProcessInfo.processInfo.arguments.contains("-demoWatchMirror"),
                lastConfirmed == nil
            else { return }
            let source = NSObject()
            let connection = ObjectIdentifier(source)
            var readings = LiveReadings(nil)
            readings.speed = 5
            readings.pauseState = .manuallyPaused
            // `-demoWatchMOB`: the watch has marked man-overboard 150 m north of the demo
            // origin (a fake position, like the rest of the demo).
            var mark: ManOverboard.Mark?
            if ProcessInfo.processInfo.arguments.contains("-demoWatchMOB") {
                let point = Geo.destination(
                    lat: DemoFeed.origin.lat, lon: DemoFeed.origin.lon, bearing: 0, distance: 150)
                mark = ManOverboard.Mark(
                    latitude: point.lat, longitude: point.lon, markedAt: .now, positionAt: .now, positionAge: 0)
            }
            state.connect(connection)
            let sessionID = UUID()
            receive(
                WorkoutMirrorSnapshot(
                    sessionID: sessionID, sequence: 1, sport: .canoe, sentAt: .now, readings: readings,
                    manOverboard: mark, manOverboardMarks: mark.map { [$0] } ?? [], manOverboardCleared: []),
                from: connection)
            // `-demoWatchMOBAfterPress`: the watch marks 5 s after a MOB press on the phone,
            // so a test can see a new target arrive while the phone's Clear card is open.
            guard ProcessInfo.processInfo.arguments.contains("-demoWatchMOBAfterPress") else { return }
            let laterReadings = readings
            Task { [weak self] in
                while ManOverboard.shared.awaitingFixSince == nil {
                    try? await Task.sleep(for: .milliseconds(250))
                }
                try? await Task.sleep(for: .seconds(5))
                let point = Geo.destination(
                    lat: DemoFeed.origin.lat, lon: DemoFeed.origin.lon, bearing: 0, distance: 150)
                let mark = ManOverboard.Mark(
                    latitude: point.lat, longitude: point.lon, markedAt: .now, positionAt: .now, positionAge: 0)
                // `source` keeps the connection's identity alive until the mark is sent.
                withExtendedLifetime(source) {
                    self?.receive(
                        WorkoutMirrorSnapshot(
                            sessionID: sessionID, sequence: 2, sport: .canoe, sentAt: .now, readings: laterReadings,
                            manOverboard: mark, manOverboardMarks: [mark], manOverboardCleared: []),
                        from: connection)
                }
            }
        }
    #endif

    nonisolated func workoutSession(
        _ workoutSession: HKWorkoutSession, didReceiveDataFromRemoteWorkoutSession data: [Data]
    ) {
        events.yield(.data(workoutSession, data))
    }

    nonisolated func workoutSession(
        _ workoutSession: HKWorkoutSession, didChangeTo toState: HKWorkoutSessionState,
        from fromState: HKWorkoutSessionState, date: Date
    ) {
        if toState == .stopped || toState == .ended {
            events.yield(.stopped(workoutSession))
        }
    }

    nonisolated func workoutSession(
        _ workoutSession: HKWorkoutSession, didDisconnectFromRemoteDeviceWithError error: (any Error)?
    ) {
        events.yield(.disconnected(workoutSession))
    }

    nonisolated func workoutSession(_ workoutSession: HKWorkoutSession, didFailWithError error: any Error) {
        events.yield(.stopped(workoutSession))
    }
}
