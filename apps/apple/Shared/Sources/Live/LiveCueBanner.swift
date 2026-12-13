import SwiftUI
import WaterKit

/// What the live screens show with a cue's haptic, so it always has something to look at
/// (docs/metrics.md, "Spoken cues", "On screen"): a distance alert, a run callout, a
/// paddling target cue, a layline, or a cue held back because something else owns the audio. Shown
/// for a few seconds in the distance alert's banner on the device that recorded it.
struct LiveBanner: Equatable, Identifiable {
    /// Least important first: within a second of one banner, a less important one is not
    /// shown over it.
    enum Kind: Int, Comparable {
        case mutedCue
        case target
        case layline
        case run
        case distanceAlert
        /// A new personal record: rare, and announced once a session.
        case personalRecord

        static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
    }

    var id: String
    var kind: Kind
    var text: String
    var systemImage: String
    /// A second, smaller line: "Cue muted: water lock".
    var note: String?
    var accessibilityLabel: String
    var accessibilityIdentifier: String
    /// Nothing was spoken for it, so VoiceOver announces it. Never a new record's.
    var announces: Bool
    /// A layline banner's layline: it shows only while the readings still show it.
    var layline: Layline? = nil
    /// Keep the measured speed intact when the run names cannot fit on Watch.
    var runSpeed: String? = nil

    /// Whether it leaves with an animation: never a layline banner, which goes at once
    /// (`LiveBannerSlot.animates`).
    var exitAnimates: Bool { layline == nil }

    /// The layline a banner was raised for, the wind it was laid on, and when the hold on
    /// that wind ends.
    struct Layline: Equatable {
        var side: LaylineSide
        var windFrom: Double?
        var holdUntil: ContinuousClock.Instant? = nil

        /// Whether `readings` still show this layline at `now`: reached on the same side with
        /// the same wind, before the hold on the user's wind ends (checked here, by the
        /// continuous clock, not only when the readings next change). Not once the wind is
        /// cleared or set to another direction, the boat leaves the layline, or the mark's
        /// readings go stale (Sol re-checks of #306, cd49748 4 and 79f817e 3).
        func isShown(by readings: WindwardMarkReadings?, at now: ContinuousClock.Instant = .now) -> Bool {
            if let holdUntil, now >= holdUntil { return false }
            guard let readings, let windFrom, readings.windFrom == windFrom,
                case .reached(let shown, _)? = readings.laylineStatus
            else { return false }
            return shown == side
        }
    }

    /// Whether this banner may still be shown or announced at `now`, by `readings` as they
    /// stand then (`SessionRecorder.windwardMark(at:)`): always, unless it is a layline
    /// banner, which needs its layline still shown before its deadline and the hold on the
    /// wind not ended. The one test for every late step: the overlay as it draws, the offer,
    /// and the VoiceOver announcement just before it posts (which also keeps a margin before
    /// the deadline, `mayAnnounce(by:at:)`).
    func isLive(by readings: WindwardMarkReadings?, at now: ContinuousClock.Instant) -> Bool {
        guard let layline else { return true }
        return layline.isShown(by: readings, at: now) && readings?.windHoldEnded == nil
    }
}

extension LiveBanner {
    static func distanceAlert(_ event: SessionRecorder.DistanceAlertEvent, display: LiveDisplay) -> LiveBanner {
        let text = display.distance(event.distance)
        let note = event.cue.mutedNote
        return LiveBanner(
            id: "distance.\(event.id)", kind: .distanceAlert, text: "Passed " + text, systemImage: "ruler", note: note,
            accessibilityLabel: ["Distance alert, \(text)", note].compactMap { $0 }.joined(separator: ". "),
            accessibilityIdentifier: "distanceAlert.banner", announces: event.cue != .spoken)
    }

