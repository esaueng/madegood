import SwiftUI

/// Settings → Sync: iCloud sync on or off, its status, the key's fingerprint, and removing
/// the synced data from iCloud; nearby devices on or off, their status, and pairing a device
/// with a QR code. Before iCloud sync turns on the first time, a sheet explains what
/// end-to-end encryption means if every device and the iCloud Keychain are lost.
struct SyncSettingsSection: View {
    let model: SyncModel
    @State private var showingWarning = false
    @State private var inviting = false
    @State private var joining = false
    @State private var confirmingRemove = false
    @State private var removing = false
    @State private var removeFailed = false

    private var snapshot: SyncSnapshot { model.snapshot }
    private var nearby: NearbySnapshot { model.nearby }

    var body: some View {
        Section {
            Toggle(isOn: Binding(get: { snapshot.isEnabled }, set: setEnabled)) {
                Label("iCloud Sync", systemImage: "icloud")
            }
            .accessibilityIdentifier("settings.sync.icloud")

            if snapshot.isEnabled {
                LabeledContent {
                    Text(SyncText.status(snapshot.status, now: DemoClock.now))
                        .multilineTextAlignment(.trailing)
                } label: {
                    Label("Status", systemImage: SyncText.symbol(snapshot.status))
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("settings.sync.status")

                if let explanation = SyncText.explanation(snapshot.status) {
                    Text(explanation)
                        .font(.footnote)
                        .foregroundStyle(Theme.caption)
                        .accessibilityIdentifier("settings.sync.explanation")
                }
                if snapshot.status == .keyChanged {
                    Button("Use the New Key", systemImage: "key") { model.acceptKeyChange() }
                        .accessibilityIdentifier("settings.sync.useNewKey")
                }
                if let fingerprint = snapshot.fingerprint {
                    VStack(alignment: .leading, spacing: 4) {
                        Label("Sync Key", systemImage: "key.horizontal")
                        Text(fingerprint)
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(Theme.caption)
                            .textSelection(.enabled)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityHint("Your other devices show the same digits when they use the same key.")
                    .accessibilityIdentifier("settings.sync.fingerprint")
                }
            }
            if let notice = snapshot.notice {
                Text(SyncText.notice(notice))
                    .font(.footnote)
                    .foregroundStyle(Theme.caption)
                    .accessibilityIdentifier("settings.sync.notice")
            }
            nearbyRows
            if snapshot.canRemoveFromICloud {
                Button(role: .destructive) {
                    confirmingRemove = true
                } label: {
                    if removing {
                        HStack {
                            Label("Removing from iCloud…", systemImage: "icloud.slash")
                            Spacer()
                            ProgressView()
                        }
                    } else {
                        Label("Remove from iCloud", systemImage: "icloud.slash")
                    }
                }
                .disabled(removing)
                .accessibilityIdentifier("settings.sync.remove")
                if removeFailed {
                    Text("Couldn’t remove your data from iCloud. Check your connection, then try again.")
                        .font(.footnote)
                        .foregroundStyle(Theme.caption)
                        .accessibilityIdentifier("settings.sync.removeFailed")
                }
            }
        } header: {
            Text("Sync")
        } footer: {
            Text("Sessions sync between your iPhones through your own iCloud account, or directly with your iPhones on the same Wi-Fi. They’re encrypted on this iPhone first, so only your devices can read them.")
                .foregroundStyle(Theme.caption)
                .accessibilityIdentifier("settings.sync.footer")
        }
        .sheet(isPresented: $showingWarning) {
            SyncWarningSheet {
                showingWarning = false
                model.turnOn()
            } cancel: {
                showingWarning = false
            }
        }
        .confirmationDialog("Remove from iCloud?", isPresented: $confirmingRemove, titleVisibility: .visible) {
            Button("Remove from iCloud", role: .destructive) { remove() }
                .accessibilityIdentifier("settings.sync.confirmRemove")
        } message: {
            Text("Deletes the encrypted copy of your sessions in iCloud and turns off iCloud sync on this iPhone. Recordings on your devices stay. Your other iPhones stop syncing through iCloud until you turn it on again.")
        }
    }

    @ViewBuilder private var nearbyRows: some View {
        Toggle(isOn: Binding(get: { nearby.isEnabled }, set: { model.setNearbyEnabled($0) })) {
            Label("Nearby Devices", systemImage: "antenna.radiowaves.left.and.right")
        }
        .accessibilityIdentifier("settings.sync.nearby")
        if nearby.isEnabled {
            LabeledContent {
                Text(NearbyText.status(nearby.status, now: DemoClock.now))
                    .multilineTextAlignment(.trailing)
            } label: {
                Label("Nearby", systemImage: NearbyText.symbol(nearby.status))
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("settings.sync.nearbyStatus")
            if let explanation = NearbyText.explanation(nearby.status) {
                Text(explanation)
                    .font(.footnote)
                    .foregroundStyle(Theme.caption)
                    .accessibilityIdentifier("settings.sync.nearbyExplanation")
            }
            // The key's digits once, unless iCloud sync shows another key's.
            if let fingerprint = nearby.fingerprint, fingerprint != snapshot.fingerprint {
                VStack(alignment: .leading, spacing: 4) {
                    Label(snapshot.fingerprint == nil ? "Sync Key" : "Nearby Sync Key", systemImage: "key.horizontal")
                    Text(fingerprint)
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(Theme.caption)
                        .textSelection(.enabled)
                }
                .accessibilityElement(children: .combine)
                .accessibilityHint("Your other devices show the same digits when they use the same key.")
                .accessibilityIdentifier("settings.sync.nearbyFingerprint")
            }
            if nearby.canInvite {
                Button("Pair a Nearby Device", systemImage: "qrcode") { inviting = true }
                    .accessibilityIdentifier("settings.sync.pair")
                    // On the row that opens it: a `Form` hands a section's modifiers to its
                    // rows, and a sheet on a row scrolled out of view never presents.
                    .sheet(isPresented: $inviting) {
                        PairInviteSheet(model: PairInviteModel(sync: model)) { inviting = false }
                    }
            }
        }
        Button("Join with a QR Code", systemImage: "qrcode.viewfinder") { joining = true }
            .accessibilityIdentifier("settings.sync.join")
            .sheet(isPresented: $joining) {
                PairJoinSheet(model: PairJoinModel(sync: model)) { joining = false }
            }
    }

    private func setEnabled(_ on: Bool) {
        if on {
            if snapshot.acknowledgedWarning {
                model.turnOn()
            } else {
                showingWarning = true
            }
        } else {
            model.turnOff()
        }
    }

    private func remove() {
        removing = true
        removeFailed = false
        Task {
            removeFailed = !(await model.removeFromICloud())
            removing = false
        }
    }
}

/// What turning sync on means for recovery, shown once before it first turns on.
struct SyncWarningSheet: View {
    let confirm: () -> Void
    let cancel: () -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Image(systemName: "lock.icloud")
                        .font(.system(size: 44))
                        .foregroundStyle(Theme.weatherAction)
                        .frame(maxWidth: .infinity)
                        .accessibilityHidden(true)
                    Text("Before You Turn On iCloud Sync")
                        .font(.title2.bold())
                        .frame(maxWidth: .infinity)
                        .multilineTextAlignment(.center)
                        .accessibilityAddTraits(.isHeader)
                    point(
                        "lock.shield",
                        "Your sessions are end-to-end encrypted on this iPhone before they go to iCloud, with a key kept in your iCloud Keychain. Apple and MadeGood can’t read them.")
                    point(
                        "exclamationmark.triangle",
                        "If you lose every device and your iCloud Keychain, nobody can recover the copy in iCloud, including MadeGood. The recordings on your devices aren’t affected.")
                    point(
                        "square.and.arrow.up.on.square",
                        "Export All Recordings, under Your Data, stays available as a backup.")
                }
                .padding(24)
            }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 8) {
                    Button(action: confirm) {
                        Text("Turn On iCloud Sync").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .accessibilityIdentifier("settings.sync.confirm")
                    Button("Not Now", action: cancel)
                        .controlSize(.large)
                        .accessibilityIdentifier("settings.sync.cancel")
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 8)
                .background(Theme.canvas)
            }
            .background(Theme.canvas)
        }
        .accessibilityIdentifier("settings.sync.warning")
    }

    private func point(_ symbol: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: symbol)
                .font(.title3)
                .foregroundStyle(Theme.weatherAction)
                .frame(width: 28)
                .accessibilityHidden(true)
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// The words Settings uses for sync.
enum SyncText {
    static func status(_ status: SyncStatus, now: Date) -> String {
        switch status {
        case .off: "Off"
        case .settingUp: "Setting up…"
        case .upToDate(let date?):
            Calendar.current.isDate(date, inSameDayAs: now)
                ? "Up to date · synced \(date.formatted(date: .omitted, time: .shortened))"
                : "Up to date · synced \(date.formatted(date: .abbreviated, time: .omitted))"
        case .upToDate(nil): "Up to date"
        case .syncing(let remaining):
            switch remaining {
            case 0: "Syncing…"
            case 1: "Syncing 1 change…"
            default: "Syncing \(remaining) changes…"
            }
        case .waitingForKey: "Waiting for your sync key from iCloud Keychain"
        case .keyChanged: "Sync key changed"
        case .problem(.noAccount): "Sign in to iCloud to sync"
        case .problem(.network): "Can’t reach iCloud. Retrying."
        case .problem(.quotaExceeded): "iCloud storage is full"
        case .problem(.invalidCheck): "The data in iCloud doesn’t match your key"
        case .problem(.other): "Couldn’t sync. Retrying."
        }
    }

