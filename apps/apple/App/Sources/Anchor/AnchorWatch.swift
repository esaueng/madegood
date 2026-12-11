import AlarmKit
import AudioToolbox
import CoreLocation
import Observation
import SwiftUI
import UIKit
import WaterKit

/// Owns the iPhone's anchor watch independently of any recording or screen.
@MainActor
@Observable
final class AnchorWatch: NSObject {
    static let shared: AnchorWatch = {
        let watch = AnchorWatch(
            system: .live(slots: soundSlots, title: "Anchor dragging"),
            clock: { .live }, defaults: .standard)
        watch.startMonitoring()
        return watch
    }()

    private struct SavedWatch: Codable {
        let point: AnchorAlarm.Point
        let radius: Double
        var alertPending = false
        var confirmedOutside: Bool?
        var snooze: DriftSnooze?
        var observedSounding: Set<UUID>?
        var snoozeUntil: Date?  // Legacy wall-clock snooze, migrated on restore.
    }

    private struct DriftSnooze: Codable {
        let measuredAt: TimeInterval
        let deadline: TimeInterval

        func remaining(at uptime: TimeInterval) -> TimeInterval {
            // A reboot can reset uptime. An uncertain deadline is due now.
            uptime >= measuredAt ? deadline - uptime : 0
        }
    }

    struct Position {
        let point: AnchorAlarm.Point
        let accuracy: Double?
        let measuredAt: ContinuousClock.Instant

        var isFresh: Bool { measuredAt.duration(to: .now) <= .seconds(15) }
        var isUsable: Bool {
            isFresh && accuracy.map { $0 <= AnchorAlarm.maximumAccuracy } == true
        }
    }

    /// The alarm's placement of one fix it assessed.
    private struct Assessed {
        let placement: AnchorAlarm.Placement
        let measuredAt: ContinuousClock.Instant
    }

    private static let storageKey = "anchorWatch.configuration"
    // Keep the original stable ID for upgrades. A second slot lets a clock
    // correction install a replacement before canceling the old alarm.
    static let soundID = UUID(uuidString: "235026A9-7F06-46D1-AB58-12CC791B87EA")!
    private static let soundSlots = [soundID, UUID(uuidString: "837294E8-DBFD-4775-A1CE-86CF282A85DD")!]

    private let location = CLLocationManager()
    private let alarms = AlarmManager.shared
    private let gpsWatchdog: AnchorGPSWatchdog
    private let system: AnchorSystemAlarms
    private let clock: () -> AnchorGPSWatchdog.ClockReading
    private let defaults: UserDefaults
    private var serviceSession: CLServiceSession?
    private var backgroundActivity: CLBackgroundActivitySession?
    private let startedAt = ContinuousClock.now
    private var viewerCount = 0
    private var locationRunning = false
    private var demoUpdates: Task<Void, Never>?
    private var scheduleTask: Task<Void, Never>?
    private var driftRetry: Task<Void, Never>?
    private var evidenceStartedAt = ContinuousClock.now
    private var saved: SavedWatch? {
        // A drift alarm coming due is a safety event (`SafetyEvents`); so are scheduling it,
        // its Stop and a failure to schedule it (`driftAlarmStopped`, `scheduleDriftAlarm`).
        didSet { if saved?.alertPending == true, oldValue?.alertPending != true { SafetyEvents.fire() } }
    }
    private var driftRevision = 0

    /// Arming it is a safety event (`SafetyEvents`): an iPhone recording plays no record
    /// alert while its own anchor watch is armed (`silencesRecordAlerts`).
    private(set) var watch: AnchorAlarm? {
        didSet { if watch != nil, oldValue == nil { SafetyEvents.fire() } }
    }
    private(set) var position: Position?
    private var assessed: Assessed?

    /// Where the alarm placed the current position, for the swing gauge: nil unless the
    /// alarm assessed this very fix and it is still fresh and usable. The gauge shows
    /// this and never classifies a fix itself.
    var placement: AnchorAlarm.Placement? {
        guard let position, position.isUsable, let assessed, assessed.measuredAt == position.measuredAt else {
            return nil
        }
        return assessed.placement
    }