    /// "Run 7 · 24.8 kn", "New best · Run 8 · 27.2 kn", or "Runs 6 and 7 · 25.1 kn" with the
    /// faster top, as the sentence names them. VoiceOver reads the sentence itself.
    static func runs(_ event: SessionRecorder.RunCalloutEvent, display: LiveDisplay) -> LiveBanner? {
        guard let latest = event.callouts.last else { return nil }
        let isNewBest = event.callouts.contains(where: \.isNewBest)
        let numbers = event.callouts.map { "\(max(1, $0.number))" }
        let runs =
            numbers.count == 1
            ? "Run \(numbers[0])"
            : "Runs \(numbers.dropLast().joined(separator: ", ")) and \(numbers[numbers.count - 1])"
        let top = event.callouts.map(\.top).max() ?? latest.top
        let note = event.cue.mutedNote
        return LiveBanner(
            id: "run.\(event.id)", kind: .run,
            text: (isNewBest ? "New best · " : "") + "\(runs) · \(display.speed(top))",
            systemImage: isNewBest ? "trophy.fill" : "speedometer", note: note,
            accessibilityLabel: [SpokenCue.runs(event.callouts, speedUnit: display.speed), note].compactMap { $0 }
                .joined(separator: " "),
            accessibilityIdentifier: "cue.runBanner", announces: event.cue != .spoken, runSpeed: display.speed(top))
    }

    /// "Stroke rate high · 64 spm", "Speed low · 5.1 km/h" or "Stroke rate on target", with
    /// the badge's arrow or check: the badge's words, never its color alone.
    static func target(_ event: SessionRecorder.TargetCueEvent, display: LiveDisplay) -> LiveBanner {
        let zone: TargetZone =
            switch event.cue {
            case .low: .low
            case .high: .high
            case .backInRange: .inRange
            }
        let name = event.metric == .strokeRate ? "Stroke rate" : "Speed"
        let value: String? = event.value.map {
            event.metric == .strokeRate ? LiveDisplay.strokeRate($0) : display.speed($0)
        }
        let spokenValue: String? = event.value.map {
            event.metric == .strokeRate ? "\(Int($0.rounded())) strokes a minute" : display.speed($0)
        }
        let text =
            zone == .inRange || value == nil
            ? "\(name) \(zone.title.lowercased())" : "\(name) \(zone.title.lowercased()) · \(value ?? "")"
        return LiveBanner(
            id: "target.\(event.id)", kind: .target, text: text, systemImage: zone.symbolName, note: nil,
            accessibilityLabel: [name, zone.spokenTitle, zone == .inRange ? nil : spokenValue].compactMap { $0 }
                .joined(separator: ", "),
            accessibilityIdentifier: "cue.targetBanner", announces: true)
    }

    /// "New personal best · 500 m", with the record's value for VoiceOver: the watch's live
    /// record alert, with its haptic and never spoken. Never announced either: an
    /// announcement can't be taken back once posted, so it could be read over a safety alert
    /// that started after it. The banner stays an element VoiceOver reaches, and the record
    /// is in the summary.
    static func personalRecord(_ event: SessionRecorder.PersonalRecordAlertEvent, display: LiveDisplay) -> LiveBanner {
        LiveBanner(
            id: "record.\(event.id)", kind: .personalRecord, text: event.alert.bannerText, systemImage: "trophy.fill",
            note: nil, accessibilityLabel: event.alert.accessibilityText(display: display),
            accessibilityIdentifier: "personalRecord.banner", announces: false)
    }

    /// "Port layline · 0.23 nm": the layline reached and the distance left to the mark
    /// (docs/metrics.md, "Windward mark and laylines"). VoiceOver reads the cue's sentence.
    static func layline(_ event: SessionRecorder.LaylineAlertEvent, display: LiveDisplay) -> LiveBanner {
        let name = event.side == .port ? "Port" : "Starboard"
        let note = event.cue.mutedNote
        return LiveBanner(
            id: "layline.\(event.id)", kind: .layline, text: "\(name) layline · \(display.distance(event.distance))",
            systemImage: "flag.fill", note: note,
            accessibilityLabel: [SpokenCue.layline(event.side, markDistance: event.distance, unit: display.distance), note]
                .compactMap { $0 }.joined(separator: " "),
            accessibilityIdentifier: "cue.laylineBanner", announces: event.cue != .spoken,
            layline: Layline(side: event.side, windFrom: event.windFrom, holdUntil: event.holdUntil))
    }

    /// A lap or timed cue held back: "Cue muted: water lock".
    static func mutedCue(_ event: SessionRecorder.MutedCueEvent) -> LiveBanner {
        LiveBanner(
            id: "muted.\(event.id)", kind: .mutedCue, text: event.reason.note, systemImage: "speaker.slash.fill",
            note: nil, accessibilityLabel: "Spoken cue muted, \(event.reason.title)",
            accessibilityIdentifier: "cue.mutedBanner", announces: true)
    }

