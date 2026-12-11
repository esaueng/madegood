import AlarmKit
import AppIntents
import Observation
import SwiftUI
import WaterKit

/// AlarmKit owns delivery even when the app cannot receive a location callback.
@MainActor
@Observable
final class AnchorGPSWatchdog {
    private let system: AnchorSystemAlarms
    private var loss = AnchorGPSLoss()
    private var knownAlarms = AnchorGPSLoss.Alarms()
    private var ownership = AlarmOwnership()
    private var update: Task<Void, Never>?
    private var retry: Task<Void, Never>?
    private var periodicCheck: Task<Void, Never>?
    private var retryMultiplier = 1
    private var reconcileRequested = false
    private var isActive = false
    private var needsLegacyDeadline = false
    private let clock: () -> ClockReading
    private let defaults: UserDefaults?
    private let retryDelay: Duration
    private let checkInterval: Duration
    private(set) var hasSystemAlarm = false
    /// A GPS backup alarm is scheduled or sounding in AlarmKit now, read live, or as the app
    /// last knew it when AlarmKit can't be read (`AnchorWatch.silencesRecordAlerts`).
    var hasScheduledAlarm: Bool {
        let alarms = (try? system.snapshot()) ?? knownAlarms
        return !alarms.pending.isEmpty || !alarms.sounding.isEmpty
    }
    /// A GPS-loss alarm seen sounding. Like every way this alarm comes due, rings or is
    /// stopped (`reconcileOnce`, `reconcileAfterSystemStop`, `stopSoundingAlarms`, a late
    /// cancel), it is a safety event (`SafetyEvents`): the latch errs on the side of firing.
    private(set) var hasSoundingAlarm = false {
        didSet { if hasSoundingAlarm, !oldValue { SafetyEvents.fire() } }
    }

    struct ClockReading {
        let uptime: TimeInterval
        let wallTime: Date

        static var live: Self {
            // CLOCK_MONOTONIC_RAW includes time asleep and survives process relaunch.
            Self(uptime: Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9, wallTime: .now)
        }
    }

    private struct SavedDeadline: Codable {
        let deadline: AnchorGPSLoss.Checkpoint
        let alarms: AnchorGPSLoss.Alarms?
        let ownership: AlarmOwnership?
    }

    // These slots belong to the arming whose deadline we persist alongside them.
    private struct AlarmOwnership: Codable {
        var currentID: UUID?
        var installingID: UUID?
    }

    private static let storageKey = "anchorWatch.watchdog"
    private enum ScheduleError: Error { case noFreeSlot }

    // Stable IDs survive relaunch. The third slot allows renewal while an old
    // alarm is still sounding and another is pending.
    private static let slots = [
        UUID(uuidString: "6D1D54FC-BB7A-41D6-80E7-E777EC3F9DAC")!,
        UUID(uuidString: "898CF3F4-3EE4-4CF2-83B9-EFC5A017EB58")!,
        UUID(uuidString: "E59F97B2-3254-46DF-ADDF-A09065F9087B")!,
    ]

    init(
        system: AnchorSystemAlarms? = nil,
        clock: @escaping () -> ClockReading = { .live },
        defaults: UserDefaults? = .standard,
        retryDelay: Duration = .seconds(1),
        checkInterval: Duration = .seconds(60)
    ) {
        self.system = system ?? .live(slots: Self.slots, title: "Check anchor and GPS")
        self.clock = clock
        self.defaults = defaults
        self.retryDelay = retryDelay
        self.checkInterval = checkInterval
    }

    func start(restoring: Bool = false) {
        let saved = restoring
            ? defaults?.data(forKey: Self.storageKey).flatMap { try? JSONDecoder().decode(SavedDeadline.self, from: $0) }
            : nil
        loss.arm(at: clock().uptime, restoring: restoring, checkpoint: saved?.deadline)
        knownAlarms = saved?.alarms ?? .init()
        ownership = saved?.ownership ?? AlarmOwnership(currentID: Self.soleAlarmID(in: knownAlarms))
        hasSystemAlarm = false
        needsLegacyDeadline = restoring && saved == nil
        if !needsLegacyDeadline { persistDeadline() }
        updatePeriodicCheck()
        reconcile()
    }

