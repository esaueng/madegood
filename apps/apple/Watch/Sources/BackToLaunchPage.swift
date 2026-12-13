import SwiftUI
import WatchKit
import WaterKit

/// Bearing, distance and time back to where the session started (docs/metrics.md "Back to
/// launch"), and the turnaround alert's margin when it is on ("Turnaround alert"). Not for
/// navigation: a straight line, which can cross land.
///
/// Titled, so it is never taken for the man-overboard page, with "Not for navigation"
/// right under the bearing so it stays on screen at large text. VoiceOver reads the
/// distance (with where launch is relative to the boat), the bearing and the time home as
/// whole elements. In Always On the screen can be a minute old, so the arrow and bearing
/// give way to "Raise wrist for direction".
struct BackToLaunchPage: View {
    struct AlertActions {
        let headingBackReady: Bool
        let headingBack: () -> Void
        let later: () -> Void
    }

    let recorder: SessionRecorder
    let sport: Sport
    var alert: AlertActions?
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// The arrow grows with the text, as man overboard's 44 pt arrow does at the default size.
    @ScaledMetric(relativeTo: .title2) private var arrowBase = 44.0

    private var hasStartNotice: Bool { WatchStartNotice.isShowing }

    private var compactDimmed: Bool { isLuminanceReduced && hasStartNotice && alert == nil }