    /// How long a banner shows before VoiceOver announces it.
    static let announcementDelay: Duration = .seconds(1)

    /// A layline banner is announced only with at least this much of the hold on the user's
    /// wind left. VoiceOver queues an announcement behind what it is already saying and the
    /// app cannot take one back, so one posted just before the deadline could be read after
    /// it. The margin is a cushion for that queue, not a guarantee: a hold ended by a shift
    /// cannot be foreseen (the check as it posts covers that), and a queue longer than this
    /// can still read one late.
    static let laylineAnnouncementMargin: Duration = .seconds(5)

    /// Whether this banner may be posted to VoiceOver at `now`: `isLive(by:at:)`, and for a
    /// layline banner at least `laylineAnnouncementMargin` of its hold left. One with no
    /// deadline known is not announced.
    func mayAnnounce(by readings: WindwardMarkReadings?, at now: ContinuousClock.Instant) -> Bool {
        guard isLive(by: readings, at: now) else { return false }
        guard let layline else { return true }
        guard let holdUntil = layline.holdUntil else { return false }
        return now.duration(to: holdUntil) >= Self.laylineAnnouncementMargin
    }

    /// What VoiceOver reads for `banner`: polite, queued behind what VoiceOver is saying
    /// (low priority), never cutting it off. A new record's banner is never announced
    /// (`personalRecord`). No safety alert is announced here: those speak through
    /// `CueSpeaker` at safety priority, with their own haptics and labels.
    static func announcement(for banner: LiveBanner) -> AttributedString {
        var announcement = AttributedString(banner.accessibilityLabel)
        announcement.accessibilitySpeechAnnouncementPriority = .low
        return announcement
    }

    @MainActor
    static func announce(_ banner: LiveBanner) {
        AccessibilityNotification.Announcement(announcement(for: banner)).post()
    }
}

extension CueOutcome {
    /// The note a banner carries when its cue was held back.
    var mutedNote: String? {
        if case .muted(let reason) = self { reason.note } else { nil }
    }
}

/// The one live banner on screen. A newer banner replaces it, except one less important
/// within a second of it (a timed cue held back in the second a distance alert showed), which
/// is dropped, not queued: it would be stale by the time it showed.
struct LiveBannerSlot: Equatable {
    /// How long a banner stays, as the distance alert's always has.
    static let lifetime: Duration = .seconds(5)
    /// Within this long of a banner, s, a less important one does not replace it.
    static let precedenceWindow = 1.0

    private(set) var banner: LiveBanner?
    private var shownAt: Date?
    /// Whether the last change to `banner` animates. A layline banner never leaves with an
    /// animation, for any reason: an exit transition begun just before the hold's deadline
    /// would still draw it past (Sol re-checks of #306, ccdc976 3 and 9d9bfd5 3). Every other
    /// change animates.
    private(set) var animates = true

    /// Shows `new` unless a more important banner appeared under a second before `now`.
    /// Returns whether it shows.
    @discardableResult
    mutating func offer(_ new: LiveBanner, at now: Date) -> Bool {
        if let banner, let shownAt, banner.kind > new.kind, now.timeIntervalSince(shownAt) < Self.precedenceWindow {
            return false
        }
        // Replacing a layline banner is its exit too.
        animates = banner?.exitAnimates ?? true
        banner = new
        shownAt = now
        return true
    }

    /// Takes the banner `id` down, if it is still the one shown: animated, unless it is a
    /// layline banner (`LiveBanner.exitAnimates`).
    mutating func dismiss(_ id: LiveBanner.ID) {
        guard let banner, banner.id == id else { return }
        animates = banner.exitAnimates
        self.banner = nil
        shownAt = nil
    }

    /// Takes a layline banner down once `readings` no longer show its layline at `now`, at
    /// once. Returns whether it did.
    @discardableResult
    mutating func withdrawLayline(
        unlessShownBy readings: WindwardMarkReadings?, at now: ContinuousClock.Instant = .now
    ) -> Bool {
        guard let banner, let layline = banner.layline, !layline.isShown(by: readings, at: now) else { return false }
        dismiss(banner.id)
        return true
    }