    func renew(fixAge: TimeInterval, assessment: AnchorAlarm.FixAssessment) {
        let previous = loss.request
        loss.recordFix(at: clock().uptime - fixAge, assessment: assessment)
        guard loss.request != previous else { return }
        needsLegacyDeadline = false
        persistDeadline()
        enqueueReconciliation()
    }

    func observeAlarmChanges(onChange: @MainActor (AnchorSystemAlarms.Snapshot) -> Void = { _ in }) async {
        await system.observeChanges { snapshot in
            let sounding = snapshot.sounding.intersection(Self.slots)
            // Keep alerting transitions even when an async schedule delays a
            // fresh read until after the user has already tapped Stop.
            if !sounding.isSubset(of: knownAlarms.sounding) {
                knownAlarms.sounding.formUnion(sounding)
                persistDeadline()
            }
            hasSoundingAlarm = !sounding.isEmpty
            enqueueReconciliation()
            onChange(snapshot)
        }
    }

    func setActive(_ active: Bool) {
        isActive = active
        updatePeriodicCheck()
    }

    private func updatePeriodicCheck() {
        guard isActive, loss.request != nil else {
            periodicCheck?.cancel()
            periodicCheck = nil
            return
        }
        guard periodicCheck == nil else { return }
        periodicCheck = Task { [weak self, checkInterval] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: checkInterval) } catch { return }
                guard let self, !Task.isCancelled else { return }
                enqueueReconciliation()
            }
        }
    }

    func stopSoundingAlarms() {
        guard let snapshot = try? system.snapshot() else { return }
        for id in snapshot.sounding {
            if (try? system.stopSounding(id)) == true {
                // It rang, whether or not this app saw it sounding.
                SafetyEvents.fire()
                // Reconcile the disappearance the same way as a system Stop.
                knownAlarms.sounding.insert(id)
                persistDeadline()
            }
        }
        reconcile()
    }

    /// Foreground and authorization changes can clear an error during backoff.
    func reconcile() {
        retry?.cancel()
        retry = nil
        retryMultiplier = 1
        enqueueReconciliation()
    }

    func reconcileAfterSystemStop(id: UUID) async {
        guard Self.slots.contains(id) else { return }
        // The user stopped it from the alarm (the Lock Screen too): it rang, whether or not
        // this app saw it sounding.
        SafetyEvents.fire()
        // A Stop action can confirm delivery before we've seen the alarm ring
        // or received the result of an install.
        if knownAlarms.pending[id] != nil || ownership.installingID == id {
            knownAlarms.sounding.insert(id)
            persistDeadline()
        }
        reconcile()
        await update?.value
    }

    private func enqueueReconciliation() {
        reconcileRequested = true
        guard update == nil, retry == nil else { return }
        update = Task {
            defer { update = nil }
            while reconcileRequested {
                reconcileRequested = false
                do {
                    try await reconcileOnce()
                    retryMultiplier = 1
                } catch {
                    scheduleRetry()
                    return
                }
            }
        }
    }

    func stop() {
        loss.disarm()
        knownAlarms = .init()
        ownership = .init()
        hasSystemAlarm = false
        needsLegacyDeadline = false
        persistDeadline()
        updatePeriodicCheck()
        // Cancel promptly, then sweep again if a schedule was still in flight.
        if let snapshot = try? system.snapshot() {
            hasSoundingAlarm = !snapshot.sounding.isEmpty
            try? cancelPending(in: snapshot, keeping: nil)
        }
        reconcile()
    }

    private func scheduleRetry() {
        let delay = retryDelay * retryMultiplier
        retryMultiplier = min(retryMultiplier * 2, 60)
        retry = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard !Task.isCancelled else { return }
            self?.retry = nil
            self?.enqueueReconciliation()
        }
    }

    private func reconcileOnce() async throws {
        let snapshot: AnchorSystemAlarms.Snapshot
        do {
            snapshot = try system.snapshot()
        } catch {
            hasSystemAlarm = false
            throw error
        }
        hasSoundingAlarm = !snapshot.sounding.isEmpty
        guard loss.request != nil else {
            try cancelPending(in: snapshot, keeping: nil)
            return
        }

        let now = clock()
        var changed = needsLegacyDeadline || knownAlarms != snapshot
        if needsLegacyDeadline {
            needsLegacyDeadline = false
            ownership.currentID = snapshot.earliestPending?.key ?? Self.soleAlarmID(in: snapshot)
            if let fallback = snapshot.earliestPending {
                loss.adoptLegacyAlarm(remaining: fallback.value.timeIntervalSince(now.wallTime), at: now.uptime)
            }
        }
        if let installing = ownership.installingID,
            snapshot.pending[installing] != nil || snapshot.sounding.contains(installing)
                || knownAlarms.sounding.contains(installing)
        {
            ownership.currentID = installing
            ownership.installingID = nil
            changed = true
        }
        let stopped = snapshot.stoppedAlarms(since: knownAlarms)
        // Rang and went away: delivered and stopped, even between two snapshots.
        if !stopped.isEmpty { SafetyEvents.fire() }
        if let current = ownership.currentID, stopped.contains(current) {
            ownership.currentID = nil
            loss.snooze(at: now.uptime)
            changed = true
        }
        knownAlarms = snapshot
        if changed { persistDeadline() }
        guard let request = loss.request else { return }
        // Due: the alarm rings now or is about to, whatever AlarmKit shows yet.
        if request.deadline <= now.uptime { SafetyEvents.fire() }

        let desired = now.wallTime.addingTimeInterval(request.delay(at: now.uptime))
        hasSystemAlarm = hasSoundingAlarm || snapshot.pending.values.contains {
            $0 >= now.wallTime && $0.timeIntervalSince(desired) <= 1
        }
        switch request.plan(for: snapshot, slots: Self.slots, at: now.uptime, wallTime: now.wallTime) {
        case .keep(let current):
            hasSystemAlarm = true
            try cancelPending(in: snapshot, keeping: current)
            return
        case .waitForStop:
            return
        case .makeSpace(let fallback):
            try cancelPending(in: snapshot, keeping: fallback)
            throw ScheduleError.noFreeSlot
        case .install(let next):
            // AlarmKit may install this free slot before schedule returns. Save
            // its ownership now so a relaunch can recognize it, and keep the
            // current owner in case the replacement never reaches AlarmKit.
            ownership.installingID = next
            persistDeadline()
            do {
                try await system.schedule(next, desired)
            } catch {
                if loss.isCurrent(request), ownership.installingID == next {
                    ownership.installingID = nil
                    persistDeadline()
                }
                throw error
            }
            if loss.isCurrent(request) {
                ownership.currentID = next
                ownership.installingID = nil
                knownAlarms.pending[next] = desired
                hasSystemAlarm = true
                persistDeadline()
            }
        }
        // Read actual AlarmKit state again before touching the previous alarm.
        // The old one may now be ringing, or the user may have disarmed.
        reconcileRequested = true
    }

    private func cancelPending(in snapshot: AnchorSystemAlarms.Snapshot, keeping id: UUID?) throws {
        for other in snapshot.pendingToCancel(keeping: id) {
            guard let deadline = snapshot.pending[other],
                canCancelPendingAnchorAlarm(deadline: deadline, now: clock().wallTime)
            else { continue }
            let result: AnchorCancelResult
            do {
                result = try system.cancelPending(other)
            } catch {
                // The alarm's state is unknown: it may be ringing (`SafetyEvents`).
                SafetyEvents.fire()
                throw error
            }
            guard result != .notCancelled else { continue }
            knownAlarms.pending.removeValue(forKey: other)
            if ownership.currentID == other { ownership.currentID = nil }
            // It may have started ringing: a safety event even after a disarm, which clears
            // the request before it cancels (`stop`).
            if result == .cancelledLate { SafetyEvents.fire() }
            if result == .cancelledLate, loss.request != nil {
                // The app was suspended between the check and the cancel long enough
                // for the alarm to have started ringing: never leave that silenced
                // without a word. Sound the backup again now; Stop snoozes it as usual.
                loss.alertNow(at: clock().uptime)
                reconcileRequested = true
            }
            persistDeadline()
        }
    }

    private static func soleAlarmID(in snapshot: AnchorSystemAlarms.Snapshot) -> UUID? {
        let ids = snapshot.sounding.union(snapshot.pending.keys)
        return ids.count == 1 ? ids.first : nil
    }

    private func persistDeadline() {
        let data = loss.checkpoint(at: clock().uptime).flatMap {
            try? JSONEncoder().encode(SavedDeadline(deadline: $0, alarms: knownAlarms, ownership: ownership))
        }
        defaults?.set(data, forKey: Self.storageKey)
    }
}

