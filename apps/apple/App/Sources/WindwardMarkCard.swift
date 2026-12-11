import SwiftUI

/// The watch's windward mark on the iPhone's live screen (docs/metrics.md "Windward mark and
/// laylines"): distance, bearing (always degrees true), and time and VMG to the mark. The
/// laylines are on the watch only (a note says so): the iPhone cannot tell by its own clock
/// when the watch's hold on the user's wind ends. Shown only while the watch mirrors a mark;
/// the mark is pinged and cleared on the watch. Not for navigation.
///
/// Laid out like the back to launch card: at the accessibility sizes each value takes a row
/// and grows fully; only secondary lines stop at AX2. VoiceOver reads the distance (with
/// where the mark is relative to the course), the time and VMG, and the bearing as whole
/// elements.
struct WindwardMarkCard: View {
    let card: BackToLaunchCardModel.Card
    let display: LiveDisplay
    @ScaledMetric(relativeTo: .title) private var arrowSize = 40.0
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private static let secondaryLimit = DynamicTypeSize.accessibility2

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(WindwardMarkText.title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .dynamicTypeSize(...Self.secondaryLimit)
                .accessibilityAddTraits(.isHeader)
            if let mark = card.mark {
                readings(mark)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Label {
                        Text(WindwardMarkText.stale).font(.subheadline.weight(.semibold))
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.Launch.caution)
                    }
                    Text(WindwardMarkText.staleReason)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .dynamicTypeSize(...Self.secondaryLimit)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("mark.stale")
            }
            Text("From the mark pinged on the watch. Not\u{00A0}for\u{00A0}navigation.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .dynamicTypeSize(...Self.secondaryLimit)
                .accessibilityIdentifier("mark.notForNavigation")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 20, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("live.mark")
    }

    private var arrow: CGFloat { min(arrowSize, 64) }

    private func readings(_ mark: WindwardMarkReadings) -> some View {
        let distance = MetricValue(
            title: mark.atMark ? WindwardMarkText.atMark : "Distance", value: display.distance(mark.distance),
            color: Theme.Metric.distance
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Distance to mark")
        .accessibilityValue(WindwardMarkText.spokenDistance(mark, display: display, showsDirection: true))
        .accessibilityIdentifier("mark.distance")
        let time = MetricValue(
            title: "To mark", value: WindwardMarkText.timeValue(mark) ?? "–", color: Theme.Metric.time
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Time to mark")
        .accessibilityValue(WindwardMarkText.spokenTime(mark))
        .accessibilityIdentifier("mark.time")
        let vmg = MetricValue(
            title: "VMG to mark", value: WindwardMarkText.vmcValue(mark, display: display) ?? "–",
            color: Theme.Metric.speed
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("VMG to mark")
        .accessibilityValue(WindwardMarkText.vmcValue(mark, display: display) ?? "Unavailable")
        .accessibilityIdentifier("mark.vmg")
        return VStack(alignment: .leading, spacing: 8) {
            if dynamicTypeSize.isAccessibilitySize {
                MarkCardArrow(readings: mark, size: arrow)
                distance
                time
                vmg
            } else {
                // One row where it fits; else the arrow and distance over time and VMG.
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .center, spacing: 14) {
                        MarkCardArrow(readings: mark, size: arrow)
                        distance
                        time
                        vmg
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .center, spacing: 14) {
                            MarkCardArrow(readings: mark, size: arrow)
                            distance
                        }
                        HStack(alignment: .top, spacing: 14) {
                            time
                            vmg
                        }
                    }
                }
            }
            if let bearing = WindwardMarkText.bearingValue(mark) {
                Text("Bearing\u{00A0}\(bearing)")
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .accessibilityLabel("Bearing")
                    .accessibilityValue(WindwardMarkText.spokenBearing(mark) ?? "")
                    .accessibilityIdentifier("mark.bearing")
                if let mode = WindwardMarkText.arrowMode(mark) {
                    Text(mode).font(.caption).foregroundStyle(.secondary)
                        .dynamicTypeSize(...Self.secondaryLimit)
                        .accessibilityHidden(true)
                }
            }
            if !mark.atMark {
                Label(WindwardMarkText.laylinesOnWatch, systemImage: "applewatch")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .dynamicTypeSize(...Self.secondaryLimit)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("mark.laylinesOnWatch")
            }
        }
        .accessibilityElement(children: .contain)
    }
}

/// The arrow toward the mark, or the flag at it, in back to launch's direction color.
private struct MarkCardArrow: View {
    let readings: WindwardMarkReadings
    var size: CGFloat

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
