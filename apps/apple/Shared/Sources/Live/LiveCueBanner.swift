import SwiftUI
import WaterKit

/// What the live screens show with a cue's haptic, so it always has something to look at
/// (docs/metrics.md, "Spoken cues", "On screen"): a distance alert, a run callout, a
/// paddling target cue, or a cue held back because something else owns the audio. Shown
/// for a few seconds in the distance alert's banner on the device that recorded it.
struct LiveBanner: Equatable, Identifiable {
    /// Least important first: within a second of one banner, a less important one is not
    /// shown over it.
    enum Kind: Int, Comparable {
        case mutedCue
        case target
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
    /// Nothing was spoken for it, so VoiceOver announces it.
    var announces: Bool
}

extension LiveBanner {
    static func distanceAlert(_ event: SessionRecorder.DistanceAlertEvent, display: LiveDisplay) -> LiveBanner {
        let text = display.distance(event.distance)
        let note = event.cue.mutedNote
        return LiveBanner(
            id: "distance.\(event.id)", kind: .distanceAlert, text: text, systemImage: "flag.checkered", note: note,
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
            systemImage: isNewBest ? "trophy.fill" : "wind", note: note,
            accessibilityLabel: [SpokenCue.runs(event.callouts, speedUnit: display.speed), note].compactMap { $0 }
                .joined(separator: " "),
            accessibilityIdentifier: "cue.runBanner", announces: event.cue != .spoken)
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

    /// "New personal best · 500 m", with the record's value for VoiceOver.
    static func personalRecord(_ event: SessionRecorder.PersonalRecordAlertEvent, display: LiveDisplay) -> LiveBanner {
        let note = event.cue.mutedNote
        return LiveBanner(
            id: "record.\(event.id)", kind: .personalRecord, text: event.alert.bannerText, systemImage: "trophy.fill",
            note: note,
            accessibilityLabel: [event.alert.accessibilityText(display: display), note].compactMap { $0 }
                .joined(separator: ". "),
            accessibilityIdentifier: "personalRecord.banner", announces: event.cue != .spoken)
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

    /// What VoiceOver reads for `banner`. A routine banner is polite: queued behind what
    /// VoiceOver is saying (low priority), never cutting it off. A new record is never
    /// queued (default priority, the replacement for a queue-announcement attribute of
    /// false): it is read when posted or not at all, cut off by the next thing VoiceOver
    /// says, so it can never wait behind speech and play during a safety alert that started
    /// after it (docs/metrics.md "New record alert"). No safety alert is announced here:
    /// those speak through `CueSpeaker` at safety priority, with their own haptics and labels.
    static func announcement(for banner: LiveBanner) -> AttributedString {
        var announcement = AttributedString(banner.accessibilityLabel)
        announcement.accessibilitySpeechAnnouncementPriority = banner.kind == .personalRecord ? .default : .low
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

    /// Shows `new` unless a more important banner appeared under a second before `now`.
    /// Returns whether it shows.
    @discardableResult
    mutating func offer(_ new: LiveBanner, at now: Date) -> Bool {
        if let banner, let shownAt, banner.kind > new.kind, now.timeIntervalSince(shownAt) < Self.precedenceWindow {
            return false
        }
        banner = new
        shownAt = now
        return true
    }

    /// Takes the banner `id` down, if it is still the one shown.
    mutating func dismiss(_ id: LiveBanner.ID) {
        guard banner?.id == id else { return }
        banner = nil
        shownAt = nil
    }
}

/// The one live banner a screen shows, and its VoiceOver announcement: the slot, plus the
/// rule that a recording's safety latch (`SessionRecorder.safetyLatched`) takes a new
/// record's banner down at once, with its pending announcement, and keeps any more away.
@MainActor
@Observable
final class LiveBannerModel {
    private(set) var slot = LiveBannerSlot()
    /// The recording's safety latch has set: no record banner shows or is announced.
    private(set) var recordsSilenced = false
    @ObservationIgnored private var announcement: Task<Void, Never>?
    @ObservationIgnored private let delay: Duration
    @ObservationIgnored private let post: @MainActor (LiveBanner) -> Void

    init(
        delay: Duration = LiveBanner.announcementDelay,
        post: @escaping @MainActor (LiveBanner) -> Void = { LiveBanner.announce($0) }
    ) {
        self.delay = delay
        self.post = post
    }

    var banner: LiveBanner? { slot.banner }

    /// Shows `banner` as `LiveBannerSlot.offer` decides, never a record's once the latch has
    /// set. One that `announces` is read to VoiceOver after `delay` if it is still showing
    /// then: a man-overboard mark or an anchor alarm in that time dismisses it
    /// (`suppressed`), as does a more important banner or the safety latch, and then nothing
    /// is announced. One already announced can still be read after an alarm that starts
    /// later; VoiceOver has no way to take it back.
    func offer(_ banner: LiveBanner) {
        if banner.kind == .personalRecord, recordsSilenced { return }
        guard slot.offer(banner, at: .now) else { return }
        announcement?.cancel()
        announcement = nil
        guard banner.announces else { return }
        announcement = Task { [weak self, delay] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled, slot.banner == banner else { return }
            // The latch checked again right before posting.
            if banner.kind == .personalRecord, recordsSilenced { return }
            post(banner)
        }
    }

    func dismiss(_ id: LiveBanner.ID) {
        guard slot.banner?.id == id else { return }
        slot.dismiss(id)
        announcement?.cancel()
        announcement = nil
    }

    /// Follows the recording's safety latch: once it sets, a record banner showing comes
    /// down with its pending announcement, and none shows again until a recording with its
    /// latch clear.
    func setRecordsSilenced(_ silenced: Bool) {
        recordsSilenced = silenced
        if silenced, let banner = slot.banner, banner.kind == .personalRecord { dismiss(banner.id) }
    }
}

/// Shows the recorder's live banners over a live screen: at the top on iPhone, the bottom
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
    /// Whether the page on screen already shows `metric`'s target badge; its banner is then
    /// left out.
    var showsTargetBadge: (LiveTargets.Metric) -> Bool = { _ in false }
    @State private var model = LiveBannerModel()

    func body(content: Content) -> some View {
        let display = UserSettings.display(for: sport)
        content
            .overlay(alignment: edge == .top ? .top : .bottom) {
                if let banner = model.banner, !suppressed {
                    DistanceAlertBanner(
                        text: banner.text, systemImage: banner.systemImage, note: banner.note,
                        identifier: banner.accessibilityIdentifier
                    )
                    .accessibilityLabel(banner.accessibilityLabel)
                    .allowsHitTesting(false)
                    .padding(edge == .top ? .top : [], 8)
                    .transition(.move(edge: edge == .top ? .top : .bottom).combined(with: .opacity))
                }
            }
            .animation(.snappy, value: model.banner)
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
                guard let id = model.banner?.id else { return }
                try? await Task.sleep(for: LiveBannerSlot.lifetime)
                if !Task.isCancelled { model.dismiss(id) }
            }
    }

    private func offer(_ banner: LiveBanner) {
        guard !suppressed else { return }
        model.offer(banner)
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