/// What an automatic cancel of a pending anchor alarm did.
enum AnchorCancelResult: Equatable {
    /// The alarm was not pending, or was too close to due to cancel safely.
    case notCancelled
    case cancelled
    /// Canceled, but iOS ran the cancel so long after the check that the alarm may
    /// already have started ringing: the caller sounds it again.
    case cancelledLate
}

struct AnchorSystemAlarms {
    typealias Snapshot = AnchorGPSLoss.Alarms

    var snapshot: @MainActor () throws -> Snapshot
    var schedule: @MainActor (UUID, Date) async throws -> Void
    var cancelPending: @MainActor (UUID) throws -> AnchorCancelResult
    var stopSounding: @MainActor (UUID) throws -> Bool
    var observeChanges: @MainActor (@MainActor (Snapshot) -> Void) async -> Void

    @MainActor
    private static func snapshot(of alarms: [Alarm], slots: [UUID]? = nil) -> Snapshot {
        var snapshot = Snapshot()
        for alarm in alarms where slots?.contains(alarm.id) ?? true {
            if alarm.state == .alerting {
                snapshot.sounding.insert(alarm.id)
            } else if alarm.state == .scheduled, case .fixed(let deadline) = alarm.schedule {
                snapshot.pending[alarm.id] = deadline
            }
        }
        return snapshot
    }

