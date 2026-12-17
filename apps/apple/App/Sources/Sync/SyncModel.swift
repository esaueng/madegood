import Foundation
import Network
import Observation
import SyncKit
import UIKit

/// Device sync as the iPhone's screens see it: the Settings section reads `snapshot` (iCloud)
/// and `nearby` and calls the actions; the library tells it about local changes. Demo
/// launches never sync: they get a stand-in that only changes what Settings shows
/// (`-demoSync <state>`, `-demoNearby <state>`, `-demoPairing <step>`).
@MainActor
@Observable
final class SyncModel {
    static let shared = SyncModel()

    /// Posted on the main queue when sync applied changes from another device to the library.
    static let didApplyChanges = Notification.Name("SyncModel.didApplyChanges")

    private(set) var snapshot: SyncSnapshot
    private(set) var nearby: NearbySnapshot
    @ObservationIgnored private let engine: SessionSync?
    @ObservationIgnored private let nearbyService: NearbyService?
    @ObservationIgnored private var registeredForPushes = false
    @ObservationIgnored private var nearbySequence = 0
    /// What the demo pairing screens show (`-demoPairing <step>`); nil outside demos.
    @ObservationIgnored let demoPairing: PairingDemo.Step?

    init(
        engine: SessionSync?, snapshot: SyncSnapshot = SyncSnapshot(), nearby: NearbySnapshot = NearbySnapshot(),
        demoPairing: PairingDemo.Step? = nil
    ) {
        self.engine = engine
        self.snapshot = snapshot
        self.nearby = nearby
        self.nearbyService = engine.map(NearbyService.init(sync:))
        self.demoPairing = demoPairing
    }