    /// Drift confirmed and not yet cleared by a confidently inside fix, whether or not
    /// the alarm is sounding (a Stop snoozes it, it does not clear drift).
    var isDriftConfirmed: Bool { watch?.isDrifting == true }
    /// What every anchor status surface shows as "Anchor dragging": sounding, or
    /// snoozed while drift is still confirmed.
    var showsDragging: Bool { isAlarming || isDriftConfirmed }
    private(set) var locationBlocked = false
    private(set) var alarmPermissionDenied = false
    private(set) var alarmError = false
    var gpsAlarmNeedsAttention: Bool { watch != nil && !DemoFeed.isEnabled && !gpsWatchdog.hasSystemAlarm }
    private(set) var isArming = false

    var isViewing: Bool { viewerCount > 0 }
    var isAlarming: Bool { saved?.alertPending == true || (watch != nil && driftSounding) }
    private(set) var driftSounding = false {
        didSet { if driftSounding, !oldValue { SafetyEvents.fire() } }
    }
    var gpsLossSounding: Bool { gpsWatchdog.hasSoundingAlarm }
    var canStopDrift: Bool { driftSounding || (DemoFeed.isEnabled && isAlarming) }
    var hasSoundingAlarm: Bool { driftSounding || gpsLossSounding }
    /// Any anchor alarm, drift or GPS loss, is due or sounding: spoken cues stay quiet.
    var ownsAudio: Bool { isAlarming || hasSoundingAlarm }
    /// Armed, or any anchor alarm (drift or GPS backup) still scheduled, due or sounding, as
    /// after a disarm too close to due to cancel it: an iPhone recording plays no record
    /// alert now (`SafetyEvents.isAnchorActive`). Armed counts in itself, because its alarms
    /// can ring before this app hears of them. The scheduled alarms are read from AlarmKit
    /// on a disarm and on every AlarmKit change (`refreshScheduledAlarms`), not on each
    /// recorder update.
    var silencesRecordAlerts: Bool { watch != nil || ownsAudio || hasScheduledAlarm }
    /// Any anchor alarm, drift or GPS backup, scheduled or sounding in AlarmKit when last read.
    private var hasScheduledAlarm = false

    /// Reads whether any anchor alarm is scheduled or sounding; when AlarmKit can't be read,
    /// the last state the app knew counts.
    private func refreshScheduledAlarms() {
        let drift: Bool
        if let snapshot = try? system.snapshot() {
            drift = !snapshot.pending.isEmpty || !snapshot.sounding.isEmpty
        } else {
            drift = wantsDriftAlarm || driftSounding
        }
        let scheduled = drift || gpsWatchdog.hasScheduledAlarm
        if scheduled != hasScheduledAlarm { hasScheduledAlarm = scheduled }
    }
    private var wantsDriftAlarm: Bool { saved?.alertPending == true || saved?.snooze != nil }

    init(
        system: AnchorSystemAlarms,
        clock: @escaping () -> AnchorGPSWatchdog.ClockReading,
        defaults: UserDefaults,
        gpsWatchdog: AnchorGPSWatchdog = AnchorGPSWatchdog()
    ) {
        self.system = system
        self.clock = clock
        self.defaults = defaults
        self.gpsWatchdog = gpsWatchdog
        super.init()
        if !DemoFeed.isEnabled,
            let data = defaults.data(forKey: Self.storageKey),
            let restored = try? JSONDecoder().decode(SavedWatch.self, from: data),
            let watch = AnchorAlarm(
                anchor: restored.point, radius: restored.radius,
                confirmedOutside: restored.confirmedOutside ?? restored.alertPending)
        {
            saved = restored
            self.watch = watch
            if let legacy = restored.snoozeUntil {
                let now = clock()
                let remaining = legacy.timeIntervalSince(now.wallTime)
                let delay = (0...AnchorAlarm.snoozeDuration).contains(remaining) ? remaining : 0
                saved?.snooze = DriftSnooze(measuredAt: now.uptime, deadline: now.uptime + delay)
                saved?.snoozeUntil = nil
                persist()
            }
        }
    }

