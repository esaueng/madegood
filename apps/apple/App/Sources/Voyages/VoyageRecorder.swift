import CoreLocation
import Foundation
import HealthKitUI
import Observation
import SyncKit
import UIKit
import WaterKit

/// Owned by the phone's tab shell so capture continues across navigation.
///
/// A voyage's legs can start and end by themselves (#216, `VoyageAutoLegs`): a leg started
/// by hand, or watching for a departure, turns it on; ending a leg by hand or Stop
/// Watching turns it off. Location runs at full GPS while a leg records or a departure is
/// checked, and at low power while moored between legs (docs/voyage-recording.md).
@MainActor @Observable
final class VoyageRecorder {
    static let shared = VoyageRecorder()

    /// The screens' copy of the library, read again after each change and when device
    /// sync applies changes. Every change goes through `repository`, which sync shares.
    private var store: VoyageStore?
    @ObservationIgnored private var repository: VoyageRepository?
    @ObservationIgnored private var observer: (any NSObjectProtocol)?
    private var updateTask: Task<Void, Never>?
    private var lowPower: LowPowerLocation?
    private var serviceSession: CLServiceSession?
    private var backgroundSession: CLBackgroundActivitySession?
    private var auto: VoyageAutoLegs?
    /// Core Location reported the phone stationary since the last fix.
    private var stationaryBefore = false
    /// The active leg's fixes of the last two minutes, for a log entry's course and speed.
    private var recent: [VoyagePosition] = []
    private let barometer = VoyageBarometer()
    #if DEBUG && MADEGOOD_VOYAGES
        private var demoTask: Task<Void, Never>?
    #endif

    private(set) var lastError: String?
    private(set) var locationStatus = "Waiting for a precise location"
    /// `locationStatus` while watching for a departure with nothing to report.
    static let watchingStatus = "Watching for departure"
    /// The location the phone asks for now, while capturing.
    private(set) var demand: VoyageLocationDemand?

    var voyages: [Voyage] { store?.voyages ?? [] }
    var activeVoyage: Voyage? { store?.activeVoyage }
    var activeLeg: VoyageLeg? { store?.activeLeg }
    var fixCount: Int { store?.activeFixCount ?? 0 }
    var lastFix: VoyagePosition? { store?.activeLastFix }
    var latestGap: VoyageGap? { store?.activeLatestGap }
    var isCapturing: Bool { demand != nil }
    var isAvailable: Bool { store != nil }

    /// The voyage whose legs start and end by themselves, if any.
    var autoVoyageID: UUID? { auto?.state.voyageID }
    /// The voyage waiting, moored, for its next leg to start by itself.
    var watchingVoyage: Voyage? {
        guard activeLeg == nil, let id = autoVoyageID else { return nil }
        return voyages.first { $0.id == id }
    }

    /// Where the boat stands, for a voyage whose legs start and end by themselves.
    var autoStatus: String? {
        switch auto?.phase {
        case .moored: "Moored"
        case .departing: "Leaving the mooring"
        case .underway: "Under way"
        case .arriving: "Stopped"
        case nil: nil
        }
    }

