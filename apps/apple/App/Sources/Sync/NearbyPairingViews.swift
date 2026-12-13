import CoreImage.CIFilterBuiltins
import SwiftUI
import SyncKit
import VisionKit

// MARK: Inviting

/// Settings → Sync → Pair a Nearby Device: a QR code for another device to scan, then the
/// key's fingerprint to compare once the key went to it.
@MainActor
@Observable
final class PairInviteModel {
    enum Step: Equatable {
        case starting
        case showing(payload: String, expires: Date)
        /// The key went to the device that scanned the code.
        case sent(fingerprint: String)
        case expired
        case failed
    }

    private(set) var step = Step.starting
    @ObservationIgnored private let sync: SyncModel
    @ObservationIgnored private var inviter: PairingInviter?

    init(sync: SyncModel) {
        self.sync = sync
    }

    func start() async {
        if let demo = sync.demoPairing { return showDemo(demo) }
        step = .starting
        do {
            guard let (payload, inviter) = try await sync.startInvitation() else {
                step = .failed
                return
            }
            self.inviter = inviter
            step = .showing(payload: payload, expires: DemoClock.now.addingTimeInterval(PairingInvitation.lifetime))
            switch await inviter.result() {
            case .sent: step = .sent(fingerprint: inviter.fingerprint)
            case .expired: if case .showing = step { step = .expired }
            case .failed: step = .failed
            }
        } catch {
            step = .failed
        }
    }

    func cancel() {
        let inviter = self.inviter
        self.inviter = nil
        Task { await inviter?.cancel() }
    }

    private func showDemo(_ demo: PairingDemo.Step) {
        let payload = PairingDemo.invitation?.qrPayload ?? ""
        switch demo {
        case .codeSent: step = .sent(fingerprint: SyncDemo.fingerprint ?? "")
        case .codeExpired: step = .expired
        default: step = .showing(payload: payload, expires: DemoClock.now.addingTimeInterval(PairingInvitation.lifetime))
        }
    }
}

struct PairInviteSheet: View {
    @State var model: PairInviteModel
    let done: () -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    switch model.step {
                    case .starting:
                        ProgressView()
                            .padding(.top, 80)
                    case .showing(let payload, let expires):
                        Text("On your other iPhone, open MadeGood, go to Settings → Sync and tap Join with a QR Code. Then scan this code.")
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                        QRCodeView(payload: payload)
                            .frame(width: 240, height: 240)
                            .accessibilityLabel("Pairing code")
                            .accessibilityIdentifier("settings.sync.pairCode")
                        ExpiryText(expires: expires)
                        Text("Keep both iPhones on the same Wi-Fi. The code works once, for 2 minutes, and doesn’t contain your sync key.")
                            .font(.footnote)
                            .foregroundStyle(Theme.caption)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    case .sent(let fingerprint):
                        PairingFingerprint(
                            title: "Check the Numbers",
                            message: "Your other iPhone shows these numbers too. If they match, tap They Match there.",
                            fingerprint: fingerprint)
                    case .expired:
                        PairingMessage(symbol: "clock.badge.xmark", title: "The Code Expired", message: "Show a new code to pair your other iPhone.")
                        Button("Show a New Code") { Task { await model.start() } }
                            .buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("settings.sync.pairAgain")
                    case .failed:
                        PairingMessage(
                            symbol: "exclamationmark.triangle", title: "Couldn’t Show a Code",
                            message: "Check that MadeGood can use the local network (Settings → Privacy & Security → Local Network), then try again.")
                        Button("Try Again") { Task { await model.start() } }
                            .buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("settings.sync.pairAgain")
                    }
                }
                .padding(24)
                .frame(maxWidth: .infinity)
            }
            .background(Theme.canvas)
            .navigationTitle("Pair a Nearby Device")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        model.cancel()
                        done()
                    }
                    .accessibilityIdentifier("settings.sync.pairDone")
                }
            }
        }
        .task { await model.start() }
        .accessibilityIdentifier("settings.sync.pairSheet")
    }
}

/// "Expires in 1:52", counting down.
private struct ExpiryText: View {
    let expires: Date

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            // Demo time when a demo launch pins the clock, as `expires` is.
            let left = max(0, Int(expires.timeIntervalSince(DemoClock.date(context.date)).rounded(.up)))
            Text(left > 0 ? "Expires in \(left / 60):\(String(format: "%02d", left % 60))" : "Expired")
                .font(.callout.monospacedDigit())
                .foregroundStyle(Theme.caption)
        }
        .accessibilityIdentifier("settings.sync.pairExpiry")
    }
}