    static func symbol(_ status: SyncStatus) -> String {
        switch status {
        case .off: "icloud.slash"
        case .settingUp, .syncing: "arrow.triangle.2.circlepath.icloud"
        case .upToDate: "checkmark.icloud"
        case .waitingForKey, .keyChanged: "key.icloud"
        case .problem: "exclamationmark.icloud"
        }
    }

    /// A line under the status where it needs one.
    static func explanation(_ status: SyncStatus) -> String? {
        switch status {
        case .waitingForKey:
            "Another iPhone turned on sync first. This iPhone syncs once your iCloud Keychain brings it the key, usually within a few minutes. Check that iCloud Keychain is on."
        case .keyChanged:
            "Your data in iCloud now uses a different sync key, so nothing syncs from this iPhone. Use the new key only if you removed your data from iCloud on another device and started over."
        case .problem(.invalidCheck):
            "Nothing syncs from this iPhone until it does. Remove the data from iCloud and turn sync on again to start over."
        case .problem(.quotaExceeded):
            "Free up iCloud storage or upgrade it. Sync picks up where it stopped."
        case .problem(.noAccount):
            "Sign in to iCloud in the Settings app, with iCloud Drive on."
        default:
            nil
        }
    }

    static func notice(_ notice: SyncNotice) -> String {
        switch notice {
        case .removedFromICloud:
            "Your synced data was removed from iCloud, so iCloud sync turned off on this iPhone. Your recordings here are untouched."
        case .accountChanged:
            "Your iCloud account changed, so iCloud sync turned off on this iPhone. Your recordings here are untouched."
        }
    }
}