    func openLibrary(_ manOverboard: ManOverboard = .shared, defaults: UserDefaults = .standard) {
        guard store == nil else { return }
        #if MADEGOOD_VOYAGES
            // Even if the library doesn't open: a watch mark refused at the limit is still
            // taken once one is cleared here.
            manOverboard.marksDidChange = { [weak self, weak manOverboard] in
                // After the press or the watch's mark has done its work: logging writes.
                Task { @MainActor in
                    guard let manOverboard else { return }
                    WatchManOverboardReceiver.retry(manOverboard: manOverboard)
                    self?.logManOverboardMarks(manOverboard)
                }
            }
            // The app may have stopped while it took the watch's marks, or after a mark was
            // cleared and before this (#402).
            WatchManOverboardReceiver.finish(manOverboard: manOverboard, defaults: defaults)
            WatchManOverboardReceiver.retry(manOverboard: manOverboard)
        #endif
        do {
            let repository = VoyageRepository.app
            let library = try repository.current()
            self.repository = repository
            #if MADEGOOD_VOYAGES
                makeLegDistanceReader(repository)
            #endif
            store = library
            observer = NotificationCenter.default.addObserver(
                forName: SyncModel.didApplyChanges, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.reload() }
            }
            // Only the active leg's voyage can start and end its legs by itself.
            auto = library.autoLegs.flatMap { state in
                library.activeVoyage.map { $0.id == state.voyageID } ?? true ? VoyageAutoLegs(state) : nil
            }
            lastError = nil
            publishGlance()
            #if MADEGOOD_VOYAGES
                retryWatchEntries()
            #endif
        } catch {
            lastError = "Couldn’t open the voyage library. \(error.localizedDescription)"
            #if MADEGOOD_VOYAGES
                // Entries from the watch kept from an earlier launch wait for it to open.
                scheduleWatchRetry()
            #endif
        }
    }

    /// Reads the library again: device sync changed it.
    func reload() {
        guard let current = try? repository?.current() else { return }
        store = current
        publishGlance()
        #if MADEGOOD_VOYAGES
            retryWatchEntries(afterChange: true)
        #endif
    }

    #if MADEGOOD_VOYAGES
        /// The active leg's distance so far, read off the main actor while the watch is in
        /// reach; made when the library opens.
        @ObservationIgnored private var legDistance: LegDistanceReader?

        private func makeLegDistanceReader(_ repository: VoyageRepository) {
            let reader = LegDistanceReader { leg in
                guard let store = try? repository.current(), let track = try? store.track(for: leg) else { return nil }
                let now = Date.now.timeIntervalSince1970
                return VoyageStats(legs: [.init(leg: leg, track: track)], log: [], now: now, utcOffset: { _ in 0 })
                    .distance
            }
            reader.onRead = { [weak self] in self?.publishGlance() }
            legDistance = reader
            WatchVoyageLink.shared.onRequest = { [weak self] in self?.publishGlance() }
        }

        /// Sends the watch what it shows of this voyage (#126, `WatchVoyageLink`).
        private func publishGlance() {
            let leg = activeLeg
            let distance = leg.flatMap {
                legDistance?.distance(for: $0, now: Self.now, wanted: WatchVoyageLink.shared.canReach)
            }
            let stopped = (leg != nil || watchingVoyage != nil) && !isCapturing
            let problem = stopped ? lastError ?? "Not recording. Open MadeGood on iPhone." : nil
            WatchVoyageLink.shared.send(
                VoyageGlance.make(
                    voyage: activeVoyage, leg: leg, watching: watchingVoyage, status: autoStatus, lastFix: lastFix,
                    legDistance: distance, problem: problem))
        }
    #else
        private func publishGlance() {}
    #endif

    func createVoyage(named name: String) -> Voyage? {
        perform { try edit { try $0.createVoyage(named: name) } }
    }

    /// Starts a leg by hand. The voyage's legs then end and start by themselves: moored
    /// until the boat leaves (so loading at the dock is not an arrival), from the mooring
    /// it was watched at, if any.
    func startLeg(in voyageID: UUID) {
        guard perform({ try change { try $0.startLeg(in: voyageID, at: Self.now) } }) != nil else { return }
        let mooring = auto?.state.voyageID == voyageID ? auto?.state.mooring : nil
        setAuto(VoyageAutoLegs.State(voyageID: voyageID, mooring: mooring))
        startUpdates()
    }

    /// Waits, moored, for the boat to leave, then starts a leg by itself.
    func watchForDeparture(in voyageID: UUID) {
        guard activeLeg == nil else { return }
        guard setAuto(VoyageAutoLegs.State(voyageID: voyageID)) else { return }
        startUpdates()
    }

    /// Stops waiting for a departure.
    func stopWatching() {
        guard activeLeg == nil, setAuto(nil) else { return }
        stopUpdates()
    }

    func resumeLeg() {
        guard !isCapturing else { return }
        if perform({ try change { try $0.resumeLeg(at: Self.now) } }) != nil { startUpdates() }
    }

    /// Location stopped while watching for a departure: starts it again.
    func resumeWatching() {
        guard !isCapturing, watchingVoyage != nil else { return }
        startUpdates()
    }

    func resumeAfterLaunch() {
        openLibrary()
        guard !isCapturing, activeLeg != nil || auto != nil else { return }
        #if DEBUG && MADEGOOD_VOYAGES
            let authorized = VoyageAutoDemo.isRequested || Self.isAuthorized
        #else
            let authorized = Self.isAuthorized
        #endif
        guard authorized else { return }
        if activeLeg == nil {
            startUpdates()
        } else if perform({ try change { try $0.resumeLeg(at: Self.now, acceptQueuedPositions: true) } }) != nil {
            startUpdates()
            #if MADEGOOD_VOYAGES
                RouteLibrary.shared.open()
                RouteNavigator.shared.restore(from: .shared)
            #endif
        }
    }

    private static var isAuthorized: Bool {
        [.authorizedAlways, .authorizedWhenInUse].contains(CLLocationManager().authorizationStatus)
    }

    /// Ends the leg by hand: its voyage's legs no longer start and end by themselves.
    func endLeg() {
        if perform({ try edit(intending: activeLegRecord) { try $0.endLeg(at: Self.now, stoppingAutoLegs: true) } }) != nil {
            auto = nil
            stopUpdates()
            #if MADEGOOD_VOYAGES
                // Following a route uses the leg's positions: it ends with the leg.
                RouteNavigator.shared.stop()
            #endif
        } else if store?.autoLegs == nil {
            // The leg didn't end, and its auto legs couldn't be restored: as after a
            // relaunch, the leg records on without them.
            auto = nil
        }
    }

    /// Saves and applies `state`. False (with `lastError`) when it couldn't be saved.
    @discardableResult
    private func setAuto(_ state: VoyageAutoLegs.State?) -> Bool {
        guard perform({ try change { try $0.setAutoLegs(state) } }) != nil else { return false }
        auto = state.map { VoyageAutoLegs($0) }
        return true
    }

    /// Whether a leg adds a log entry each hour by itself (on unless turned off).
    static let hourlyLogKey = "voyageHourlyLog"
    static var hourlyLog: Bool { UserDefaults.standard.object(forKey: hourlyLogKey) as? Bool ?? true }

    /// Saves a one-tap entry now: the event, with the active leg's position, course and
    /// speed when it is this voyage's, and the barometer. Nil (with `lastError`) when it
    /// couldn't be saved.
    func addQuickEntry(_ kind: VoyageLogKind, to voyageID: UUID) -> VoyageLogEntry? {
        guard let voyage = voyages.first(where: { $0.id == voyageID }) else { return nil }
        let now = Self.now
        var fixes: [VoyagePosition] = []
        if activeVoyage?.id == voyageID {
            fixes = recent
            // Before the first fix since a relaunch: the leg's last saved one, if recent.
            if fixes.isEmpty, let fix = lastFix, now - fix.timestamp < 600 { fixes = [fix] }
        }
        let entry = VoyageQuickLog.entry(kind, at: now, recent: fixes, log: voyage.log, barometer: barometer.latest)
        return addLogEntry(entry, to: voyageID) ? entry : nil
    }

    #if MADEGOOD_VOYAGES
        /// Saves a one-tap entry made on the watch (#126): nil when saved, or saved before
        /// (the watch may send one twice, and one deleted since stays deleted), otherwise why
        /// not, for the watch to show. One the watch `queued` that can't be saved now (the
        /// library unreadable, say) is kept and tried again (`watchInbox`), as the watch has
        /// let it go. A tap that reaches the phone more than two minutes late has no
        /// position, course or speed: the phone keeps only its last two minutes of fixes.
        @discardableResult
        func addEntry(fromWatch request: VoyageQuickEntry, queued: Bool = false) -> String? {
            retryWatchEntries()
            guard !watchInbox.hasSaved(request.id) else { return nil }
            let outcome = saveFromWatch(request)
            switch outcome {
            case .saved: watchInbox.saved(request.id)
            case .refused: watchInbox.drop(request.id)
            case .failed: if queued { watchInbox.hold(request) }
            }
            watchInbox.save(to: .standard)
            scheduleWatchRetry()
            switch outcome {
            case .saved: return nil
            case .refused(let why), .failed(let why): return why
            }
        }

        private enum WatchSave {
            case saved
            /// Never saved: another voyage, or a clock ahead.
            case refused(String)
            /// Not saved now; it may be later.
            case failed(String)
        }

        private func saveFromWatch(_ request: VoyageQuickEntry) -> WatchSave {
            openLibrary()
            guard store != nil else { return .failed(lastError ?? "Voyages aren’t available on iPhone.") }
            // The library may change between choosing the records to write and the write
            // (sync): then it is tried once more, after the reload the edit makes.
            for attempt in 1...2 {
                var fixes: [VoyagePosition] = []
                if activeVoyage?.id == request.voyageID {
                    fixes = recent
                    // Before the first fix since a relaunch: the leg's last saved one, if recent.
                    if fixes.isEmpty, let fix = lastFix, request.time - fix.timestamp < 600 { fixes = [fix] }
                }
                let reading = barometer.latest
                let now = Self.now
                let voyage = voyages.first { $0.id == request.voyageID }
                let records = request.records(in: voyage, fixes: fixes, barometer: reading, now: now)
                do {
                    _ = try edit(intending: records.map { SyncRecordID(.voyageLog, $0) }) {
                        try request.save(in: &$0, fixes: fixes, barometer: reading, now: now, records: records)
                    }
                    lastError = nil
                    return .saved
                } catch VoyageQuickEntry.Refusal.unknownVoyage {
                    return .refused("That voyage isn’t on iPhone.")
                } catch VoyageQuickEntry.Refusal.clockAhead {
                    return .refused("The watch’s clock is ahead of iPhone’s.")
                } catch VoyageQuickEntry.Refusal.changedMeanwhile where attempt == 1 {
                    continue
                } catch VoyageQuickEntry.Refusal.changedMeanwhile {
                    break
                } catch {
                    lastError = error.localizedDescription
                    return .failed(lastError ?? "Couldn’t save the entry.")
                }
            }
            return .failed("The voyage changed while saving. Try again.")
        }

        /// Logs the man-overboard marks made or taken while a leg records or the voyage waits
        /// for its next one (`VoyageManOverboardLog`), and moves a logged one's position with
        /// its pin.
        func logManOverboardMarks(_ manOverboard: ManOverboard = .shared) {
            guard let voyage = activeVoyage ?? watchingVoyage else { return }
            let changes = VoyageManOverboardLog.changes(
                for: manOverboard.marks, in: voyage, logged: Set(manOverboardLogged))
            for entry in changes.add where addLogEntry(entry, to: voyage.id) {
                manOverboardLogged = Array((manOverboardLogged + [entry.id]).suffix(Self.manOverboardLoggedKept))
            }
            for entry in changes.update { _ = updateLogEntry(entry, in: voyage.id) }
        }

        static let manOverboardLoggedKey = "voyageManOverboardLogged"
        static let manOverboardLoggedKept = 200

        /// The marks logged before, so one whose entry was deleted isn't logged again.
        private var manOverboardLogged: [UUID] {
            get {
                (UserDefaults.standard.stringArray(forKey: Self.manOverboardLoggedKey) ?? [])
                    .compactMap(UUID.init(uuidString:))
            }
            set { UserDefaults.standard.set(newValue.map(\.uuidString), forKey: Self.manOverboardLoggedKey) }
        }

        /// Entries from the watch: those saved, and queued ones still to save.
        @ObservationIgnored private var watchInbox = WatchEntryInbox.load(from: .standard)
        @ObservationIgnored private var retryingWatchEntries = false
        @ObservationIgnored private var watchEntriesRetriedAt: TimeInterval?
        /// After the library changes, queued entries are tried again at most this often, s.
        static let watchRetryEvery: TimeInterval = 60

        /// Tries again the queued entries from the watch that couldn't be saved, oldest
        /// first: when the library opens, before the next entry from the watch, and after the
        /// library changes (`afterChange`, at most every `watchRetryEvery`), as writes that
        /// work again may never reopen it.
        private func retryWatchEntries(afterChange: Bool = false) {
            guard !retryingWatchEntries, !watchInbox.pending.isEmpty else { return }
            let now = Self.now
            if afterChange, let last = watchEntriesRetriedAt, (0..<Self.watchRetryEvery).contains(now - last) { return }
            watchEntriesRetriedAt = now
            retryingWatchEntries = true
            for entry in watchInbox.pending { addEntry(fromWatch: entry, queued: true) }
            retryingWatchEntries = false
            scheduleWatchRetry()
        }

        @ObservationIgnored private var watchRetryTask: Task<Void, Never>?

        /// While queued entries wait, they are tried again every `watchRetryEvery`, whatever
        /// else happens: storage that works again may bring no other change.
        private func scheduleWatchRetry() {
            guard !watchInbox.pending.isEmpty, watchRetryTask == nil else { return }
            watchRetryTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(Self.watchRetryEvery))
                guard let self else { return }
                watchRetryTask = nil
                retryWatchEntries()
            }
        }
    #endif

    /// Saves a new log entry. True when saved; the error shows in `lastError` otherwise.
    func addLogEntry(_ entry: VoyageLogEntry, to voyageID: UUID) -> Bool {
        perform { try edit(intending: [SyncRecordID(.voyageLog, entry.id)]) { try $0.addLogEntry(entry, to: voyageID) } }
            != nil
    }

    func updateLogEntry(_ entry: VoyageLogEntry, in voyageID: UUID) -> Bool {
        perform { try edit(intending: [SyncRecordID(.voyageLog, entry.id)]) { try $0.updateLogEntry(entry, in: voyageID) } }
            != nil
    }

    func deleteLogEntry(_ entryID: UUID, in voyageID: UUID) -> Bool {
        perform { try edit(intending: [SyncRecordID(.voyageLog, entryID)]) { try $0.deleteLogEntry(entryID, in: voyageID) } }
            != nil
    }

    func track(for leg: VoyageLeg) throws -> [VoyageTrackPoint] {
        guard let store else { throw CocoaError(.fileReadUnknown) }
        return try store.track(for: leg)
    }

    private static var now: TimeInterval { Date.now.timeIntervalSince1970 }

    #if DEBUG
        /// UI tests (Debug, simulator only): the test's own voyage library, named by
        /// `MADEGOOD_TEST_VOYAGES`. The name is also written to a marker file in the
        /// backup-excluded test directory, so a relaunch of the app by the system within
        /// `testLibraryLifetime` (Core Location can relaunch it during a leg, without the
        /// test's environment) opens the same library. `-resetSettings` and expiry forget it.
        static func testLibraryRoot(now: Date = .now) -> URL? {
            #if targetEnvironment(simulator)
                forgetTestLibraryIfRequested()
                let fileManager = FileManager.default
                if let id = ProcessInfo.processInfo.environment["MADEGOOD_TEST_VOYAGES"]
                    .flatMap(UUID.init(uuidString:))
                {
                    rememberTestLibrary(id, at: now)
                    return testLibrary(id)
                }
                guard let text = try? String(contentsOf: testLibraryMarker, encoding: .utf8) else { return nil }
                let parts = text.split(separator: "\n")
                guard parts.count == 2, let id = UUID(uuidString: String(parts[0])),
                    let written = Double(parts[1]),
                    (0...testLibraryLifetime).contains(now.timeIntervalSince1970 - written)
                else {
                    try? fileManager.removeItem(at: testLibraryMarker)
                    return nil
                }
                return testLibrary(id)
            #else
                return nil
            #endif
        }

        /// Writes the marker naming the test library, in the backup-excluded test directory.
        static func rememberTestLibrary(_ id: UUID, at date: Date) {
            do {
                var directory = testLibrariesDirectory
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                var attributes = URLResourceValues()
                attributes.isExcludedFromBackup = true
                try directory.setResourceValues(attributes)
                let marker = "\(id.uuidString)\n\(date.timeIntervalSince1970)"
                try marker.write(to: testLibraryMarker, atomically: true, encoding: .utf8)
            } catch {
                print("VoyageRecorder: couldn't remember the test library: \(error)")
            }
        }

        /// How long a system relaunch still opens the last UI test's library.
        static let testLibraryLifetime: TimeInterval = 15 * 60

        /// Forgets the remembered test library when launched with `-resetSettings`. Runs on
        /// every launch path, including the off-water demo's.
        static func forgetTestLibraryIfRequested() {
            guard ProcessInfo.processInfo.arguments.contains("-resetSettings") else { return }
            try? FileManager.default.removeItem(at: testLibraryMarker)
            UserDefaults.standard.removeObject(forKey: hourlyLogKey)
        }

        /// Whether this launch is a UI test's, which shows the test-only controls.
        static var isUITestLaunch: Bool {
            #if targetEnvironment(simulator)
                ProcessInfo.processInfo.environment["MADEGOOD_TEST_VOYAGES"] != nil
            #else
                false
            #endif
        }

        /// UI tests: stops the location updates and sessions of the active leg without
        /// ending it, so the test can terminate the app without Core Location relaunching
        /// it in the background. The leg resumes on the next launch, like after any exit.
        func stopUpdatesForTest() {
            stopUpdates()
        }

        private static var testLibrariesDirectory: URL {
            URL.applicationSupportDirectory.appending(path: "TestVoyages", directoryHint: .isDirectory)
        }

        private static var testLibraryMarker: URL {
            testLibrariesDirectory.appending(path: "current-library", directoryHint: .notDirectory)
        }

        private static func testLibrary(_ id: UUID) -> URL {
            testLibrariesDirectory.appending(path: id.uuidString, directoryHint: .isDirectory)
        }
    #endif

    /// Runs a change that doesn't sync (a fix, a leg starting or resuming, auto legs) on
    /// the library, then shows it. Nil when the library isn't open.
    private func change<T>(_ body: (inout VoyageStore) throws -> T) throws -> T? {
        guard let repository else { return nil }
        defer { reload() }
        return try repository.update(body)
    }

    /// Runs an edit that syncs (a voyage made, a leg ended, a log entry added, changed or
    /// deleted) on the library, recording it for device sync (`VoyageRepository.edit`),
    /// then shows it. Nil when the library isn't open.
    private func edit<T>(intending: [SyncRecordID] = [], _ body: (inout VoyageStore) throws -> T) throws -> T? {
        guard let repository else { return nil }
        defer { reload() }
        return try repository.edit(intending: intending, body)
    }

    /// The active leg's record, which ending it makes.
    private var activeLegRecord: [SyncRecordID] {
        activeLeg.map { [SyncRecordID(.legJournal, $0.id)] } ?? []
    }

    private func perform<Result>(_ operation: () throws -> Result?) -> Result? {
        do {
            let result = try operation()
            lastError = nil
            return result
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    /// Starts the location sessions, then the location the current phase asks for.
    private func startUpdates() {
        defer { publishGlance() }
        stopUpdates(publishing: false)
        locationStatus = activeLeg == nil ? Self.watchingStatus : "Waiting for a precise location"
        stationaryBefore = false
        #if DEBUG && MADEGOOD_VOYAGES
            if VoyageAutoDemo.isRequested {
                demand = .navigation
                startDemo()
                updateBarometer()
                return
            }
        #endif
        serviceSession = CLServiceSession(authorization: .whenInUse)
        backgroundSession = CLBackgroundActivitySession()
        applyDemand()
        updateBarometer()
    }

    /// Switches location to what the current phase asks for: full GPS while a leg records
    /// or a departure is checked, low power while moored between legs.
    private func applyDemand() {
        let next = auto?.demand(legActive: activeLeg != nil) ?? .navigation
        #if DEBUG && MADEGOOD_VOYAGES
            // The demo's fixes come whatever the demand.
            if demoTask != nil {
                demand = next
                return
            }
        #endif
        guard next != demand else { return }
        updateTask?.cancel()
        updateTask = nil
        lowPower?.stop()
        lowPower = nil
        demand = next
        switch next {
        case .navigation: startNavigationUpdates()
        case .lowPower: startLowPowerUpdates()
        }
    }

    private func startNavigationUpdates() {
        updateTask = Task { [weak self] in
            do {
                for try await update in CLLocationUpdate.liveUpdates(.otherNavigation) {
                    guard !Task.isCancelled, let self else { return }
                    if !self.receive(update) { return }
                }
                if !Task.isCancelled {
                    self?.interrupt("Location updates stopped.")
                }
            } catch {
                if !Task.isCancelled {
                    self?.interrupt("Location updates failed.")
                }
            }
        }
    }

    private func startLowPowerUpdates() {
        let policy = VoyageSamplingPolicy.standard
        lowPower = LowPowerLocation(
            accuracy: policy.lowPowerAccuracy, distanceFilter: policy.lowPowerDistanceFilter,
            onLocation: { [weak self] location in
                guard let self, self.lowPower != nil else { return }
                _ = self.handle(Self.position(from: location), stationary: false)
            },
            onProblem: { [weak self] message in self?.interrupt(message) })
    }

    private func receive(_ update: CLLocationUpdate) -> Bool {
        if update.authorizationDeniedGlobally {
            interrupt("Location Services is off. Turn it on in Settings.")
            return false
        }
        if update.authorizationRestricted {
            interrupt("Location access is restricted on this iPhone. Check the device restrictions.")
            return false
        }
        if update.authorizationDenied {
            interrupt("Location access is denied for MadeGood. Allow it in Settings.")
            return false
        }
        if update.locationUnavailable || update.accuracyLimited || update.insufficientlyInUse {
            _ = try? change { $0.setStationaryPause(false) }
            if update.accuracyLimited {
                locationStatus = "Precise Location is off for MadeGood. Turn it on in Settings to save positions."
            } else if update.insufficientlyInUse {
                locationStatus = "Open MadeGood to continue receiving location updates."
            } else {
                locationStatus = "Location is temporarily unavailable."
            }
            return true
        }
        guard handle(update.location.flatMap(Self.position(from:)), stationary: update.stationary) else {
            return false
        }
        if update.stationary {
            stationaryBefore = true
            if activeLeg != nil {
                _ = try? change { $0.setStationaryPause(true) }
                if fixCount > 0 { locationStatus = "Stationary" }
            }
        }
        return true
    }

    /// Records a fix in the active leg, then feeds it to the departure and arrival
    /// detector and does what it says. False when capture stopped.
    private func handle(_ position: VoyagePosition?, stationary: Bool) -> Bool {
        if activeLeg != nil {
            do {
                if try change({ try $0.record(position, isStationary: stationary, receivedAt: Self.now) }) == true,
                    let position
                {
                    locationStatus = "Recording positions"
                    #if MADEGOOD_VOYAGES
                        RouteNavigator.shared.ingest(position)
                    #endif
                    keepForLog(position)
                }
            } catch {
                interrupt(Self.message(for: error))
                return false
            }
        }
        guard let position, var detector = auto else { return true }
        let (action, changed) = detector.ingest(
            position, stationaryBefore: stationaryBefore, legActive: activeLeg != nil)
        stationaryBefore = false
        auto = detector
        // An action that fails (a leg the index couldn't save) stays pending, and comes
        // again with the next fix; the state is saved once it is done.
        switch action {
        case .startLeg(let at, let positions):
            // Left the mooring: a leg from the fix that woke the detector, with the fixes
            // since then.
            guard perform({ try change { try $0.startLeg(in: detector.state.voyageID, at: at) } }) != nil else { return true }
            auto?.actionDone()
            do {
                for fix in positions where try change({ try $0.record(fix, receivedAt: Self.now) }) == true {
                    keepForLog(fix)
                }
                locationStatus = "Recording positions"
            } catch {
                interrupt(Self.message(for: error))
                return false
            }
        case .endLeg(let at):
            // Arrived: the leg ends where the boat stopped, and the next departure is
            // watched for from there.
            guard perform({ try edit(intending: activeLegRecord) { try $0.endLeg(arrivedAt: at) } }) != nil else { return true }
            auto?.actionDone()
            locationStatus = Self.watchingStatus
            #if MADEGOOD_VOYAGES
                RouteNavigator.shared.stop()
            #endif
        case nil:
            break
        }
        if changed || action != nil { perform { try change { try $0.setAutoLegs(detector.state) } } }
        applyDemand()
        updateBarometer()
        publishGlance()
        return true
    }

    /// Keeps a fix the leg accepted (`VoyageStore.record` returned true: usable, newer than
    /// the last, not before the leg's start or resume, not in the future) for log entries,
    /// and adds the hourly entry once it is due. Only such a fix can make it due.
    private func keepForLog(_ position: VoyagePosition) {
        guard let leg = activeLeg, let voyage = activeVoyage else { return }
        recent.removeAll { $0.timestamp < max(leg.startedAt, position.timestamp - 120) }
        if recent.last.map({ position.timestamp > $0.timestamp }) ?? true { recent.append(position) }
        guard Self.hourlyLog else { return }
        let lastHourly = voyage.log.last { $0.kind == .hourly }?.time
        let offset = TimeInterval(TimeZone.current.secondsFromGMT(for: Date(timeIntervalSince1970: position.timestamp)))
        guard
            VoyageQuickLog.hourlyDue(
                at: position.timestamp, legStartedAt: leg.startedAt, lastHourly: lastHourly, utcOffset: offset)
        else { return }
        let entry = VoyageQuickLog.entry(
            .hourly, at: position.timestamp, recent: recent, log: voyage.log, barometer: barometer.latest)
        _ = addLogEntry(entry, to: voyage.id)
    }

    /// The barometer runs while a leg records.
    private func updateBarometer() {
        if demand != nil, activeLeg != nil { barometer.start() } else { barometer.stop() }
    }

    private static func message(for error: any Error) -> String {
        if case VoyageStore.StoreError.clockBehind = error {
            return VoyageStore.StoreError.clockBehind.localizedDescription
        }
        return "Couldn’t save a position. \(error.localizedDescription)"
    }

    static func position(from location: CLLocation) -> VoyagePosition? {
        guard let line = LocationSource.line(for: location) else { return nil }
        return VoyagePosition(
            timestamp: line.ts, latitude: line.lat, longitude: line.lon,
            horizontalAccuracy: location.horizontalAccuracy, speed: line.spd, course: line.crs)
    }

    /// Location stopped: the leg keeps a capture gap, and watching waits for Resume.
    private func interrupt(_ message: String) {
        _ = try? change { $0.interruptCapture() }
        stopUpdates()
        let resume = activeLeg == nil ? "Resume watching to continue." : "Resume the leg to continue."
        lastError = "\(message) \(resume)"
        publishGlance()
    }

    /// Stops location; the watch hears of it unless `publishing` is false (capture restarts).
    private func stopUpdates(publishing: Bool = true) {
        defer { if publishing { publishGlance() } }
        updateTask?.cancel()
        updateTask = nil
        lowPower?.stop()
        lowPower = nil
        #if DEBUG && MADEGOOD_VOYAGES
            demoTask?.cancel()
            demoTask = nil
        #endif
        demand = nil
        barometer.stop()
        recent = []
        backgroundSession?.invalidate()
        backgroundSession = nil
        serviceSession?.invalidate()
        serviceSession = nil
    }

    #if DEBUG && MADEGOOD_VOYAGES
        /// UI tests (`-demoVoyageAuto`): a scripted departure and arrival instead of Core
        /// Location (`VoyageAutoDemo`).
        private func startDemo() {
            let fixes = VoyageAutoDemo.fixes(endingBefore: Self.now)
            demoTask = Task { [weak self] in
                for fix in fixes {
                    try? await Task.sleep(for: VoyageAutoDemo.interval)
                    guard !Task.isCancelled, let self else { return }
                    if !self.handle(fix, stationary: false) { return }
                }
            }
        }
    #endif
}

/// Low-power location while moored between legs (#216): coarse accuracy and a distance
/// filter, so the GPS can sleep while the boat lies still. Background updates continue
/// under the recorder's background activity session.
@MainActor
final class LowPowerLocation: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private let onLocation: (CLLocation) -> Void
    private let onProblem: (String) -> Void

    init(
        accuracy: Double, distanceFilter: Double, onLocation: @escaping (CLLocation) -> Void,
        onProblem: @escaping (String) -> Void
    ) {
        self.onLocation = onLocation
        self.onProblem = onProblem
        super.init()
        manager.desiredAccuracy = accuracy
        manager.distanceFilter = distanceFilter
        manager.activityType = .otherNavigation
        manager.pausesLocationUpdatesAutomatically = false
        manager.allowsBackgroundLocationUpdates = true
        manager.showsBackgroundLocationIndicator = true
        manager.delegate = self
        manager.startUpdatingLocation()
    }

    func stop() {
        manager.stopUpdatingLocation()
        manager.delegate = nil
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        MainActor.assumeIsolated {
            for location in locations { onLocation(location) }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: any Error) {
        let denied = (error as? CLError)?.code == .denied
        MainActor.assumeIsolated {
            // Other errors (no fix yet) pass: the next fix may come.
            if denied { onProblem("Location access is denied for MadeGood. Allow it in Settings.") }
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        MainActor.assumeIsolated {
            if status == .denied || status == .restricted {
                onProblem("Location access is denied for MadeGood. Allow it in Settings.")
            }
        }
    }
}

@MainActor
class VoyageLaunchDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        Self.restoreActiveLeg(isReplayDemo: DemoOffWater.storage != nil) {
            VoyageRecorder.shared.resumeAfterLaunch()
        }
        return true
    }

    /// iOS relaunches an app that crashed during a workout and asks it here to take the workout
    /// back. Launching has already tried (`SessionController.recoverSession`), as not every
    /// relaunch gets this.
    func application(
        _ application: UIApplication, configurationForConnecting session: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        if options.shouldHandleActiveWorkoutRecovery, DemoOffWater.storage == nil {
            SessionController.shared.recoverSession(requested: true)
        }
        return UISceneConfiguration(name: nil, sessionRole: session.role)
    }

    static func restoreActiveLeg(isReplayDemo: Bool, using restore: () -> Void) {
        #if MADEGOOD_VOYAGES
            guard !isReplayDemo else { return }
            // Recreate the location sessions promptly for an authorized, unfinished leg.
            // Core Location can deliver queued fixes after any kind of process launch.
            restore()
        #endif
    }
}
