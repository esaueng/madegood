import SwiftUI

extension Theme {
    /// One color per kind of metric, as on the iPhone (App/Sources/Theme.swift): its
    /// dark-mode values, since the watch is always dark.
    enum Metric {
        static let distance = hex(0x4AAED4)
        static let time = hex(0x3CC2B1)
        static let speed = hex(0xEE7B57)
        static let heartRate = hex(0xFF6B70)
    }

    /// A paddling target's state, as on the iPhone (App/Sources/Theme.swift, which has the
    /// contrast figures): its dark-mode values. High is bright amber with black text, Low
    /// deep indigo with white text, On target an outline with no fill.
    enum Target {
        static let low = hex(0x5559E0)
        static let onLow = Color.white
        /// Low's outline and glyph without a fill (always on).
        static let lowLine = hex(0x9EA1FF)
        static let high = hex(0xFFC23D)
        static let onHigh = Color.black
        static let highLine = hex(0xFFC23D)
        static let onTarget = Color.secondary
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