    private func startMonitoring() {
        location.delegate = self
        location.activityType = .otherNavigation
        location.desiredAccuracy = kCLLocationAccuracyBest
        location.distanceFilter = kCLDistanceFilterNone
        location.pausesLocationUpdatesAutomatically = false
        refreshPermissions()
        if !DemoFeed.isEnabled {
            if watch == nil {
                gpsWatchdog.stop()
            } else {
                gpsWatchdog.start(restoring: true)
            }
            gpsWatchdog.setActive(UIApplication.shared.applicationState == .active)
            Task { [gpsWatchdog, weak self] in
                await gpsWatchdog.observeAlarmChanges { snapshot in
                    self?.rememberSounding(snapshot.sounding.intersection(Self.soundSlots))
                    self?.reconcileSound()
                    self?.refreshScheduledAlarms()
                }
            }
            Task { [weak self] in
                for await _ in NotificationCenter.default.notifications(named: UIApplication.significantTimeChangeNotification) {
                    self?.reconcileSound()
                    self?.gpsWatchdog.reconcile()
                }
            }
            Task { [weak self] in
                for await _ in AlarmManager.shared.authorizationUpdates {
                    self?.refreshPermissions()
                    self?.reconcileSound()
                    self?.gpsWatchdog.reconcile()
                }
            }
        }
        updateLocationDemand()
        reconcileSound()
        refreshScheduledAlarms()
    }

    func becameActive() {
        refreshPermissions()
        updateLocationDemand()
        if locationRunning, !DemoFeed.isEnabled { location.startUpdatingLocation() }
        reconcileSound()
        guard !DemoFeed.isEnabled else { return }
        gpsWatchdog.setActive(true)
        gpsWatchdog.reconcile()
    }

    func becameInactive() {
        gpsWatchdog.setActive(false)
    }

    func stopGPSLossAlarm() {
        gpsWatchdog.stopSoundingAlarms()
    }

    func reconcileAfterSystemStop(id: UUID) async {
        if Self.soundSlots.contains(id) {
            // The user stopped the drift alarm (the Lock Screen too): it rang, whether or not
            // this app saw it sounding, and even after a disarm (`SafetyEvents`).
            SafetyEvents.fire()
            rememberSounding([id])
            reconcileSound()
            await scheduleTask?.value
        } else {
            await gpsWatchdog.reconcileAfterSystemStop(id: id)
        }
    }

    func beginSetup() {
        viewerCount += 1
        refreshPermissions()
        if !DemoFeed.isEnabled, location.authorizationStatus == .notDetermined {
            location.requestWhenInUseAuthorization()
        }
        updateLocationDemand()
    }

    func endSetup() {
        viewerCount = max(0, viewerCount - 1)
        updateLocationDemand()
    }

    func arm(at point: AnchorAlarm.Point?, radius: Double) async {
        guard watch == nil, !isArming, position?.isUsable == true,
            let anchor = point ?? position?.point,
            let configured = AnchorAlarm(anchor: anchor, radius: radius)
        else { return }

        isArming = true
        defer { isArming = false }
        if !DemoFeed.isEnabled {
            do {
                let permission =
                    alarms.authorizationState == .notDetermined
                    ? try await AlarmManager.shared.requestAuthorization() : alarms.authorizationState
                alarmPermissionDenied = permission != .authorized
                alarmError = false
                guard !alarmPermissionDenied else { return }
            } catch {
                alarmError = true
                return
            }
        }

        // Location and the screen can change while the system's permission sheet is open.
        guard !Task.isCancelled, isViewing, position?.isUsable == true, !locationBlocked else { return }
        begin(configured, at: anchor, radius: radius)
    }

