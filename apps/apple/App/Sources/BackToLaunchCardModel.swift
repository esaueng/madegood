import Foundation
import Observation

/// What the iPhone's Back to launch card shows, and when to announce the turnaround alert
/// (docs/metrics.md "Back to launch and turnaround"). The live view only renders it.
///
/// - Freshness: a mirrored reading is current while its fix's age when sent plus the
///   snapshot's age is within 10 s. The watch's clock is not trusted as it is: the model
///   estimates the watch-to-phone clock offset over the session as the least (receipt −
///   `sentAt`) of any snapshot, since a packet's delay is never negative, so the fastest
///   one bounds it. A snapshot's age is then its delay beyond that fastest one plus the time
///   since this phone received it: never less than its age since receipt. The model
///   re-checks every second on its own, so the card goes "Position not current" when
///   packets stop, without a new snapshot. This device's own recording is always current
///   (the recorder blanks a stale reading itself).
/// - Announcing: once per session, also when the first state seen is already turned back
///   (a mirror reconnecting after the watch fired), never again after the view is
///   recreated or the app relaunches (`TurnaroundDelivery`).
@MainActor
@Observable
final class BackToLaunchCardModel {
    /// The inputs from one snapshot or recorder update.
    struct Input: Equatable {
        var session: UUID?
        var readings: BackToLaunchReadings?
        var turnedBack: Bool
        /// The mirrored snapshot's sequence; nil for this device's own recording.
        var mirrorSequence: UInt64?
        /// When the watch sent the mirrored snapshot, by its clock.
        var sentAt: Date? = nil
    }

    /// What the card shows.
    struct Card: Equatable {
        /// The current reading; nil when there is none or it is too old.
        var launch: BackToLaunchReadings?
        /// There is a reading, but it is too old to show.
        var isStale: Bool
        /// "Turn back in …" or "Turn back now"; nil without a current reading.
        var turnaround: String?
        var isDue: Bool

        static let empty = Card(launch: nil, isStale: false, turnaround: nil, isDue: false)
    }

    /// How long the banner stays, s.
    static let bannerDuration: TimeInterval = 30

    private(set) var card = Card.empty
    /// Shown from an announcement until dismissed or `bannerDuration` later.
    private(set) var showsBanner = false

    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let sleep: @Sendable (Duration) async -> Void
    @ObservationIgnored private let delivery: TurnaroundDelivery
    @ObservationIgnored private let announce: () -> Void
    @ObservationIgnored private var input: Input?
    @ObservationIgnored private var receivedAt: Date?
    /// The least (receipt − `sentAt`) of this session's snapshots, s: the watch-to-phone clock
    /// offset plus the fastest packet's delay.
    @ObservationIgnored private var clockOffset: TimeInterval?
    /// How much later than the fastest packet the current snapshot arrived, s.
    @ObservationIgnored private var lateBy: TimeInterval = 0
    @ObservationIgnored private var bannerSince: Date?
    @ObservationIgnored private var ticker: Task<Void, Never>?

    init(
        now: @escaping () -> Date = Date.init,
        sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) },
        delivery: TurnaroundDelivery = .shared,
        announce: @escaping () -> Void = { Haptics.play(.turnBack) }
    ) {
        self.now = now
        self.sleep = sleep
        self.delivery = delivery
        self.announce = announce
    }

    /// A new snapshot or recorder update. Starts the once-a-second freshness check.
    func update(_ input: Input) {
        if input.session != self.input?.session { clockOffset = nil }
        if input.mirrorSequence != self.input?.mirrorSequence || receivedAt == nil {
            let received = now()
            receivedAt = received
            if let sentAt = input.sentAt {
                let transit = received.timeIntervalSince(sentAt)
                let offset = min(clockOffset ?? transit, transit)
                clockOffset = offset
                lateBy = transit - offset
            } else {
                lateBy = 0
            }
        }
        self.input = input
        if delivery.claim(session: input.session, turnedBack: input.turnedBack) {
            announce()
            showsBanner = true
            bannerSince = now()
        }
        refresh()
        startTicking()
    }

    func dismissBanner() {
        showsBanner = false
        bannerSince = nil
    }

    /// Re-checks freshness and the banner at the current time.
    func tick() {
        if let bannerSince, now().timeIntervalSince(bannerSince) >= Self.bannerDuration { dismissBanner() }
        refresh()
    }

    private func refresh() {
        guard let input else {
            if card != .empty { card = .empty }
            return
        }
        let age = input.mirrorSequence == nil ? 0 : snapshotAge(input)
        let launch = input.readings.flatMap { $0.isFresh(readingsAge: age) ? $0 : nil }
        let next = Card(
            launch: launch, isStale: input.readings != nil && launch == nil,
            turnaround: BackToLaunchText.turnaround(launch, turnedBack: input.turnedBack),
            isDue: launch.map { BackToLaunchText.isDue(margin: $0.margin, turnedBack: input.turnedBack) } ?? false)
        if next != card { card = next }
    }

    /// A mirrored snapshot's age now, s: its delay beyond the session's fastest packet plus
    /// the time since this phone received it.
    private func snapshotAge(_ input: Input) -> TimeInterval {
        let sinceReceipt = receivedAt.map { now().timeIntervalSince($0) } ?? 0
        return max(0, sinceReceipt) + max(0, lateBy)
    }

    private func startTicking() {
        guard ticker == nil else { return }
        let sleep = sleep
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                await sleep(.seconds(1))
                guard let self else { return }
                self.tick()
            }
        }
    }

    /// Stops the freshness check (the view went away).
    func stop() {
        ticker?.cancel()
        ticker = nil
    }
}