    var body: some View {
        let display = UserSettings.display(for: sport)
        ScrollView {
            VStack(spacing: hasStartNotice && alert == nil ? 0 : (alert == nil ? 3 : 2)) {
                if alert != nil {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.uturn.backward")
                            .accessibilityLabel("Turn back toward launch")
                            .accessibilityIdentifier("turnaround.banner")
                        Text("Turn back now")
                            .accessibilityIdentifier("launch.turnaround")
                    }
                    .foregroundStyle(Theme.coral)
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                } else if !hasStartNotice || recorder.backToLaunch == nil || isLuminanceReduced {
                    // The bearing already names Launch. Make room for the start check
                    // and its accompanying cue on the smallest display.
                    HStack(spacing: 4) {
                        Image(systemName: "house.fill").accessibilityHidden(true)
                        Text(dynamicTypeSize.isAccessibilitySize && !compactDimmed ? "Launch" : "Back to launch")
                            .accessibilityAddTraits(.isHeader)
                            .accessibilityIdentifier("launch.title")
                    }
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Theme.Launch.direction)
                    .lineLimit(1)
                }
                if let readings = recorder.backToLaunch {
                    reading(readings, display: display)
                } else {
                    Image(systemName: "location.slash").font(.title2).foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text(BackToLaunchText.waiting)
                        .font(.footnote).foregroundStyle(.secondary)
                        .accessibilityIdentifier("launch.waiting")
                    NotForNavigationLabel(inset: 0, identifier: "launch.notForNavigation")
                        .padding(.top, 2)
                }
                if alert == nil, recorder.backToLaunch == nil {
                    WatchStartNotice(sport: sport, includesCue: true, pageIsDimmed: isLuminanceReduced)
                }
                if let alert {
                    HStack(spacing: 6) {
                        Button(action: alert.headingBack) {
                            Text(BackToLaunchText.headingBack)
                                .lineLimit(2)
                                .padding(.horizontal, 5)
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .background(Theme.coral, in: .capsule)
                                .foregroundStyle(Theme.deepSea)
                        }
                        .disabled(!alert.headingBackReady)
                        .opacity(alert.headingBackReady ? 1 : 0.55)
                        .accessibilityHint("Stops the turnaround alert for this session.")
                        .accessibilityIdentifier("turnaround.headingBack")
                        Button(action: alert.later) {
                            VStack(spacing: 0) {
                                Text("Later")
                                Text("2 min").font(.caption2)
                            }
                            .frame(minWidth: 52, minHeight: 44)
                            .background(.white.opacity(0.18), in: .rect(cornerRadius: 14))
                        }
                        .accessibilityLabel("Later, in 2 minutes")
                        .accessibilityHint("Dismisses the alert for 2 minutes.")
                        .accessibilityIdentifier("turnaround.later")
                    }
                    .buttonStyle(.plain)
                    .font(.footnote.bold())
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                }
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            // Clear of the page dots on the right (`clearOfPageIndicator`), and centered.
            .padding(.horizontal, 10)
        }
        // A dimmed page cannot scroll. Restore the preferred size on wrist raise.
        .dynamicTypeSize(...(compactDimmed ? DynamicTypeSize.large : .accessibility5))
        // Reset a previously scrolled page when the alert arrives.
        .id(alert != nil)
        .accessibilityIdentifier("page.launch")
    }

    @ViewBuilder
    private func reading(_ readings: BackToLaunchReadings, display: LiveDisplay) -> some View {
        let showsDirection = BackToLaunchText.showsDirection(readings, isLuminanceReduced: isLuminanceReduced)
        let distance = Text(display.distance(readings.distance).replacingOccurrences(of: " ", with: "\u{00A0}"))
            .font(.title2.weight(.semibold).monospacedDigit())
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .accessibilityLabel(readings.isAtLaunch ? BackToLaunchText.atLaunch : "Distance to launch")
            // No direction in Always On, where the arrow is hidden.
            .accessibilityValue(
                BackToLaunchText.spokenDistance(readings, display: display, showsDirection: showsDirection)
            )
            .accessibilityIdentifier("launch.distance")
        if dynamicTypeSize.isAccessibilitySize || alert != nil || hasStartNotice {
            // Side by side at the largest sizes, so the bearing and "Not for navigation"
            // stay on the first screen.
            HStack(spacing: 4) {
                if showsDirection {
                    BackToLaunchArrow(readings: readings, size: min(arrowSize, hasStartNotice && alert == nil ? 30 : 36))
                }
                distance
            }
        } else {
            if showsDirection { BackToLaunchArrow(readings: readings, size: arrowSize) }
            distance
        }
        if readings.isAtLaunch {
            Text(BackToLaunchText.atLaunch)
                .font(.footnote.weight(.semibold))
                .accessibilityHidden(true)
        } else if !showsDirection {
            Text(hasStartNotice ? "Raise wrist" : BackToLaunchText.raiseWrist)
                .accessibilityLabel(BackToLaunchText.raiseWrist)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("launch.raiseWrist")
        } else {
            Text(BackToLaunchText.bearing(readings))
                .font(.footnote.weight(.semibold).monospacedDigit())
                .accessibilityLabel("Bearing")
                .accessibilityValue(BackToLaunchText.spokenBearing(readings) ?? "")
                .accessibilityIdentifier("launch.bearing")
        }
        // Right under the bearing, so it is on screen with it at every text size.
        NotForNavigationLabel(inset: 0, identifier: "launch.notForNavigation")
            .padding(.vertical, hasStartNotice && alert == nil ? 0 : 2)
        if alert == nil {
            WatchStartNotice(sport: sport, includesCue: true, pageIsDimmed: isLuminanceReduced)
            if let time = BackToLaunchText.timeHome(readings) {
                timeHome(time, readings: readings)
            }
            if let turnaround = BackToLaunchText.turnaround(readings) {
                Text(turnaround)
                    .font(.footnote.weight(.semibold).monospacedDigit())
                    .foregroundStyle(readings.isTurnaroundDue == true ? Theme.coral : .primary)
                    .accessibilityIdentifier("launch.turnaround")
            }
            // Spoken with the bearing; below the time home, which matters more at a glance.
            if showsDirection, let mode = BackToLaunchText.arrowMode(readings, short: true) {
                Text(mode)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            if !(isLuminanceReduced && hasStartNotice), let basis = BackToLaunchText.basis(readings) {
                let rough = BackToLaunchText.isRough(readings)
                Text(basis)
                    .font(.caption2.weight(rough ? .semibold : .regular))
                    .foregroundStyle(rough ? .primary : .secondary)
                    .accessibilityHidden(true)
            }
        }
    }

    /// "Home in ~15 min" with the "Rough" tag beside it, or under it when it doesn't fit.
    private func timeHome(_ time: String, readings: BackToLaunchReadings) -> some View {
        let text = Text(time).font(.footnote.weight(.semibold).monospacedDigit())
        return Group {
            if hasStartNotice, compactDimmed || !dynamicTypeSize.isAccessibilitySize {
                let value = BackToLaunchText.timeHomeValue(readings)
                let compact = value.flatMap { $0.hasPrefix("~") ? "Home \($0.dropFirst()) · Rough" : nil }
                Text(compact ?? time)
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            } else if BackToLaunchText.isRough(readings) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 4) {
                        text.fixedSize()
                        RoughTag()
                    }
                    VStack(spacing: 2) {
                        text
                        RoughTag()
                    }
                }
            } else {
                text
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Time home")
        .accessibilityValue(BackToLaunchText.spokenTimeHome(readings) ?? "")
        .accessibilityIdentifier("launch.timeHome")
    }

    /// Larger on bigger watches (the 49 mm Ultra has room to spare), never taller than a
    /// third of the screen.
    private var arrowSize: CGFloat {
        let screen = WKInterfaceDevice.current().screenBounds
        return min(arrowBase * max(1, screen.width / 187), screen.height / 3.4)
    }
}