    /// Arms `configured` once permissions and the position are settled (`arm`); internal for
    /// tests.
    func begin(_ configured: AnchorAlarm, at anchor: AnchorAlarm.Point, radius: Double) {
        evidenceStartedAt = .now
        saved = SavedWatch(point: anchor, radius: radius)
        watch = configured
        if !DemoFeed.isEnabled { gpsWatchdog.start() }
        persist()
        updateLocationDemand()
    }

    func stopDriftAlarm() {
        if DemoFeed.isEnabled {
            driftAlarmStopped()
            return
        }
        guard let snapshot = try? system.snapshot() else { return }
        var stopped = Set<UUID>()
        for id in snapshot.sounding where (try? system.stopSounding(id)) == true {
            stopped.insert(id)
        }
        if !stopped.isEmpty {
            saved?.observedSounding?.subtract(stopped)
            driftAlarmStopped()
        }
        reconcileSound()
    }

    /// The drift alarm rang and was stopped, by the user in the app or from the alarm, or
    /// seen gone after ringing: a safety event (`SafetyEvents`) even if no snapshot ever
    /// showed it sounding.
    private func driftAlarmStopped() {
        SafetyEvents.fire()
        driftRevision += 1
        let now = clock().uptime
        saved?.alertPending = false
        saved?.snooze = watch?.snoozeDeadline(afterStopAt: now).map { DriftSnooze(measuredAt: now, deadline: $0) }
        alarmError = false
        persist()
    }

    func disarm() {
        driftRevision += 1
        saved = nil
        watch = nil
        assessed = nil
        alarmError = false
        persist()
        reconcileSound()
        if !DemoFeed.isEnabled { gpsWatchdog.stop() }
        // An alarm too close to due to cancel is left to ring: records stay silent until
        // AlarmKit reports it gone.
        refreshScheduledAlarms()
        updateLocationDemand()
    }

    private func refreshPermissions() {
        guard !DemoFeed.isEnabled else { return }
        switch location.authorizationStatus {
        case .denied, .restricted: locationBlocked = true
        default: locationBlocked = location.accuracyAuthorization == .reducedAccuracy
        }
        if locationBlocked { position = nil }
        alarmPermissionDenied = alarms.authorizationState == .denied
    }

    private func updateLocationDemand() {
        let shouldRun = watch != nil || isViewing
        if DemoFeed.isEnabled {
            if shouldRun, demoUpdates == nil {
                demoUpdates = Task { await runDemo() }
            } else if !shouldRun {
                demoUpdates?.cancel()
                demoUpdates = nil
                position = nil
            }
            return
        }

        // Standard updates continue when stationary and with the display locked.
        // Enabling background delivery only while armed keeps setup foreground-only.
        let authorized =
            location.authorizationStatus == .authorizedWhenInUse
            || location.authorizationStatus == .authorizedAlways
        let shouldTrack = shouldRun && authorized && !locationBlocked
        let background = shouldTrack && watch != nil
        if background, backgroundActivity == nil {
            serviceSession = CLServiceSession(authorization: .whenInUse)
            backgroundActivity = CLBackgroundActivitySession()
        } else if !background {
            backgroundActivity?.invalidate()
            backgroundActivity = nil
            serviceSession?.invalidate()
            serviceSession = nil
        }
        let restart = location.allowsBackgroundLocationUpdates != background
        if locationRunning, !shouldTrack || restart { location.stopUpdatingLocation() }
        location.allowsBackgroundLocationUpdates = background
        location.showsBackgroundLocationIndicator = background
        if shouldTrack, !locationRunning || restart { location.startUpdatingLocation() }
        locationRunning = shouldTrack
        if !shouldTrack { position = nil }
    }

