import SwiftUI
import WatchKit
import WaterKit

/// Sailing: the windward mark (docs/metrics.md "Windward mark and laylines"). Ping it as you
/// pass it, as the start line's ends; then distance, bearing (always degrees true), time and
/// VMG to it, and where the boat is relative to the laylines, or why there is no layline.
/// Not for navigation.
///
/// Pinging a first mark needs no question. Pinging again (which moves the mark) and clearing
/// it each ask first, with the wet-hands layout of the other confirmations: the safe choice
/// lands where the opening button was. As back to launch, Always On hides the arrow and the
/// bearing, which could be a minute old.
///
/// The laylines need the user to say roughly where the wind is from: a good ping asks
/// (`WindPicker`), and the wind button under the layline asks again any time. The question
/// takes this page's place rather than covering the session, so a swipe still reaches the
/// controls' MOB button, and it is never shown while man overboard is active.
struct WindwardMarkPage: View {
    let recorder: SessionRecorder
    let sport: Sport
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .title2) private var arrowBase = 40.0
    @Environment(\.inlineCue) private var cue
    @State private var question: Question?
    @State private var pingSpan: ClosedRange<CGFloat>?
    @State private var clearSpan: ClosedRange<CGFloat>?

    struct Question: Identifiable {
        enum Kind { case moveMark, clearMark }
        let kind: Kind
        let opener: ClosedRange<CGFloat>?
        var id: Kind { kind }
    }

    var body: some View {
        if let prompt = recorder.windPrompt, !ManOverboard.shared.isActive {
            WindPicker(
                sport: sport, suggested: prompt.suggested, hasSetting: recorder.markStatus.windSetting != nil,
                onSet: { recorder.setWind($0) }, onSkip: { recorder.skipWind() }
            )
            .id(prompt.id)
        } else {
            markPage
        }
    }

    private var markPage: some View {
        let display = UserSettings.display(for: sport)
        let status = recorder.markStatus
        return ScrollView {
            VStack(spacing: 3) {
                Label(
                    dynamicTypeSize.isAccessibilitySize ? "Mark" : WindwardMarkText.title,
                    systemImage: "flag.checkered"
                )
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Theme.Launch.direction)
                .lineLimit(1)
                .accessibilityLabel(WindwardMarkText.title)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("mark.title")
                if status.hasMark {
                    // Checked against the clock as it draws: never a cached layline past the hold.
                    if let readings = recorder.windwardMark(at: .now) {
                        reading(readings, display: display)
                    } else {
                        Text(WindwardMarkText.waiting)
                            .font(.footnote).foregroundStyle(.secondary)
                            .accessibilityIdentifier("mark.waiting")
                        NotForNavigationLabel(inset: 0, identifier: "mark.notForNavigation", wraps: dynamicTypeSize.isAccessibilitySize)
                    }
                } else {
                    if !WatchStartNotice.isShowing {
                        Text(WindwardMarkText.empty)
                            .font(.footnote).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("mark.empty")
                    }
                    NotForNavigationLabel(inset: 0, identifier: "mark.notForNavigation", wraps: dynamicTypeSize.isAccessibilitySize)
                }
                WatchStartNotice(sport: sport, pageIsDimmed: isLuminanceReduced)
                if status.pingFailed {
                    Text(WindwardMarkText.pingFailed)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Theme.coral)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("mark.pingFailed")
                }
                buttons(status)
                    .padding(.top, 4)
                if let cue { cue.card }
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 10)
        }
        .accessibilityIdentifier("page.mark")
        .watchConfirmation(item: $question) { question in
            switch question.kind {
            case .moveMark:
                WatchConfirmation(
                    symbol: "flag.checkered", title: "Move the mark here?",
                    message: "The mark moves to where you are now.",
                    confirm: .init(title: "Move Mark", id: "mark.moveConfirm"),
                    keep: .init(title: "Keep Mark", id: "mark.moveKeep"),
                    opener: question.opener,
                    onConfirm: {
                        self.question = nil
                        recorder.pingMark()
                    }, onKeep: { self.question = nil })
            case .clearMark:
                WatchConfirmation(
                    symbol: "flag.slash", title: "Clear the mark?",
                    message: "Distance, VMG and laylines to it stop.",
                    confirm: .init(title: "Clear Mark", id: "mark.clearConfirm"),
                    keep: .init(title: "Keep Mark", id: "mark.clearKeep"),
                    opener: question.opener,
                    onConfirm: {
                        self.question = nil
                        recorder.clearMark()
                    }, onKeep: { self.question = nil })
            }
        }
    }

    @ViewBuilder
    private func reading(_ readings: WindwardMarkReadings, display: LiveDisplay) -> some View {
        let showsDirection = WindwardMarkText.showsDirection(readings, isLuminanceReduced: isLuminanceReduced)
        let distance = Text(display.distance(readings.distance).replacingOccurrences(of: " ", with: "\u{00A0}"))
            .font(.title2.weight(.semibold).monospacedDigit())
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .accessibilityLabel("Distance to mark")
            .accessibilityValue(
                WindwardMarkText.spokenDistance(readings, display: display, showsDirection: showsDirection)
            )
            .accessibilityIdentifier("mark.distance")
        if dynamicTypeSize.isAccessibilitySize {
            HStack(spacing: 4) {
                if showsDirection { MarkArrow(readings: readings, size: min(arrowSize, 32)) }
                distance
            }
        } else {
            if showsDirection { MarkArrow(readings: readings, size: arrowSize) }
            distance
        }
        if readings.atMark {
            Text(WindwardMarkText.atMark)
                .font(.footnote.weight(.semibold))
                .accessibilityHidden(true)
        } else if !showsDirection {
            Text(WindwardMarkText.raiseWrist)
                .font(.footnote).foregroundStyle(.secondary)
                .accessibilityIdentifier("mark.raiseWrist")
        } else {
            Text(WindwardMarkText.bearing(readings))
                .font(.footnote.weight(.semibold).monospacedDigit())
                .accessibilityLabel("Bearing")
                .accessibilityValue(WindwardMarkText.spokenBearing(readings) ?? "")
                .accessibilityIdentifier("mark.bearing")
        }
        // Right under the bearing, so it is on screen with it at every text size.
        NotForNavigationLabel(inset: 0, identifier: "mark.notForNavigation", wraps: dynamicTypeSize.isAccessibilitySize)
            .padding(.vertical, 2)
        laylineBlock(readings)
        // One tap from the reason when the laylines need the wind; any time to change it.
        Button {
            recorder.askWind()
        } label: {
            Label(WindDirection.label(of: recorder.markStatus.windSetting), systemImage: "wind")
                .font(.footnote.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 36)
        }
        .accessibilityLabel(recorder.markStatus.windSetting == nil ? "Set wind" : "Wind direction")
        .accessibilityValue(
            recorder.markStatus.windSetting.map { WindDirection.spoken(at: WindDirection.index(of: $0)) } ?? ""
        )
        .accessibilityHint("Says where the wind is from, for the laylines")
        .accessibilityIdentifier("mark.setWind")
        HStack(alignment: .top, spacing: 8) {
            value(
                "To mark", WindwardMarkText.timeValue(readings) ?? "–", id: "mark.time",
                spoken: WindwardMarkText.spokenTime(readings))
            value(
                "VMG", WindwardMarkText.vmcValue(readings, display: display) ?? "–", id: "mark.vmg",
                spoken: WindwardMarkText.vmcValue(readings, display: display).map { "\($0) toward the mark" }
                    ?? "Unavailable", label: "VMG to mark")
        }
        if showsDirection, let mode = WindwardMarkText.arrowMode(readings, short: true) {
            Text(mode).font(.caption2).foregroundStyle(.secondary).accessibilityHidden(true)
        }
    }

    private func laylineBlock(_ readings: WindwardMarkReadings) -> some View {
        let reached: Bool = if case .reached = readings.laylineStatus { true } else { false }
        return VStack(spacing: 0) {
            Text(WindwardMarkText.laylineTitle(readings))
                .font(.footnote.weight(.bold))
                .foregroundStyle(reached ? Theme.brightPetrol : .primary)
            if let detail = WindwardMarkText.laylineDetail(readings) {
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let angle = WindwardMarkText.tackAngle(readings) {
                Text(angle).font(.caption2).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Layline")
        .accessibilityValue(WindwardMarkText.spokenLayline(readings))
        .accessibilityIdentifier("mark.layline")
    }

    private func value(_ title: String, _ text: String, id: String, spoken: String, label: String? = nil)
        -> some View
    {
        VStack(spacing: 0) {
            Text(title).font(.caption2).foregroundStyle(.secondary)
            Text(text.replacingOccurrences(of: " ", with: "\u{00A0}"))
                .font(.body.weight(.semibold).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label ?? title)
        .accessibilityValue(spoken)
        .accessibilityIdentifier(id)
    }

    @ViewBuilder
    private func buttons(_ status: WindwardMarkStatus) -> some View {
        if status.isPinging {
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text(WindwardMarkText.pinging)
            }
            .font(.footnote.weight(.semibold))
            .frame(maxWidth: .infinity, minHeight: 44)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("mark.pinging")
        } else if status.hasMark {
            // Each asks first: a wave or a sleeve must not move or lose the mark.
            Button {
                question = Question(kind: .moveMark, opener: pingSpan)
            } label: {
                Label("Ping Again", systemImage: "flag.checkered")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .accessibilityLabel("Ping the mark again")
            .accessibilityIdentifier("mark.ping")
            .reportsOpenerSpan($pingSpan)
            Button(role: .destructive) {
                question = Question(kind: .clearMark, opener: clearSpan)
            } label: {
                Text("Clear Mark").frame(maxWidth: .infinity, minHeight: 44)
            }
            .accessibilityIdentifier("mark.clear")
            .reportsOpenerSpan($clearSpan)
        } else {
            Button {
                recorder.pingMark()
            } label: {
                Label(WindwardMarkText.ping, systemImage: "flag.checkered")
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .tint(Theme.petrol)
            .accessibilityIdentifier("mark.ping")
        }
    }

    /// Larger on bigger watches, never taller than a quarter of the screen.
    private var arrowSize: CGFloat {
        let screen = WKInterfaceDevice.current().screenBounds
        return min(arrowBase * max(1, screen.width / 187), screen.height / 4)
    }
}

/// The arrow toward the mark, or the flag at it. Hidden from VoiceOver: the distance element
/// says where the mark is.
struct MarkArrow: View {
    let readings: WindwardMarkReadings
    var size: CGFloat = 40

    var body: some View {
        Group {
            if let arrow = readings.arrow, readings.bearing != nil {
                Image(systemName: "location.north.fill").rotationEffect(.degrees(arrow))
            } else {
                Image(systemName: "flag.checkered")
            }
        }
        .font(.system(size: size))
        .foregroundStyle(Theme.Launch.direction)
        .frame(width: size * 1.1, height: size * 1.1)
        .accessibilityHidden(true)
    }
}

/// Where is the wind from? 16 compass points on the Digital Crown, which works with wet
/// hands and under Water Lock, or the big arrows either side. It opens on `suggested`, or on
/// nothing, so a first choice is the user's, not a default. Skip (Clear Wind when there is a
/// setting) leaves no wind: the mark's readings work without it, the laylines do not. The
/// crown's detents play no haptic: every haptic goes through `HapticGate`.
struct WindPicker: View {
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    let sport: Sport
    let hasSetting: Bool
    let onSet: (Double) -> Void
    let onSkip: () -> Void
    @Environment(\.inlineCue) private var cue
    @State private var headerHeight: CGFloat = 0
    @State private var index: Int?
    @State private var crown = 0.0
    @FocusState private var crownFocused: Bool

    init(
        sport: Sport, suggested: Double?, hasSetting: Bool, onSet: @escaping (Double) -> Void, onSkip: @escaping () -> Void
    ) {
        self.sport = sport
        self.hasSetting = hasSetting
        self.onSet = onSet
        self.onSkip = onSkip
        _index = State(initialValue: suggested.map { WindDirection.index(of: $0) })
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 4) {
                // Keep the controls under the same finger when the start check clears.
                // Each new prompt has its own identity and measures its own header.
                Group {
                    if WatchStartNotice.isShowing {
                        WatchStartNotice(sport: sport, pageIsDimmed: isLuminanceReduced)
                    } else {
                        Text("Wind from")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .accessibilityAddTraits(.isHeader)
                    }
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    headerHeight = max(headerHeight, height)
                }
                .frame(minHeight: headerHeight)
                HStack(spacing: 2) {
                    arrow("chevron.left", by: -1, id: "wind.previous", label: "Turn left")
                    VStack(spacing: 0) {
                        Text(index.map { WindDirection.names[$0] } ?? (WatchStartNotice.isShowing ? "Wind" : "–"))
                            .font(.system(index == nil ? .headline : .title2, design: .rounded).weight(.bold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.6)
                        Text(
                            index.map { "\(Int(WindDirection.degrees(at: $0).rounded()))°\u{00A0}true" }
                                ?? "Turn Crown"
                        )
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .lineLimit(index == nil ? 2 : 1)
                        .minimumScaleFactor(0.7)
                    }
                    .frame(maxWidth: .infinity)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Wind from")
                    .accessibilityValue(index.map { WindDirection.spoken(at: $0) } ?? "Not set")
                    .accessibilityAdjustableAction { direction in
                        step(direction == .increment ? 1 : -1)
                    }
                    .accessibilityIdentifier("wind.value")
                    arrow("chevron.right", by: 1, id: "wind.next", label: "Turn right")
                }
                HStack(spacing: 6) {
                    Button {
                        if let index { onSet(WindDirection.degrees(at: index)) }
                    } label: {
                        Text("Set")
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(Theme.petrol, in: .capsule)
                    }
                    .disabled(index == nil)
                    .opacity(index == nil ? 0.55 : 1)
                    .accessibilityLabel("Set Wind")
                    .accessibilityIdentifier("wind.set")
                    Button(action: onSkip) {
                        Text(hasSetting ? "Clear" : "Skip")
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(.white.opacity(0.18), in: .capsule)
                    }
                    .accessibilityLabel(hasSetting ? "Clear Wind" : "Skip")
                    .accessibilityHint("No laylines until you set the wind. Mark readings work without it")
                    .accessibilityIdentifier("wind.skip")
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.pearl)
                .font(.headline)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                if let cue { cue.card }
            }
            .padding(.horizontal, 6)
        }
        .focusable()
        .focused($crownFocused)
        .digitalCrownRotation(
            $crown, from: -10_000, through: 10_000, by: 1, sensitivity: .low, isContinuous: false,
            isHapticFeedbackEnabled: false
        )
        .onAppear { crownFocused = true }
        .onChange(of: crown) { old, new in
            let delta = Int((new - old).rounded())
            if delta != 0 { step(delta) }
        }
        .accessibilityIdentifier("page.windPicker")
    }

    private func arrow(_ symbol: String, by delta: Int, id: String, label: String) -> some View {
        Button {
            step(delta)
        } label: {
            Image(systemName: symbol)
                .font(.title3.weight(.bold))
                .frame(width: 44, height: 44)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
    }

    /// From nothing, the first step lands on north (clockwise) or north-northwest.
    private func step(_ delta: Int) {
        let count = WindDirection.names.count
        guard let current = index else {
            index = delta > 0 ? 0 : count - 1
            return
        }
        index = ((current + delta) % count + count) % count
    }
}