    static func live(slots: [UUID], title: LocalizedStringResource) -> Self {
        Self(
            snapshot: { try snapshot(of: AlarmManager.shared.alarms, slots: slots) },
            schedule: { id, deadline in
                let configuration = anchorAlarmConfiguration(id: id, title: title, deadline: deadline)
                _ = try await AlarmManager.shared.schedule(id: id, configuration: configuration)
            },
            cancelPending: { try cancelPendingAnchorAlarm(id: $0) },
            stopSounding: { try stopSoundingAnchorAlarm(id: $0) },
            observeChanges: { changed in
                for await alarms in AlarmManager.shared.alarmUpdates { changed(snapshot(of: alarms)) }
            }
        )
    }
}

func canCancelPendingAnchorAlarm(deadline: Date, now: Date) -> Bool {
    // AlarmKit offers no atomic check-and-cancel. If iOS suspends the app past
    // this 10 s margin between calls, cancel can remove an alarm that started ringing;
    // `guardedAnchorCancel` detects that and the caller sounds the alarm again.
    deadline.timeIntervalSince(now) > 10
}

/// Cancels a pending alarm due at `deadline` only while it is more than 10 s from due,
/// and reports a cancel that may have removed an alarm that had started ringing: one
/// that finished within a second of when the alarm was due, or later.
///
/// AlarmKit fires a fixed alarm by the wall clock, which can be corrected either way at
/// any moment, so the time left is estimated three ways and the smallest counts: by the
/// monotonic clock since `checkedAt` (read as a pair, monotonic first, before the
/// alarm's state), by the monotonic clock since the guard's own wall-clock reading, and
/// by the wall clock now. Each estimate only adds caution: the cancel needs all of them
/// above 10 s, and any one below 1 s afterwards reports it late.
func guardedAnchorCancel(
    deadline: Date, checkedAt: (monotonic: TimeInterval, wall: Date), monotonicNow: () -> TimeInterval,
    wallClock: () -> Date, cancel: () throws -> Void
) rethrows -> AnchorCancelResult {
    let leftAtCheck = deadline.timeIntervalSince(checkedAt.wall)
    let guardedAt = (monotonic: monotonicNow(), wall: wallClock())
    let leftAtGuard = deadline.timeIntervalSince(guardedAt.wall)
    func left() -> TimeInterval {
        let monotonic = monotonicNow()
        return min(
            leftAtCheck - (monotonic - checkedAt.monotonic), leftAtGuard - (monotonic - guardedAt.monotonic),
            deadline.timeIntervalSince(wallClock()))
    }
    guard canCancelPendingAnchorAlarm(deadline: deadline, now: guardedAt.wall), left() > 10 else {
        return .notCancelled
    }
    try cancel()
    return left() < 1 ? .cancelledLate : .cancelled
}

