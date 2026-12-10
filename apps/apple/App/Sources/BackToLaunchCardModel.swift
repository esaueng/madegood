import Foundation
import Observation

/// The session on screen and its turnaround alert count, as the live view watches it.
struct TurnaroundAlertState: Equatable {
    var session: UUID?
    var alerts: Int?

    /// The count went up for the same session since `old`: an alert that just fired while the
    /// view watched, not one it finds on appearing or on a new session's first snapshot.
    func isNew(after old: Self) -> Bool {
        guard let session, session == old.session, let alerts else { return false }
        return alerts > (old.alerts ?? 0)
    }
}

/// Which turnaround alerts this iPhone has already shown (docs/metrics.md "Turnaround
/// alert"), so each is shown once: the latest for a session when the phone first sees it
/// (a mirror reconnecting after the watch fired), and never again when a view is recreated
/// or the app relaunches during the same workout. Stored in UserDefaults as the alert count
/// shown per session, keeping only the latest `limit` sessions.
@MainActor
final class TurnaroundDelivery {
    static let key = "turnaround.shownAlerts"
    static let limit = 20
    static let shared = TurnaroundDelivery(defaults: .standard)

    private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    /// Sessions and the alert count shown for each, oldest first.
    var shown: [(session: UUID, alerts: Int)] {
        (defaults.stringArray(forKey: Self.key) ?? []).compactMap { entry in
            let parts = entry.split(separator: "=")
            guard parts.count == 2, let session = UUID(uuidString: String(parts[0])), let alerts = Int(parts[1])
            else { return nil }
            return (session, alerts)
        }
    }

    /// Whether to show the session's turnaround alert now: true when `alerts` (its count so
    /// far) includes one not shown yet and nothing `held` the screen (a man-overboard mark or
    /// the anchor alarm); it is then recorded as shown. Unless the count `isNew` (it just went
    /// up while the view watched the session), the alert also has to be due by the latest
    /// reading (`isDue` not false): one passed over while the app was closed, the view was
    /// away or a hold had the screen is old news once the boat is no longer over budget.
    /// Held or not due, nothing is recorded, so the alert can still show later.
    func deliver(session: UUID?, alerts: Int?, held: Bool, isNew: Bool, isDue: Bool?) -> Bool {
        guard !held, isNew || isDue != false else { return false }
        return claim(session: session, alerts: alerts)
    }

    /// True when `alerts` (the session's count so far) includes one not shown yet; it is then
    /// recorded as shown.
    func claim(session: UUID?, alerts: Int?) -> Bool {
        guard let session, let alerts, alerts > 0 else { return false }
        var entries = shown
        if let index = entries.firstIndex(where: { $0.session == session }) {
            guard alerts > entries[index].alerts else { return false }
            entries.remove(at: index)
        }
        entries.append((session, alerts))
        defaults.set(entries.suffix(Self.limit).map { "\($0.session.uuidString)=\($0.alerts)" }, forKey: Self.key)
        return true
    }
}

/// What the iPhone's Back to launch card shows (docs/metrics.md "Back to launch"). The live
/// view only renders it.
///
/// Freshness fails stale: a mirrored reading is current while its fix's age when sent plus
/// the snapshot's age is within `ReturnToLaunch.Config.freshFor`. The snapshot's age is its
/// transit time plus the time since this phone accepted it:
/// - transit (`WorkoutMirrorSnapshot.transit`): this phone's wall clock at acceptance less
///   the watch's `sentAt`, taken as they are with no estimate of the clock offset between
///   them, never below 0, and read once;
/// - the time since acceptance (`WorkoutMirrorSnapshot.receivedAt`, stamped by the
///   receiver, so a card opened later still ages it from its arrival), on the monotonic
///   clock.
///
/// The wall clock is never read again after acceptance, so setting it back or forward
/// cannot move the age. A watch clock behind the phone's, or a packet that arrived late,
/// makes the card stale sooner, never later; a watch clock ahead hides lateness up to the
/// difference, no more. The model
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
        /// When this phone accepted the mirrored snapshot, on the monotonic clock, and its
        /// transit time, s; nil when the receiver did not stamp it (the model then stamps it
        /// on first sight).
        var receivedAt: ContinuousClock.Instant? = nil
        var transit: TimeInterval? = nil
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
    @ObservationIgnored private let uptime: () -> ContinuousClock.Instant
    @ObservationIgnored private let sleep: @Sendable (Duration) async -> Void
    @ObservationIgnored private var input: Input?
    /// When this phone received the current snapshot, on the monotonic clock.
    @ObservationIgnored private var receivedAt: ContinuousClock.Instant?
    /// The current snapshot's transit time, s, read once at receipt.
    @ObservationIgnored private var transit: TimeInterval = 0
    @ObservationIgnored private var ticker: Task<Void, Never>?

    /// `now` is the wall clock (for the watch's `sentAt`); `uptime` the monotonic one.
    init(
        now: @escaping () -> Date = Date.init,
        uptime: @escaping () -> ContinuousClock.Instant = { .now },
        sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    ) {
        self.now = now
        self.uptime = uptime
        self.sleep = sleep
    }

    /// A new snapshot or recorder update. Starts the once-a-second freshness check.
    func update(_ input: Input) {
        if let stamped = input.receivedAt {
            if stamped != receivedAt { transit = input.transit ?? Self.transit(input.sentAt, at: now()) }
            receivedAt = stamped
        } else if input.session != self.input?.session || input.mirrorSequence != self.input?.mirrorSequence
            || receivedAt == nil
        {
            // An unstamped new snapshot (a new sequence, or a new session whose sequence may
            // repeat): received now.
            receivedAt = uptime()
            transit = input.transit ?? Self.transit(input.sentAt, at: now())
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

    /// A mirrored snapshot's age now, s: its transit time plus the time since receipt, on the
    /// monotonic clock. The wall clock is not read here.
    private func snapshotAge(_ input: Input) -> TimeInterval {
        let sinceReceipt = receivedAt.map { max(0, Self.seconds(uptime() - $0)) } ?? 0
        return transit + sinceReceipt
    }

    /// The wall clock at receipt less the watch's `sentAt`, never below 0.
    static func transit(_ sentAt: Date?, at received: Date) -> TimeInterval {
        sentAt.map { max(0, received.timeIntervalSince($0)) } ?? 0
    }

    static func seconds(_ duration: Duration) -> TimeInterval {
        let (seconds, attoseconds) = duration.components
        return Double(seconds) + Double(attoseconds) / 1e18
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