    /// Takes `banner` down at the end of its time (`end(of:shownAt:)`).
    mutating func expire(_ banner: LiveBanner) {
        dismiss(banner.id)
    }

    /// The banner to draw at `now`, decided as it draws (Sol re-check of #306, aefd334, 2): a
    /// layline banner only while `readings` (as they stand at `now`,
    /// `SessionRecorder.windwardMark(at:)`) still show its layline, before its deadline, and
    /// the hold on the wind has not ended. A watch waking past the deadline can redraw before
    /// the banner's task or the recorder's refresh runs; it never draws an expired layline.
    func drawn(by readings: WindwardMarkReadings?, at now: ContinuousClock.Instant = .now) -> LiveBanner? {
        guard let banner, banner.isLive(by: readings, at: now) else { return nil }
        return banner
    }

    /// When the banner shown at `shown` goes: after `lifetime`, or for a layline as its hold
    /// on the user's wind ends, if sooner.
    static func end(of banner: LiveBanner, shownAt shown: ContinuousClock.Instant) -> ContinuousClock.Instant {
        let end = shown.advanced(by: lifetime)
        guard let holdUntil = banner.layline?.holdUntil else { return end }
        return min(end, holdUntil)
    }
}

/// The one live banner a screen shows, and its VoiceOver announcement: the slot, plus the
/// rule that a recording's safety latch (`SessionRecorder.safetyLatched`) takes a new
/// record's banner down at once and keeps any more away. A record's banner is never
/// announced (`LiveBanner.personalRecord`).
@MainActor
@Observable
final class LiveBannerModel {
    private(set) var slot = LiveBannerSlot()
    /// The recording's safety latch has set: no record banner shows.
    private(set) var recordsSilenced = false
    /// The announcement waiting out `delay` (internal so tests can await it).
    @ObservationIgnored private(set) var announcement: Task<Void, Never>?
    @ObservationIgnored private let delay: Duration
    @ObservationIgnored private let now: @MainActor () -> ContinuousClock.Instant
    @ObservationIgnored private let post: @MainActor (LiveBanner) -> Void

    init(
        delay: Duration = LiveBanner.announcementDelay,
        post: @escaping @MainActor (LiveBanner) -> Void = { LiveBanner.announce($0) },
        now: @escaping @MainActor () -> ContinuousClock.Instant = { .now }
    ) {
        self.delay = delay
        self.now = now
        self.post = post
    }

    var banner: LiveBanner? { slot.banner }

    /// Shows `banner` as `LiveBannerSlot.offer` decides, never a record's once the latch has
    /// set. One that `announces` (never a record's) is read to VoiceOver after `delay` if it
    /// is still showing then: a man-overboard mark or an anchor alarm in that time dismisses
    /// it (`suppressed`), as does a more important banner, and then nothing is announced. One
    /// already announced can still be read after an alarm that starts later; VoiceOver has no
    /// way to take it back.
    ///
    /// A layline banner is announced only if, just before it posts, `readings` at the clock's
    /// `now` still show it (`LiveBanner.isLive(by:at:)`, the overlay's own test) with at least
    /// `LiveBanner.laylineAnnouncementMargin` of its hold left (`mayAnnounce(by:at:)`): a
    /// watch that sleeps across the hold's deadline or a shift can run this before the
    /// banner's expiry or the recorder's refresh (Sol re-check of #306, 4d046f6). Without
    /// `readings`, a layline banner is never announced. So the app never posts one after the
    /// hold has ended or within the margin of its deadline; one VoiceOver has already queued
    /// may still be read after either (Sol re-check of #306, 7644a26: a platform limit).
    func offer(
        _ banner: LiveBanner,
        readings: @escaping @MainActor (ContinuousClock.Instant) -> WindwardMarkReadings? = { _ in nil }
    ) {
        if banner.kind == .personalRecord, recordsSilenced { return }
        guard slot.offer(banner, at: .now) else { return }
        announcement?.cancel()
        announcement = nil
        guard banner.announces else { return }
        announcement = Task { [weak self, delay] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled, slot.banner == banner else { return }
            let now = self.now()
            guard banner.mayAnnounce(by: readings(now), at: now) else { return }
            post(banner)
        }
    }

    func dismiss(_ id: LiveBanner.ID) {
        guard slot.banner?.id == id else { return }
        slot.dismiss(id)
        announcement?.cancel()
        announcement = nil
    }

