import Foundation
import Observation
import SyncKit
import UIKit

/// Device sync as the iPhone's screens see it: the Settings section reads `snapshot` and
/// calls the actions; the library tells it about local changes. Demo launches never sync:
/// they get a stand-in that only changes what Settings shows (`-demoSync <state>`).
@MainActor
@Observable
final class SyncModel {
    static let shared = SyncModel()

    /// Posted on the main queue when sync applied changes from another device to the library.
    static let didApplyChanges = Notification.Name("SyncModel.didApplyChanges")

    private(set) var snapshot: SyncSnapshot
    @ObservationIgnored private let engine: SessionSync?
    @ObservationIgnored private var registeredForPushes = false

    init(engine: SessionSync?, snapshot: SyncSnapshot = SyncSnapshot()) {
        self.engine = engine
        self.snapshot = snapshot
    }

    private convenience init() {
        let arguments = ProcessInfo.processInfo.arguments
        if let demo = SyncDemo.snapshot(arguments: arguments) {
            self.init(engine: nil, snapshot: demo)
        } else if Self.syncs(arguments: arguments) {
            self.init(
                engine: SessionSync(
                    store: .app, storage: .app, keyStore: KeychainSyncKeyStore(), transport: CloudKitTransport.app,
                    isRecording: { RecordingTransfer.shared.isRecording($0) }))
        } else {
            self.init(engine: nil)
        }
    }

    /// Whether a launch with these arguments may sync: never a demo or test launch, whose
    /// libraries are synthetic (always true in Release).
    nonisolated static func syncs(arguments: [String]) -> Bool {
        #if DEBUG
            !DemoFeed.isEnabled(arguments: arguments) && !arguments.contains("-demoHistory")
                && !arguments.contains("-demoMoments") && !arguments.contains("-demoOffWater")
                && SyncDemo.snapshot(arguments: arguments) == nil
                && ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
        #else
            true
        #endif
    }

    /// Starts syncing at launch if it is on.
    func start() {
        guard let engine else { return }
        Task {
            await engine.observe({ snapshot in
                Task { @MainActor in SyncModel.shared.receive(snapshot) }
            }, applied: { deleted in
                Task { @MainActor in
                    SessionLibrary.forgetDeleted(deleted)
                    NotificationCenter.default.post(name: SyncModel.didApplyChanges, object: nil)
                }
            })
            await engine.start()
        }
    }

    private func receive(_ new: SyncSnapshot) {
        guard new.sequence >= snapshot.sequence else { return }
        snapshot = new
        // CloudKit's silent pushes tell the sync engine a change is waiting.
        if new.isEnabled, !registeredForPushes {
            registeredForPushes = true
            UIApplication.shared.registerForRemoteNotifications()
        }
    }

    func turnOn() {
        guard let engine else { return demo { $0.turnOn() } }
        snapshot.isEnabled = true
        snapshot.acknowledgedWarning = true
        snapshot.status = .settingUp
        snapshot.notice = nil
        Task { await engine.turnOn() }
    }

    func turnOff() {
        guard let engine else { return demo { $0.turnOff() } }
        snapshot.isEnabled = false
        snapshot.status = .off
        Task { await engine.turnOff() }
    }

    /// Deletes the zone; false when it couldn't (Settings says so).
    func removeFromICloud() async -> Bool {
        guard let engine else {
            demo { $0.turnOff() }
            snapshot.canRemoveFromICloud = false
            return true
        }
        do {
            try await engine.removeFromICloud()
            return true
        } catch {
            return false
        }
    }

    func acceptKeyChange() {
        guard let engine else { return demo { $0.turnOn() } }
        snapshot.status = .settingUp
        Task { await engine.acceptKeyChange() }
    }

    /// The app came to the foreground.
    func refresh() {
        guard let engine else { return }
        Task { await engine.refresh() }
    }

    /// The library changed: look for recordings sync hasn't seen.
    func libraryChanged() {
        guard let engine, snapshot.isEnabled else { return }
        Task { await engine.libraryChanged() }
    }

    /// A change was recorded in the ledger (`SyncStateStore.recordLocalChange`).
    nonisolated static func recordedLocalChange() {
        Task { @MainActor in
            guard let engine = SyncModel.shared.engine else { return }
            await engine.localChangesRecorded()
        }
    }

    private func demo(_ change: (inout SyncSnapshot) -> Void) {
        change(&snapshot)
    }
}

extension SyncSnapshot {
    /// What the demo stand-in does when the person turns sync on: it is up to date at once.
    fileprivate mutating func turnOn() {
        isEnabled = true
        acknowledgedWarning = true
        notice = nil
        status = .upToDate(lastSynced: DemoClock.now)
        fingerprint = SyncDemo.fingerprint
        canRemoveFromICloud = true
    }

    fileprivate mutating func turnOff() {
        isEnabled = false
        status = .off
        fingerprint = nil
    }
}

/// `-demoSync <state>` in a Debug build: Settings shows the sync section in that state
/// without iCloud (UI tests and design review). States: `off` (the default), `settingUp`,
/// `upToDate`, `syncing`, `waitingForKey`, `keyChanged`, `quotaExceeded`, `noAccount` and
/// `removed` (turned off because the data was removed from iCloud on another device).
enum SyncDemo {
    static let launchArgument = "-demoSync"

    /// A fixed key's fingerprint, so screenshots show the same digits every run.
    static let fingerprint = (try? SyncKey(rawRepresentation: Data(repeating: 0x2a, count: 32)))?
        .fingerprint.description

    /// The demo state a launch with these arguments shows; always nil in Release.
    static func snapshot(arguments: [String]) -> SyncSnapshot? {
        #if DEBUG
            guard let index = arguments.firstIndex(of: launchArgument) else { return nil }
            let value = arguments.indices.contains(index + 1) ? arguments[index + 1] : "off"
            var snapshot = SyncSnapshot()
            snapshot.isEnabled = value != "off" && value != "removed"
            snapshot.acknowledgedWarning = value != "off"
            snapshot.canRemoveFromICloud = snapshot.isEnabled
            let synced = DemoClock.now.addingTimeInterval(-120)
            switch value {
            case "settingUp": snapshot.status = .settingUp
            case "upToDate": snapshot.status = .upToDate(lastSynced: synced)
            case "syncing": snapshot.status = .syncing(remaining: 3)
            case "waitingForKey": snapshot.status = .waitingForKey
            case "keyChanged": snapshot.status = .keyChanged
            case "quotaExceeded": snapshot.status = .problem(.quotaExceeded)
            case "noAccount": snapshot.status = .problem(.noAccount)
            case "removed": snapshot.notice = .removedFromICloud
            default: snapshot.status = .off
            }
            if case .upToDate = snapshot.status { snapshot.fingerprint = fingerprint }
            if case .syncing = snapshot.status { snapshot.fingerprint = fingerprint }
            return snapshot
        #else
            return nil
        #endif
    }
}