    func ingest(point: AnchorAlarm.Point, accuracy: Double?, measuredAt: ContinuousClock.Instant) {
        if let position, measuredAt <= position.measuredAt { return }
        position = Position(point: point, accuracy: accuracy, measuredAt: measuredAt)
        guard watch != nil, measuredAt >= evidenceStartedAt, position?.isFresh == true else { return }
        let wasDrifting = watch?.isDrifting == true

        let elapsed = startedAt.duration(to: measuredAt).components
        let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        guard let assessment = watch?.assess(
            GPSFix(t: seconds, latitude: point.latitude, longitude: point.longitude, horizontalAccuracy: accuracy)
        ) else { return }
        let placement = assessment == .unusable ? nil : watch?.placement(at: point, accuracy: accuracy)
        assessed = placement.map { Assessed(placement: $0, measuredAt: measuredAt) }
        let confirmedOutside = watch?.isDrifting == true
        if wasDrifting != confirmedOutside {
            let cancelSnooze = !confirmedOutside && saved?.snooze != nil
            saved?.confirmedOutside = confirmedOutside
            if assessment == .driftConfirmed, !wantsDriftAlarm {
                driftRevision += 1
                saved?.alertPending = true
            } else if cancelSnooze {
                driftRevision += 1
                saved?.snooze = nil
            }
            persist()
            if assessment == .driftConfirmed || cancelSnooze { reconcileSound() }
        }
        if DemoFeed.isEnabled, let snooze = saved?.snooze, snooze.remaining(at: clock().uptime) <= 0 {
            saved?.snooze = nil
            saved?.alertPending = true
        }
        // Until the boat is confidently inside, preserve the GPS alarm as a
        // fallback even if overlapping fixes keep arriving during a drift snooze.
        if !DemoFeed.isEnabled, !confirmedOutside {
            let age = measuredAt.duration(to: .now).components
            gpsWatchdog.renew(fixAge: Double(age.seconds) + Double(age.attoseconds) / 1e18, assessment: assessment)
        }
    }

    private func persist() {
        guard !DemoFeed.isEnabled else { return }
        defaults.set(saved.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.storageKey)
    }

    // MARK: - System alarm

    private func rememberSounding(_ ids: Set<UUID>) {
        guard let saved, !ids.isSubset(of: saved.observedSounding ?? []) else { return }
        self.saved?.observedSounding = (saved.observedSounding ?? []).union(ids)
        persist()
    }

    func reconcileSound() {
        guard !DemoFeed.isEnabled, !alarmPermissionDenied else { return }
        guard let snapshot = try? system.snapshot() else {
            if wantsDriftAlarm {
                signalSoundFailure()
                retryDriftReconciliation()
            }
            return
        }
        do {
            driftSounding = !snapshot.sounding.isEmpty
            let observed = saved?.observedSounding ?? []
            let stopped = snapshot.stoppedAlarms(since: .init(sounding: observed))
            if observed != snapshot.sounding {
                saved?.observedSounding = snapshot.sounding
                persist()
            }
            if !stopped.isEmpty { driftAlarmStopped() }
            guard scheduleTask == nil else { return }

            if !wantsDriftAlarm {
                if try cancelDriftPending(in: snapshot) { soundDriftAgain() }
                return
            }
            if driftSounding { return }
            let now = clock()
            let remaining = saved?.snooze?.remaining(at: now.uptime)
            if let current = snapshot.pending.first(where: { _, deadline in
                guard let remaining else { return true }
                let fixedRemaining = deadline.timeIntervalSince(now.wallTime)
                return remaining <= 0 ? (-1...1.5).contains(fixedRemaining) : abs(fixedRemaining - remaining) <= 1
            }) {
                alarmError = false
                if try cancelDriftPending(in: snapshot, keeping: current.key) { soundDriftAgain() }
            } else if let next = Self.soundSlots.first(where: { snapshot.pending[$0] == nil }) {
                let delay = remaining.map { max(1, $0) } ?? 2
                scheduleDriftAlarm(id: next, deadline: now.wallTime.addingTimeInterval(delay))
            } else {
                // Keep the earlier fallback while freeing a slot. Imminent
                // pending alarms will fire on their own and are left alone.
                if try cancelDriftPending(in: snapshot, keeping: snapshot.earliestPending?.key) { soundDriftAgain() }
                retryDriftReconciliation()
            }
        } catch {
            if wantsDriftAlarm { signalSoundFailure() }
            retryDriftReconciliation()
        }
    }

