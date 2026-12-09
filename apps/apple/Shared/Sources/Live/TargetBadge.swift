import SwiftUI
import WaterKit

/// A paddling target's state on a live metric (docs/metrics.md, "Paddling targets"): a word
/// and an arrow on a solid fill, so it reads without color and at any text size. White text
/// on each fill keeps at least 4.5:1 contrast, in light and dark mode and on the watch.
struct TargetBadge: View {
    let zone: TargetZone

    var body: some View {
        Label(zone.title, systemImage: zone.symbolName)
            .labelStyle(.titleAndIcon)
            .font(.caption.weight(.bold))
            .foregroundStyle(.white)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(zone.fill, in: .capsule)
            .fixedSize()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(zone.spokenTitle)
    }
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

    fileprivate var fill: Color {
        switch self {
        case .low: Color(red: 0x0A / 255, green: 0x5F / 255, blue: 0xB4 / 255)
        case .inRange: Color(red: 0x1E / 255, green: 0x7B / 255, blue: 0x3C / 255)
        case .high: Color(red: 0xB5 / 255, green: 0x48 / 255, blue: 0x2A / 255)
        }
    }
}