    private convenience init() {
        let arguments = ProcessInfo.processInfo.arguments
        if SyncDemo.isDemo(arguments: arguments) {
            self.init(
                engine: nil, snapshot: SyncDemo.snapshot(arguments: arguments) ?? SyncSnapshot(),
                nearby: NearbyDemo.snapshot(arguments: arguments) ?? NearbySnapshot(),
                demoPairing: PairingDemo.step(arguments: arguments))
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
                && !SyncDemo.isDemo(arguments: arguments)
                && ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
        #else
            true
        #endif
    }

    /// Starts syncing at launch if it is on.
    func start() {
        guard let engine else { return }
        let nearbyService = self.nearbyService
        Task {
            await engine.observe({ snapshot in
                Task { @MainActor in SyncModel.shared.receive(snapshot) }
            }, applied: { deleted in
                Task { @MainActor in
                    SessionLibrary.forgetDeleted(deleted)
                    NotificationCenter.default.post(name: SyncModel.didApplyChanges, object: nil)
                }
            })
            await nearbyService?.observe { snapshot in
                Task { @MainActor in SyncModel.shared.receiveNearby(snapshot) }
            }
            await engine.observeLocalChanges {
                Task { await nearbyService?.localChange() }
            }
            await engine.start()
        }
    }

    private func receiveNearby(_ new: NearbySnapshot) {
        nearbySequence += 1
        nearby = new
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
        let nearbyService = self.nearbyService
        Task {
            await engine.refresh()
            await nearbyService?.enteredForeground()
        }
    }

    /// The app went to the background: nearby sync stops until it comes back.
    func enteredBackground() {
        guard let nearbyService else { return }
        Task { await nearbyService.enteredBackground() }
    }

    /// The library changed: look for recordings sync hasn't seen.
    func libraryChanged() {
        guard let engine, snapshot.isEnabled || nearby.isEnabled else { return }
        let nearbyService = self.nearbyService
        Task {
            await engine.libraryChanged()
            if await engine.nearbyLibraryChanged() { await nearbyService?.localChange() }
        }
    }

    /// A change was recorded in the ledger (`SyncStateStore.recordLocalChange`).
    nonisolated static func recordedLocalChange() {
        Task { @MainActor in
            guard let engine = SyncModel.shared.engine else { return }
            let nearbyService = SyncModel.shared.nearbyService
            await engine.localChangesRecorded()
            await nearbyService?.localChange()
        }
    }

    // MARK: Nearby devices

    func setNearbyEnabled(_ on: Bool) {
        guard let nearbyService else { return demo { $0.setEnabled(on) } }
        nearby.isEnabled = on
        nearby.status = on ? .looking(lastSynced: nil) : .off
        Task { await nearbyService.setEnabled(on) }
    }

    /// Starts a pairing invitation with the key nearby sync uses: the QR code's text and
    /// the inviter, which reports how it ended. Nil when there is no key to share yet.
    func startInvitation() async throws -> (payload: String, inviter: PairingInviter)? {
        guard let nearbyService, let key = await nearbyService.currentKey else { return nil }
        let invitation = try PairingInvitation(service: NearbyPairing.randomServiceName())
        let inviter = PairingInviter(key: key, invitation: invitation)
        try await inviter.start()
        return (invitation.qrPayload, inviter)
    }

    /// Joins with a scanned invitation: gets the key from the inviting device and says what
    /// adopting it would change. The key stays in memory only: nothing stores or syncs with
    /// it until the person confirms the fingerprints (`adoptPairedKey`), so a rejected,
    /// cancelled or abandoned pairing leaves nothing behind. `endpoint`: the inviting device
    /// (tests); by default, the invitation's Bonjour service.
    func join(
        _ invitation: PairingInvitation, endpoint: NWEndpoint? = nil
    ) async throws -> (key: SyncKey, impact: SessionSync.PairingImpact) {
        guard let engine else { throw NearbyPairing.JoinError.unreachable }
        let key = try await PairingJoiner.join(invitation, endpoint: endpoint)
        return (key, await engine.pairingImpact(of: key))
    }

    /// The person confirmed the fingerprints match: store the key in the keychain (iCloud
    /// Keychain, as iCloud sync's key) and sync nearby with it.
    func adoptPairedKey(_ key: SyncKey) async throws {
        guard let engine else { return demo { $0.setEnabled(true) } }
        try engine.keyStore.save(key)
        nearby.isEnabled = true
        await engine.adoptPairedKey(key)
    }

    private func demo(_ change: (inout SyncSnapshot) -> Void) {
        change(&snapshot)
    }

    private func demo(_ change: (inout NearbySnapshot) -> Void) {
        change(&nearby)
    }
}

extension NearbySnapshot {
    /// What the demo stand-in does when the person turns nearby sync on: it looks at once.
    fileprivate mutating func setEnabled(_ on: Bool) {
        isEnabled = on
        status = on ? .looking(lastSynced: nil) : .off
        fingerprint = on ? SyncDemo.fingerprint : nil
        canInvite = on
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

    /// Whether a launch shows any demo sync state (always false in Release).
    static func isDemo(arguments: [String]) -> Bool {
        snapshot(arguments: arguments) != nil || NearbyDemo.snapshot(arguments: arguments) != nil
            || PairingDemo.step(arguments: arguments) != nil
    }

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

/// `-demoNearby <state>` in a Debug build: Settings shows nearby sync in that state without
/// a network (UI tests and design review). States: `off` (the default), `looking`, `synced`
/// (looking, last synced two minutes ago), `connected` (two devices), `waitingForKey` and
/// `localNetworkDenied`.
enum NearbyDemo {
    static let launchArgument = "-demoNearby"

    /// The demo state a launch with these arguments shows; always nil in Release.
    static func snapshot(arguments: [String]) -> NearbySnapshot? {
        #if DEBUG
            guard let index = arguments.firstIndex(of: launchArgument) else { return nil }
            let value = arguments.indices.contains(index + 1) ? arguments[index + 1] : "off"
            var snapshot = NearbySnapshot()
            snapshot.isEnabled = value != "off"
            let synced = DemoClock.now.addingTimeInterval(-120)
            switch value {
            case "looking": snapshot.status = .looking(lastSynced: nil)
            case "synced": snapshot.status = .looking(lastSynced: synced)
            case "connected": snapshot.status = .connected(devices: 2, lastSynced: synced)
            case "waitingForKey": snapshot.status = .waitingForKey
            case "localNetworkDenied": snapshot.status = .problem(.localNetworkDenied)
            default: snapshot.status = .off
            }
            switch snapshot.status {
            case .looking, .connected, .problem:
                snapshot.fingerprint = SyncDemo.fingerprint
                snapshot.canInvite = true
            default:
                break
            }
            return snapshot
        #else
            return nil
        #endif
    }
}

/// `-demoPairing <step>` in a Debug build: the pairing screens go straight to a step, with a
/// fixed code and fingerprint and no network or camera. Steps: `code` (the QR code, waiting),
/// `codeSent` (the key went: check the numbers), `codeExpired`, `scan` (the camera),
/// `scanMatch` (check the numbers before using the key), `scanReplaces` (the same, on an
/// iPhone that uses another key and iCloud sync with it) and `scanFailed`.
enum PairingDemo {
    static let launchArgument = "-demoPairing"

    enum Step: String, Sendable {
        case code, codeSent, codeExpired, scan, scanMatch, scanReplaces, scanFailed
    }

    /// A fixed invitation for the demo QR code: its secret is public, so it pairs nothing.
    static let invitation = try? PairingInvitation(qrPayload: "madegood-pair:1:"
        + Data(repeating: 0x2a, count: 32).base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        + ":" + Data("pair-demo".utf8).base64EncodedString().replacingOccurrences(of: "=", with: ""))

    /// The step a launch with these arguments shows; always nil in Release.
    static func step(arguments: [String]) -> Step? {
        #if DEBUG
            guard let index = arguments.firstIndex(of: launchArgument) else { return nil }
            let value = arguments.indices.contains(index + 1) ? arguments[index + 1] : ""
            return Step(rawValue: value) ?? .code
        #else
            return nil
        #endif
    }
}