    /// Returns whether a cancel may have silenced an alarm that had started ringing
    /// (`AnchorCancelResult.cancelledLate`).
    private func cancelDriftPending(in snapshot: AnchorSystemAlarms.Snapshot, keeping id: UUID? = nil) throws -> Bool {
        var late = false
        for (other, deadline) in snapshot.pending where other != id {
            guard canCancelPendingAnchorAlarm(deadline: deadline, now: clock().wallTime) else { continue }
            let result: AnchorCancelResult
            do {
                result = try system.cancelPending(other)
            } catch {
                // The alarm's state is unknown: it may be ringing (`SafetyEvents`).
                SafetyEvents.fire()
                throw error
            }
            // It may have started ringing, even with the watch disarmed (`SafetyEvents`): a
            // safety event now, before the next cancel can throw.
            if result == .cancelledLate {
                SafetyEvents.fire()
                late = true
            }
        }
        return late
    }

    /// After a cancel that may have silenced a drift alarm as it started ringing, sound
    /// it again while the watch is armed: the user stops a drift alarm, the app never
    /// silences one without a word.
    private func soundDriftAgain() {
        guard watch != nil else { return }
        driftRevision += 1
        saved?.snooze = nil
        saved?.alertPending = true
        persist()
        Task { [weak self] in self?.reconcileSound() }
    }

    /// Only while the drift alarm is due or snoozed (`wantsDriftAlarm`): scheduled to ring,
    /// a safety event (`SafetyEvents`).
    private func scheduleDriftAlarm(id: UUID, deadline: Date) {
        guard driftRetry == nil else { return }
        SafetyEvents.fire()
        let revision = driftRevision
        scheduleTask = Task {
            defer {
                scheduleTask = nil
                reconcileSound()
            }
            guard revision == driftRevision else { return }
            do {
                try await system.schedule(id, deadline)
            } catch {
                if revision == driftRevision { signalSoundFailure() }
                retryDriftReconciliation()
            }
        }
    }

    private func retryDriftReconciliation() {
        guard driftRetry == nil else { return }
        driftRetry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard let self else { return }
            driftRetry = nil
            reconcileSound()
        }
    }

    /// The drift alarm is wanted but could not be scheduled: the haptic stands in for it, a
    /// safety event (`SafetyEvents`) all the same.
    private func signalSoundFailure() {
        SafetyEvents.fire()
        alarmError = true
        if UIApplication.shared.applicationState == .active {
            Haptics.play(.anchorAlarm)
        }
    }

    private func runDemo() async {
        let drift = ProcessInfo.processInfo.arguments.contains("-demoAnchorDrift")
        var step = 0
        while !Task.isCancelled {
            let distance = drift && watch != nil ? max(0, Double(step - 2)) * 8 : 0
            let coordinate = Geo.destination(
                lat: DemoFeed.origin.lat, lon: DemoFeed.origin.lon, bearing: 90, distance: distance)
            if let point = AnchorAlarm.Point(latitude: coordinate.lat, longitude: coordinate.lon) {
                ingest(point: point, accuracy: 5, measuredAt: .now)
            }
            step = watch == nil ? 0 : step + 1
            try? await Task.sleep(for: .seconds(1))
        }
    }
}

extension AnchorWatch: CLLocationManagerDelegate {
    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        MainActor.assumeIsolated {
            refreshPermissions()
            updateLocationDemand()
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        MainActor.assumeIsolated {
            guard locationRunning, !locationBlocked else { return }
            let now = ContinuousClock.now
            let wallNow = Date.now
            for fix in locations {
                let age = wallNow.timeIntervalSince(fix.timestamp)
                guard (-1...15).contains(age),
                    let point = AnchorAlarm.Point(
                        latitude: fix.coordinate.latitude, longitude: fix.coordinate.longitude)
                else { continue }
                let accuracy = fix.horizontalAccuracy
                ingest(
                    point: point, accuracy: accuracy.isFinite && accuracy >= 0 ? accuracy : nil,
                    measuredAt: now - .seconds(max(0, age)))
            }
        }
    }
}
