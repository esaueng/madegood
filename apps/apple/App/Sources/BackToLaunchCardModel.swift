import Foundation
import Observation

/// The session on screen, its turnaround alert count, whether its readings say the alert is
/// due, and whether the recording device says the user tapped "Heading back", as the live
/// view watches them: a change in any can change whether an alert is deliverable.
struct TurnaroundAlertState: Equatable {
    var session: UUID?
    var alerts: Int?
    var isDue: Bool?
    var headedBack: Bool?
}

/// Which turnaround alerts this iPhone has already shown (docs/metrics.md "Turnaround
/// alert"), so each is shown once: the latest for a session when the phone first sees it
/// (a mirror reconnecting after the watch fired), and never again when a view is recreated
/// or the app relaunches during the same workout. Stored in UserDefaults as the alert count
/// shown per session, keeping only the latest `limit` sessions.
@MainActor
final class TurnaroundDelivery {
    static let key = "turnaround.shownAlerts"
    /// Sessions the user tapped "Heading back" for on this phone, oldest first.
    static let headedBackKey = "turnaround.headedBack"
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
    /// far) includes one not shown yet, nothing `held` the screen (a man-overboard mark or the
    /// anchor alarm), and the latest reading does not say it is no longer due (`isDue` not
    /// false); it is then recorded as shown. A count the phone sees late (the app was
    /// closed, the view away, a hold had the screen, or the snapshot that fired it was
    /// missed) is old news once the boat is no longer over budget. Held or not due, nothing
    /// is recorded, so the alert can still show later. Nothing is ever shown for a session
    /// the user said "Heading back" for, here or (`headedBack`, from the snapshot) on the
    /// watch.
    func deliver(session: UUID?, alerts: Int?, held: Bool, isDue: Bool?, headedBack: Bool?) -> Bool {
        guard !held, isDue != false, headedBack != true, !hasHeadedBack(session: session) else { return false }
        return claim(session: session, alerts: alerts)
    }

    /// Whether a banner shown for `session` stays up given the latest `state`: not when a
    /// snapshot for that session says the watch took "Heading back" (or the user tapped it
    /// here), or that it is no longer due. A banner the alert no longer stands behind goes
    /// straight away rather than staying tappable for the rest of its timer.
    func keepsBanner(shownFor session: UUID?, now state: TurnaroundAlertState) -> Bool {
        state.session == session && state.headedBack != true && state.isDue != false
            && !hasHeadedBack(session: session)
    }

    /// Whether to send the watch "Heading back" (again) on a snapshot of `session` with
    /// `readings`: the user tapped it here (stored, so it survives a relaunch), and the
    /// watch says it has not taken it yet. Keyed by the session, and harmless to repeat: the
    /// watch takes it once.
    func needsHeadingBack(session: UUID, readings: LiveReadings) -> Bool {
        hasHeadedBack(session: session) && readings.turnaroundHeadedBack == false
    }

    /// The user tapped "Heading back" for `session` here: no more of its alerts are shown,
    /// also after a relaunch, even before the watch confirms it.
    func headBack(session: UUID) {
        var sessions = (defaults.stringArray(forKey: Self.headedBackKey) ?? []).filter { $0 != session.uuidString }
        sessions.append(session.uuidString)
        defaults.set(Array(sessions.suffix(Self.limit)), forKey: Self.headedBackKey)
    }

    func hasHeadedBack(session: UUID?) -> Bool {
        guard let session else { return false }
        return (defaults.stringArray(forKey: Self.headedBackKey) ?? []).contains(session.uuidString)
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
///
/// The windward mark's card (`WindwardMarkCard`) is aged here the same way, from the same
/// snapshot.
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
        /// Sailing: the windward mark's readings from the same snapshot or recorder.
        var mark: WindwardMarkReadings? = nil
    }

    /// What the card shows.
    struct Card: Equatable {
        /// The current reading; nil when there is none or it is too old.
        var launch: BackToLaunchReadings?
        /// There is a reading, but it is too old to show.
        var isStale: Bool
        /// The current windward mark reading; nil when there is none or it is too old.
        var mark: WindwardMarkReadings? = nil
        /// There is a mark reading, but it is too old to show.
        var markIsStale = false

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
        // Never the laylines, even from an older watch that mirrors them: only the watch knows
        // when its hold on the wind ends.
        let mark = input.mark.flatMap { $0.isFresh(readingsAge: age) ? $0.withoutLaylines() : nil }
        let next = Card(
            launch: launch, isStale: input.readings != nil && launch == nil, mark: mark,
            markIsStale: input.mark != nil && mark == nil)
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