/// A QR code of `payload`, drawn sharp at any size.
struct QRCodeView: View {
    let payload: String

    var body: some View {
        if let image = Self.image(payload) {
            Image(uiImage: image)
                .interpolation(.none)
                .resizable()
                .scaledToFit()
                .padding(12)
                .background(.white, in: RoundedRectangle(cornerRadius: 12))
        } else {
            Image(systemName: "qrcode").font(.system(size: 120))
        }
    }

    static func image(_ payload: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(payload.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage,
            let cgImage = CIContext().createCGImage(output, from: output.extent)
        else { return nil }
        return UIImage(cgImage: cgImage)
    }
}

// MARK: Joining

/// Settings → Sync → Join with a QR Code: scan another device's pairing code, get the key,
/// compare the fingerprints, and only then sync with it.
@MainActor
@Observable
final class PairJoinModel {
    enum Step: Equatable {
        case scanning
        case connecting
        case confirm(fingerprint: String, impact: SessionSync.PairingImpact)
        case failed
        case done
    }

    private(set) var step = Step.scanning
    @ObservationIgnored private let sync: SyncModel
    @ObservationIgnored private var key: SyncKey?
    @ObservationIgnored private var scanned = false

    init(sync: SyncModel) {
        self.sync = sync
        switch sync.demoPairing {
        case .scanMatch: step = .confirm(fingerprint: SyncDemo.fingerprint ?? "", impact: .init())
        case .scanReplaces:
            step = .confirm(fingerprint: SyncDemo.fingerprint ?? "", impact: .init(replacesKey: true, turnsOffICloud: true))
        case .scanFailed: step = .failed
        default: break
        }
    }

    /// A QR code was read. Anything but a pairing code is ignored.
    func scanned(_ text: String) {
        guard !scanned, let invitation = try? PairingInvitation(qrPayload: text) else { return }
        scanned = true
        step = .connecting
        Task {
            do {
                let (key, impact) = try await sync.join(invitation)
                self.key = key
                step = .confirm(fingerprint: key.fingerprint.description, impact: impact)
            } catch {
                step = .failed
            }
        }
    }

    func scanAgain() {
        scanned = false
        key = nil
        step = .scanning
    }

    /// The fingerprints match: sync with the key.
    func confirm() {
        let key = self.key
        self.key = nil
        step = .done
        Task {
            do {
                if let key {
                    try await sync.adoptPairedKey(key)
                } else if sync.demoPairing != nil {
                    try await sync.adoptPairedKey(SyncKey.generate())
                }
            } catch {
                step = .failed
            }
        }
    }
}

struct PairJoinSheet: View {
    @State var model: PairJoinModel
    let done: () -> Void

    var body: some View {
        NavigationStack {
            Group {
                switch model.step {
                case .scanning:
                    VStack(spacing: 16) {
                        Text("Scan the code your other iPhone shows under Settings → Sync → Pair a Nearby Device.")
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 24)
                        QRScannerView { model.scanned($0) }
                            .clipShape(RoundedRectangle(cornerRadius: 16))
                            .padding(.horizontal, 24)
                    }
                    .padding(.vertical, 24)
                case .connecting:
                    VStack(spacing: 16) {
                        ProgressView()
                        Text("Connecting to your other iPhone…")
                            .foregroundStyle(Theme.caption)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityIdentifier("settings.sync.joinConnecting")
                case .confirm(let fingerprint, let impact):
                    ScrollView {
                        VStack(spacing: 20) {
                            PairingFingerprint(
                                title: "Check the Numbers",
                                message: "Your other iPhone shows its sync key’s numbers. Use the key only if they match exactly.",
                                fingerprint: fingerprint)
                            if impact.replacesKey {
                                Text(impact.turnsOffICloud
                                    ? "This iPhone uses a different sync key now. Using this one syncs it with the iPhone that showed the code, and turns off iCloud sync on this iPhone, because your data in iCloud uses the other key. Nothing on this iPhone is deleted."
                                    : "This iPhone uses a different sync key now. Using this one syncs it with the iPhone that showed the code. Nothing on this iPhone is deleted.")
                                    .font(.footnote)
                                    .foregroundStyle(Theme.caption)
                                    .multilineTextAlignment(.center)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .accessibilityIdentifier("settings.sync.joinReplaces")
                            }
                        }
                        .padding(24)
                    }
                    .safeAreaInset(edge: .bottom) {
                        VStack(spacing: 8) {
                            Button {
                                model.confirm()
                            } label: {
                                Text("They Match").frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                            .accessibilityIdentifier("settings.sync.joinConfirm")
                            Button("They Don’t Match", role: .cancel, action: done)
                                .controlSize(.large)
                                .accessibilityIdentifier("settings.sync.joinReject")
                        }
                        .padding(.horizontal, 24)
                        .padding(.bottom, 8)
                        .background(Theme.canvas)
                    }
                case .failed:
                    VStack(spacing: 20) {
                        PairingMessage(
                            symbol: "exclamationmark.triangle", title: "Couldn’t Get the Key",
                            message: "Check that both iPhones are on the same Wi-Fi and the code hasn’t expired, then scan a new code.")
                        Button("Scan Again") { model.scanAgain() }
                            .buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("settings.sync.joinAgain")
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .done:
                    Color.clear.onAppear(perform: done)
                }
            }
            .background(Theme.canvas)
            .navigationTitle("Join with a QR Code")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: done)
                        .accessibilityIdentifier("settings.sync.joinCancel")
                }
            }
        }
        .accessibilityIdentifier("settings.sync.joinSheet")
    }
}

