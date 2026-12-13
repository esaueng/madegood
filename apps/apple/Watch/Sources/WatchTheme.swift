import SwiftUI

// Back to launch's color roles, kept apart from the metric and target roles.
extension Theme {
    /// Back to launch, as on the iPhone (App/Sources/Theme.swift): its dark-mode values.
    enum Launch {
        static let direction = hex(0x4AAED4)
        static let caution = hex(0xFF9F0A)
        static let onCaution = Color.black
    }
}

extension Theme {
    /// Countdown and start-line warnings on the card and canvas.
    static let startWarning = hex(0xFFB449)
    static let startWarningFill = startWarning

    /// One color per kind of metric, as on the iPhone (App/Sources/Theme.swift): its
    /// dark-mode values, since the watch is always dark.
    enum Metric {
        static let distance = hex(0x4AAED4)
        static let time = hex(0x3CC2B1)
        static let speed = hex(0xEE7B57)
        static let heartRate = hex(0xFF6B70)
    }

    /// A paddling target's state, as on the iPhone: the dark-mode values of `TargetPalette`
    /// (TargetBadge.swift, with the contrast figures). High is bright amber with black
    /// text, Low deep indigo with white text, On target an outline with no fill.
    enum Target {
        static let low = hex(TargetPalette.lowDark)
        static let onLow = Color.white
        /// Low's outline and glyph without a fill (always on).
        static let lowLine = hex(TargetPalette.lowLineDark)
        static let high = hex(TargetPalette.high)
        static let onHigh = Color.black
        static let highLine = hex(TargetPalette.high)
        static let onTarget = hex(TargetPalette.onTargetWatch)
    }

    /// The fill behind white man-overboard text: deep enough for 4.5:1, where system red
    /// gives about 3.4:1. The dark value of the iPhone's destructive red (ConfirmationCard).
    static let manOverboard = hex(0xD7261E)

    fileprivate static func hex(_ value: UInt32) -> Color {
        Color(
            red: Double(value >> 16 & 0xFF) / 255, green: Double(value >> 8 & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255)
    }
}
