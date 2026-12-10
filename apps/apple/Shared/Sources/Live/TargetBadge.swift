import SwiftUI
import WaterKit

/// A paddling target's state on a live metric (docs/metrics.md, "Paddling targets"): an
/// arrow or check and a word, so it reads without color. The colors are `Theme.Target`
/// roles, which differ in brightness as well as hue: High is a bright fill, Low a dark one,
/// and On target only an outline, so the steady state stays quiet.
struct TargetBadge: View {
    enum Size {
        /// The glyph alone in a small circle, for a row that has no room for the word.
        case compact
        /// The glyph and the word at caption size, for rows, cards and the watch.
        case regular
        /// Headline size, beside the iPhone's big number.
        case prominent
    }

    let zone: TargetZone
    var size: Size = .regular
    /// The watch's always-on state: the page dims and updates about once a minute, so the
    /// badge drops its fill and its word and shows a quiet outline around the glyph.
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    @ScaledMetric(relativeTo: .caption) private var compactDiameter: CGFloat = 18

    var body: some View {
        Group {
            if size == .compact || reduced {
                glyph(font: .caption, scale: .small)
                    .foregroundStyle(reduced ? AnyShapeStyle(line.opacity(0.8)) : AnyShapeStyle(text))
                    .frame(width: compactDiameter, height: compactDiameter)
                    .background {
                        if let fill, !reduced { Circle().fill(fill) }
                    }
                    .overlay {
                        if reduced || zone != .low {
                            Circle().strokeBorder(line, lineWidth: reduced ? 1.5 : edgeWidth)
                        }
                    }
            } else {
                HStack(spacing: size == .prominent ? 5 : 3) {
                    // Larger beside the iPhone's big number; at caption size the heavier
                    // weight alone, so the badge keeps the height of the text line.
                    glyph(font: font, scale: size == .prominent ? .large : .medium)
                    Text(zone.title)
                }
                .font(font)
                .foregroundStyle(text)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .padding(.horizontal, size == .prominent ? 10 : 6)
                .padding(.vertical, size == .prominent ? 4 : 2)
                .background {
                    if let fill { Capsule().fill(fill) }
                }
                .overlay {
                    if zone != .low { Capsule().strokeBorder(line, lineWidth: edgeWidth) }
                }
            }
        }
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(zone.spokenTitle)
    }

    private var reduced: Bool {
        #if DEBUG
            // UI tests can't enter always on, and inside the pages' TimelineView the
            // system's value replaces one set from outside (see `uiTestAlwaysOn`).
            if ProcessInfo.processInfo.arguments.contains("-uiTestAlwaysOn") { return true }
        #endif
        return isLuminanceReduced
    }

    private var font: Font { size == .prominent ? .headline.weight(.bold) : .caption.weight(.bold) }

    /// The arrow or check, heavier than the word so the direction reads even where the
    /// word cannot.
    private func glyph(font: Font, scale: Image.Scale) -> some View {
        Image(systemName: zone.symbolName)
            .font(font)
            .fontWeight(.black)
            .imageScale(scale)
    }

    private var fill: Color? {
        switch zone {
        case .low: Theme.Target.low
        case .inRange: nil
        case .high: Theme.Target.high
        }
    }

    private var text: Color {
        switch zone {
        case .low: Theme.Target.onLow
        case .inRange: Theme.Target.onTarget
        case .high: Theme.Target.onHigh
        }
    }

    /// The outline: High's keeps the bright fill's shape on a light background; On
    /// target has only the outline. Also the glyph's color in always on.
    private var line: Color {
        switch zone {
        case .low: Theme.Target.lowLine
        case .inRange: Theme.Target.onTarget
        case .high: Theme.Target.highLine
        }
    }

    private var edgeWidth: CGFloat { zone == .inRange ? 1.5 : 1 }
}

/// The target states' colors as sRGB hex, shared by `Theme.Target` (iPhone, light and
/// dark) and `WatchTheme.Target` (the dark values), so one unit test
/// (`TargetBadgeContrastTests`) checks both. They differ in brightness, not only in hue,
/// and use no metric hue. Contrast (WCAG 2.x):
/// - Low: white text 11:1 (light) and 5.4:1 (dark); the fill 9.9:1 on the light page,
///   3.1:1 on the dark card. Its always-on line is 9:1 on black.
/// - High: black text 13:1; the fill 10.6:1 on the dark card. In light mode a dark amber
///   edge (5.9:1 on white) holds the shape, as the fill alone is 1.6:1.
/// - On target: text and outline only, 6:1 on the light card (5.3:1 on the page), 5.9:1 on
///   the dark card, 9.5:1 on the watch's black.
enum TargetPalette {
    static let lowLight: UInt32 = 0x2B2F8F
    static let lowDark: UInt32 = 0x5559E0
    static let lowLineDark: UInt32 = 0x9EA1FF
    static let high: UInt32 = 0xFFC23D
    static let highLineLight: UInt32 = 0x8A5A00
    /// Opaque greys: the secondary label style is translucent and only 3.4:1 on white.
    static let onTargetLight: UInt32 = 0x636369
    /// About what the secondary style shows on the dark card.
    static let onTargetDark: UInt32 = 0x98989F
    static let onTargetWatch: UInt32 = 0xAEAEB2
}

extension TargetZone {
    var title: String {
        switch self {
        case .low: "Low"
        case .inRange: "On target"
        case .high: "High"
        }
    }

    var spokenTitle: String {
        switch self {
        case .low: "Below target"
        case .inRange: "On target"
        case .high: "Above target"
        }
    }

    var symbolName: String {
        switch self {
        case .low: "arrow.down"
        case .inRange: "checkmark"
        case .high: "arrow.up"
        }
    }
}
