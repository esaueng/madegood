import Foundation
import Observation

/// What the iPhone's Back to launch card shows (docs/metrics.md "Back to launch"). The live
/// view only renders it.
///
/// Freshness fails stale: a mirrored reading is current while its fix's age when sent plus
/// the snapshot's age is within `ReturnToLaunch.Config.freshFor`. The snapshot's age is the
/// older of the time since this phone received it and this phone's clock less the watch's
/// `sentAt`, taken as they are with no estimate of the clock offset between them. A watch
/// clock behind the phone's, or a packet that arrived late, makes the card stale sooner,
/// never later; a watch clock ahead is no worse than the time since receipt. The model
/// re-checks every second on its own, so the card goes "Position not current" when packets
/// stop, without a new snapshot. This device's own recording is always current (the
/// recorder blanks a stale reading itself).
@MainActor
@Observable
final class BackToLaunchCardModel {
    /// The inputs from one snapshot or recorder update.
    struct Input: Equatable {
        var session: UUID?
        var readings: BackToLaunchReadings?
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

        static let empty = Card(launch: nil, isStale: false)
    }

    private(set) var card = Card.empty

    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let sleep: @Sendable (Duration) async -> Void
    @ObservationIgnored private var input: Input?
    /// When this phone received the current snapshot.
    @ObservationIgnored private var receivedAt: Date?
    @ObservationIgnored private var ticker: Task<Void, Never>?

    init(
        now: @escaping () -> Date = Date.init,
        sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    ) {
        self.now = now
        self.sleep = sleep
    }

    /// A new snapshot or recorder update. Starts the once-a-second freshness check.
    func update(_ input: Input) {
        // A new snapshot: a new sequence, or a new session (whose sequence may repeat).
        if input.session != self.input?.session || input.mirrorSequence != self.input?.mirrorSequence
            || receivedAt == nil
        {
            receivedAt = now()
        }
        self.input = input
        refresh()
        startTicking()
    }

    /// Re-checks freshness at the current time.
    func tick() {
        refresh()
    }

    private func refresh() {
        guard let input else {
            if card != .empty { card = .empty }
            return
        }
        let age = input.mirrorSequence == nil ? 0 : snapshotAge(input)
        let launch = input.readings.flatMap { $0.isFresh(readingsAge: age) ? $0 : nil }
        let next = Card(launch: launch, isStale: input.readings != nil && launch == nil)
        if next != card { card = next }
    }

    /// A mirrored snapshot's age now, s: the older of the time since receipt and the phone's
    /// clock less the watch's `sentAt`.
    private func snapshotAge(_ input: Input) -> TimeInterval {
        let now = now()
        let sinceReceipt = receivedAt.map { now.timeIntervalSince($0) } ?? 0
        let sinceSent = input.sentAt.map { now.timeIntervalSince($0) } ?? 0
        return max(0, sinceReceipt, sinceSent)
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