@MainActor
@discardableResult
func cancelPendingAnchorAlarm(id: UUID) throws -> AnchorCancelResult {
    let manager = AlarmManager.shared
    let monotonic = { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9 }
    // Both clocks before AlarmKit's state, monotonic first: a suspension anywhere after
    // the monotonic reading is counted, and only shortens the margin.
    let checkedAt = (monotonic: monotonic(), wall: Date.now)
    guard let alarm = try manager.alarms.first(where: { $0.id == id }),
        alarm.state == .scheduled, case .fixed(let deadline) = alarm.schedule
    else { return .notCancelled }
    return try guardedAnchorCancel(
        deadline: deadline, checkedAt: checkedAt, monotonicNow: monotonic, wallClock: { Date.now },
        cancel: { try manager.cancel(id: id) })
}

@MainActor
@discardableResult
func stopSoundingAnchorAlarm(id: UUID) throws -> Bool {
    let manager = AlarmManager.shared
    guard try manager.alarms.contains(where: { $0.id == id && $0.state == .alerting }) else { return false }
    try manager.stop(id: id)
    return true
}

// AlarmKit handles Stop. The intent lets reconciliation run in the app process
// even when the user stops an alarm from the Lock Screen.
struct AnchorAlarmStopIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Stop anchor alarm"
    static let isDiscoverable = false

    @Parameter(title: "Alarm identifier") var alarmID: String

    init() {}

    init(id: UUID) {
        alarmID = id.uuidString
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        if let id = UUID(uuidString: alarmID) {
            await AnchorWatch.shared.reconcileAfterSystemStop(id: id)
        }
        return .result()
    }
}

struct AnchorAlarmMetadata: AlarmMetadata {}

func anchorAlarmConfiguration(
    id: UUID, title: LocalizedStringResource, deadline: Date
) -> AlarmManager.AlarmConfiguration<AnchorAlarmMetadata> {
    let alert: AlarmPresentation.Alert
    if #available(iOS 26.1, *) {
        alert = .init(title: title)
    } else {
        let stop = AlarmButton(text: "Stop", textColor: .white, systemImageName: "stop.fill")
        alert = .init(title: title, stopButton: stop)
    }
    let attributes = AlarmAttributes<AnchorAlarmMetadata>(
        presentation: AlarmPresentation(alert: alert), tintColor: .red)
    return .alarm(schedule: .fixed(deadline), attributes: attributes, stopIntent: AnchorAlarmStopIntent(id: id))
}