/// The camera, reading QR codes; or why it can't.
struct QRScannerView: View {
    let found: (String) -> Void

    var body: some View {
        if DataScannerViewController.isSupported, DataScannerViewController.isAvailable {
            DataScannerRepresentable(found: found)
                .aspectRatio(3 / 4, contentMode: .fit)
                .accessibilityLabel("Camera")
        } else {
            PairingMessage(
                symbol: "camera",
                title: "Can’t Use the Camera",
                message: DataScannerViewController.isSupported
                    ? "Allow camera access for MadeGood in the Settings app to scan the code."
                    : "This device can’t scan codes with its camera.")
                .padding(.vertical, 40)
                .frame(maxWidth: .infinity)
                .background(Theme.canvas)
                .accessibilityIdentifier("settings.sync.cameraUnavailable")
        }
    }
}

private struct DataScannerRepresentable: UIViewControllerRepresentable {
    let found: (String) -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])], qualityLevel: .balanced,
            recognizesMultipleItems: false, isHighFrameRateTrackingEnabled: false, isHighlightingEnabled: true)
        scanner.delegate = context.coordinator
        try? scanner.startScanning()
        return scanner
    }

    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {
        context.coordinator.found = found
    }

    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Coordinator) {
        scanner.stopScanning()
    }

    func makeCoordinator() -> Coordinator { Coordinator(found: found) }

    @MainActor
    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        var found: (String) -> Void

        init(found: @escaping (String) -> Void) {
            self.found = found
        }

        func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            for item in addedItems {
                if case .barcode(let barcode) = item, let text = barcode.payloadStringValue {
                    found(text)
                }
            }
        }
    }
}

// MARK: Shared pieces

/// A key's 24 digits, large, to compare with the other screen.
struct PairingFingerprint: View {
    let title: LocalizedStringKey
    let message: LocalizedStringKey
    let fingerprint: String

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "key.horizontal")
                .font(.system(size: 40))
                .foregroundStyle(Theme.weatherAction)
                .accessibilityHidden(true)
            Text(title)
                .font(.title2.bold())
                .accessibilityAddTraits(.isHeader)
            Text(message)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Grid(horizontalSpacing: 18, verticalSpacing: 10) {
                let groups = fingerprint.split(separator: " ").map(String.init)
                ForEach(0..<(groups.count + 2) / 3, id: \.self) { row in
                    GridRow {
                        ForEach(0..<3, id: \.self) { column in
                            let index = row * 3 + column
                            Text(index < groups.count ? groups[index] : "")
                        }
                    }
                }
            }
            .font(.title.monospacedDigit().weight(.semibold))
            .padding(.vertical, 8)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(fingerprint)
            .accessibilityIdentifier("settings.sync.pairFingerprint")
        }
    }
}

struct PairingMessage: View {
    let symbol: String
    let title: LocalizedStringKey
    let message: LocalizedStringKey

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 40))
                .foregroundStyle(Theme.weatherAction)
                .accessibilityHidden(true)
            Text(title)
                .font(.title3.bold())
                .accessibilityAddTraits(.isHeader)
            Text(message)
                .multilineTextAlignment(.center)
                .foregroundStyle(Theme.caption)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}