    /// Whether the last change to the banner animates (`LiveBannerSlot.animates`).
    var animates: Bool { slot.animates }

    /// The banner to draw at `now` (`LiveBannerSlot.drawn(by:at:)`).
    func drawn(
        by readings: WindwardMarkReadings?, obscured: Bool = false, at now: ContinuousClock.Instant = .now
    ) -> LiveBanner? {
        obscured ? nil : slot.drawn(by: readings, at: now)
    }

    /// Takes a layline banner down once `readings` no longer show it
    /// (`LiveBannerSlot.withdrawLayline`), with its announcement.
    func withdrawLayline(unlessShownBy readings: WindwardMarkReadings?) {
        guard slot.withdrawLayline(unlessShownBy: readings) else { return }
        announcement?.cancel()
        announcement = nil
    }

    /// Takes `banner` down at the end of its time (`LiveBannerSlot.end(of:shownAt:)`).
    func expire(_ banner: LiveBanner) {
        guard slot.banner?.id == banner.id else { return }
        slot.expire(banner)
        announcement?.cancel()
        announcement = nil
    }

    /// Follows the recording's safety latch: once it sets, a record banner showing comes
    /// down, and none shows again until a recording with its latch clear.
    func setRecordsSilenced(_ silenced: Bool) {
        recordsSilenced = silenced
        if silenced, let banner = slot.banner, banner.kind == .personalRecord { dismiss(banner.id) }
    }
}

extension EnvironmentValues {
    @Entry var inlineCue: LiveBanner? = nil
}

extension LiveBanner {
    var reading: DistanceAlertBanner {
        DistanceAlertBanner(
            text: text, systemImage: systemImage, note: note, identifier: accessibilityIdentifier, runSpeed: runSpeed)
    }

    var card: some View {
        reading
            .accessibilityLabel(accessibilityLabel)
            .allowsHitTesting(false)
    }
}

/// Reserves space for live banners: at the top on iPhone, the bottom
/// on the watch, as the distance alert always has. Haptics stay where they were: this only
/// shows.
///
/// Safety first: while `suppressed` (a man-overboard mark, or the iPhone's anchor alarm),
/// no banner shows and none is kept for later, so nothing covers or waits on those screens.
/// A banner never takes a tap or VoiceOver focus.
struct LiveCueBanners: ViewModifier {
    let recorder: SessionRecorder?
    let sport: Sport
    let edge: VerticalEdge
    let suppressed: Bool
    /// A start warning owns the screen. Keep the cue and its announcement alive so a
    /// still-current reading returns when the warning is dismissed.
    var obscured = false
    var drawsInline = false
    /// Whether the page on screen already shows `metric`'s target badge; its banner is then
    /// left out.
    var showsTargetBadge: (LiveTargets.Metric) -> Bool = { _ in false }
    @State private var model = LiveBannerModel()