/// The words Settings uses for nearby sync.
enum NearbyText {
    static func status(_ status: NearbyStatus, now: Date) -> String {
        switch status {
        case .off: "Off"
        case .waitingForKey: "Waiting for your sync key"
        case .looking(nil): "Looking for your devices…"
        case .looking(let date?): "Looking for your devices · synced \(synced(date, now: now))"
        case .connected(let devices, _):
            devices == 1 ? "Connected to 1 device" : "Connected to \(devices) devices"
        case .problem(.localNetworkDenied): "Needs Local Network access"
        case .problem(.failed): "Couldn’t look for devices. Retrying."
        }
    }

    private static func synced(_ date: Date, now: Date) -> String {
        Calendar.current.isDate(date, inSameDayAs: now)
            ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(date: .abbreviated, time: .omitted)
    }

    static func symbol(_ status: NearbyStatus) -> String {
        switch status {
        case .off: "antenna.radiowaves.left.and.right.slash"
        case .waitingForKey: "key"
        case .looking, .connected: "antenna.radiowaves.left.and.right"
        case .problem: "exclamationmark.triangle"
        }
    }

    /// A line under the status where it needs one.
    static func explanation(_ status: NearbyStatus) -> String? {
        switch status {
        case .looking:
            "Open MadeGood on your other iPhones on the same Wi-Fi, with Nearby Devices on. They need your sync key: from iCloud Keychain, or with Join with a QR Code."
        case .waitingForKey:
            "iCloud sync is still setting up your sync key, or this iPhone’s key isn’t in its keychain any more. Join with a QR Code brings it from another iPhone."
        case .problem(.localNetworkDenied):
            "Turn on Local Network for MadeGood in the Settings app, under Privacy & Security."
        default:
            nil
        }
    }
}
