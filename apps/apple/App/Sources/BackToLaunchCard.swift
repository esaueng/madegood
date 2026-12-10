import SwiftUI

/// Bearing, distance and time back to launch on the live screen (docs/metrics.md "Back to
/// launch"), and the turnaround alert's margin when it is on, from this phone's recording or
/// the watch's mirror. Not for navigation.
///
/// Laid out like the metric cards: a colored caption over a large number with a small
/// unit. At the accessibility text sizes the layout changes instead of the text: the arrow,
/// the distance and the time home each take a row, and grow fully with the text size;
/// only the secondary lines (arrow mode, basis, footer, the "Rough" tag) stop at AX2. The
/// live screen scrolls, so a taller card stays reachable above the pinned controls.
/// VoiceOver reads it in card order as a few whole elements: the distance (with where
/// launch is relative to the course), the time home (with how rough it is), and the bearing.
struct BackToLaunchCard: View {
    let card: BackToLaunchCardModel.Card
    let display: LiveDisplay
    @ScaledMetric(relativeTo: .title) private var arrowSize = 44.0
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Back to launch")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .dynamicTypeSize(...Self.secondaryLimit)
                .accessibilityAddTraits(.isHeader)
            if let launch = card.launch {
                if launch.isAtLaunch {
                    atLaunch(launch)
                } else {
                    travelling(launch)
                }
            } else if card.isStale {
                stale
            } else {
                Label(BackToLaunchText.waiting, systemImage: "location.slash")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .dynamicTypeSize(...Self.secondaryLimit)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("launch.waiting")
            }
            Text("Straight line from where the session started. Not\u{00A0}for\u{00A0}navigation.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .dynamicTypeSize(...Self.secondaryLimit)
                .accessibilityIdentifier("launch.notForNavigation")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 20, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("live.launch")
    }

    /// Where the secondary lines stop growing. The distance, time home and bearing never do.
    private static let secondaryLimit = DynamicTypeSize.accessibility2

    /// The arrow, grown with the text, up to 72 pt.
    private var arrow: CGFloat { min(arrowSize, 72) }

    /// Within 50 m: the house and the distance, "At launch" once, no time or bearing.
    private func atLaunch(_ launch: BackToLaunchReadings) -> some View {
        HStack(alignment: .center, spacing: 14) {
            BackToLaunchArrow(readings: launch, size: arrow)
            MetricValue(
                title: BackToLaunchText.atLaunch, value: display.distance(launch.distance),
                color: Theme.Metric.distance)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(BackToLaunchText.atLaunch)
        .accessibilityValue(BackToLaunchText.spokenDistance(launch, display: display, showsDirection: true))
        .accessibilityIdentifier("launch.distance")
    }

    private func travelling(_ launch: BackToLaunchReadings) -> some View {
        let rough = BackToLaunchText.isRough(launch)
        let distance = MetricValue(
            title: "Distance", value: display.distance(launch.distance), color: Theme.Metric.distance
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Distance to launch")
        .accessibilityValue(BackToLaunchText.spokenDistance(launch, display: display, showsDirection: true))
        .accessibilityIdentifier("launch.distance")
        .accessibilitySortPriority(3)
        let time = MetricValue(
            title: "Time home", value: BackToLaunchText.timeHomeValue(launch) ?? "–",
            color: Theme.Metric.time, accessory: rough ? AnyView(RoughTag()) : nil
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Time home")
        .accessibilityValue(BackToLaunchText.spokenTimeHome(launch) ?? "")
        .accessibilityIdentifier("launch.timeHome")
        .accessibilitySortPriority(2)
        return VStack(alignment: .leading, spacing: 8) {
            if dynamicTypeSize.isAccessibilitySize {
                // One per row, so each value has the full width at its full size.
                BackToLaunchArrow(readings: launch, size: arrow)
                distance
                time
            } else {
                HStack(alignment: .center, spacing: 14) {
                    BackToLaunchArrow(readings: launch, size: arrow)
                    distance
                    time
                }
            }
            if let bearing = BackToLaunchText.bearingValue(launch) {
                bearingLine(bearing, mode: BackToLaunchText.arrowMode(launch))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Bearing")
                    .accessibilityValue(BackToLaunchText.spokenBearing(launch) ?? "")
                    .accessibilityIdentifier("launch.bearing")
                    .accessibilitySortPriority(1)
            }
            if let basis = BackToLaunchText.basis(launch) {
                // Spoken with the time home. Primary when rough, so it survives glare.
                Text(basis)
                    .font(.caption.weight(rough ? .semibold : .regular))
                    .foregroundStyle(rough ? .primary : .secondary)
                    .dynamicTypeSize(...Self.secondaryLimit)
                    .accessibilityHidden(true)
            }
            if launch.timeHome == nil {
                Text(BackToLaunchText.unknownTimeHome)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .dynamicTypeSize(...Self.secondaryLimit)
                    .accessibilityHidden(true)
            }
            // The turnaround alert's own, more cautious margin (docs/metrics.md "Turnaround
            // alert"), when it is on.
            if let turnaround = BackToLaunchText.turnaround(launch) {
                let due = launch.isTurnaroundDue == true
                Label(turnaround, systemImage: due ? "arrow.uturn.backward.circle.fill" : "timer")
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(due ? Theme.manOverboard : Color.primary)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(turnaround)
                    .accessibilityIdentifier("launch.turnaround")
            }
        }
        .accessibilityElement(children: .contain)
    }

    /// "Bearing 271° true · Arrow relative to your course", wrapping only between the two;
    /// on two lines at the accessibility sizes.
    @ViewBuilder
    private func bearingLine(_ bearing: String, mode: String?) -> some View {
        let value = Text("Bearing\u{00A0}\(bearing)").font(.subheadline.weight(.semibold).monospacedDigit())
        if let mode, dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 2) {
                value
                Text(mode).font(.caption).foregroundStyle(.secondary)
                    .dynamicTypeSize(...Self.secondaryLimit)
            }
        } else if let mode {
            Text("\(value)\(Text(" · \(mode)").font(.subheadline).foregroundStyle(.secondary))")
        } else {
            value
        }
    }

    /// A mirrored reading that stopped updating: a warning, not a status, since the
    /// direction just disappeared.
    private var stale: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label {
                Text(BackToLaunchText.stale).font(.subheadline.weight(.semibold))
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.Launch.caution)
            }
            Text(BackToLaunchText.staleReason)
                .font(.caption)
                .foregroundStyle(.secondary)
                .dynamicTypeSize(...Self.secondaryLimit)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("launch.waiting")
    }
}