    func body(content: Content) -> some View {
        let display = UserSettings.display(for: sport)
        // A vertical watch TabView can draw under its insets. On the metrics page
        // give the cue the secondary readings' slot instead.
        let visible = suppressed ? nil : model.drawn(by: recorder?.windwardMark(at: .now), obscured: obscured)
        content
            .environment(\.inlineCue, drawsInline ? visible : nil)
            .safeAreaInset(edge: edge, spacing: 0) {
                if !drawsInline, let banner = visible {
                    banner.card
                        .padding(edge == .top ? .top : [], 8)
                        // A layline banner leaves with no transition: see `LiveBannerSlot.animates`.
                        .transition(
                            .asymmetric(
                                insertion: .move(edge: edge == .top ? .top : .bottom).combined(with: .opacity),
                                removal: banner.exitAnimates
                                    ? .move(edge: edge == .top ? .top : .bottom).combined(with: .opacity) : .identity))
                }
            }
            // No animation for a layline banner leaving: it goes at once.
            .animation(model.animates ? .snappy : nil, value: model.banner)
            .onChange(of: recorder?.distanceAlert) { _, event in
                if let event { offer(.distanceAlert(event, display: display)) }
            }
            .onChange(of: recorder?.runCallout) { _, event in
                if let event, let banner = LiveBanner.runs(event, display: display) { offer(banner) }
            }
            .onChange(of: recorder?.targetCue) { _, event in
                if let event, !showsTargetBadge(event.metric) { offer(.target(event, display: display)) }
            }
            .onChange(of: recorder?.personalRecordAlert) { _, event in
                if let event { offer(.personalRecord(event, display: display)) }
            }
            .onChange(of: recorder?.laylineAlert) { _, event in
                // Only while the readings, as they stand now, still show it: the watch can
                // sleep between the cue and this.
                guard let event else { return }
                let banner = LiveBanner.layline(event, display: display)
                let now = ContinuousClock.now
                if banner.isLive(by: recorder?.windwardMark(at: now), at: now) { offer(banner) }
            }
            .onChange(of: recorder?.windwardMark) { _, readings in
                model.withdrawLayline(unlessShownBy: readings)
            }
            .onChange(of: recorder?.mutedCue) { _, event in
                if let event { offer(.mutedCue(event)) }
            }
            .onChange(of: recorder?.safetyLatched == true, initial: true) { _, latched in
                model.setRecordsSilenced(latched)
            }
            .onChange(of: suppressed) { _, suppressed in
                if suppressed, let id = model.banner?.id { model.dismiss(id) }
            }
            .task(id: model.banner?.id) {
                guard let banner = model.banner else { return }
                try? await Task.sleep(until: LiveBannerSlot.end(of: banner, shownAt: .now), clock: .continuous)
                if !Task.isCancelled { model.expire(banner) }
            }
    }

    private func offer(_ banner: LiveBanner) {
        guard !suppressed else { return }
        // The announcement checks a layline banner against the readings as they stand when
        // it posts.
        model.offer(banner) { [recorder] now in recorder?.windwardMark(at: now) }
    }
}

/// A small sign in the live status line that spoken cues or paddling targets are on for this
/// recording, and whether cues are muted now: a speaker, or a struck-through speaker with the
/// reason for VoiceOver ("Spoken cues muted, water lock"), and a target. Shape, not color,
/// carries the state.
struct LiveCueStatus: View {
    let spokenCues: Bool
    let targets: Bool
    let muteReason: CueMuteReason?

    init(spokenCues: Bool, targets: Bool, muteReason: CueMuteReason?) {
        self.spokenCues = spokenCues
        self.targets = targets
        self.muteReason = muteReason
    }

    /// The recorder's session, with the shared speaker's state.
    init(recorder: SessionRecorder) {
        self.init(
            spokenCues: recorder.hasSpokenCues, targets: recorder.hasTargets,
            muteReason: CueSpeaker.shared.muteReason)
    }

    var body: some View {
        if spokenCues || targets {
            HStack(spacing: 3) {
                if spokenCues {
                    Image(systemName: muteReason == nil ? "speaker.wave.2.fill" : "speaker.slash.fill")
                        .foregroundStyle(muteReason == nil ? .secondary : .primary)
                }
                if targets {
                    Image(systemName: "target").foregroundStyle(.secondary)
                }
            }
            .imageScale(.small)
            .fixedSize()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Self.label(spokenCues: spokenCues, targets: targets, muteReason: muteReason))
            .accessibilityIdentifier("live.cueStatus")
        }
    }

    /// "Spoken cues on", "Spoken cues muted, water lock", "Targets on", or both.
    static func label(spokenCues: Bool, targets: Bool, muteReason: CueMuteReason?) -> String {
        var parts: [String] = []
        if spokenCues { parts.append(muteReason.map { "Spoken cues muted, \($0.title)" } ?? "Spoken cues on") }
        if targets { parts.append(parts.isEmpty ? "Targets on" : "targets on") }
        return parts.joined(separator: ", ")
    }
}

/// The last run called out, for the speed bests: "Last run 7 · 24.8 kn", its own top.
struct LastRunText: Equatable {
    let text: String
    /// Beside the watch page's "Speed bests" title: "Run 7 · 24.8 kn".
    let short: String
    let spoken: String

    init?(_ event: SessionRecorder.RunCalloutEvent?, display: LiveDisplay) {
        guard let latest = event?.callouts.last else { return nil }
        let number = max(1, latest.number)
        let speed = display.speed(latest.top)
        text = "Last run \(number) · \(speed)"
        short = "Run \(number) · \(speed)"
        spoken = "Last run, run \(number), \(speed)"
    }
}
