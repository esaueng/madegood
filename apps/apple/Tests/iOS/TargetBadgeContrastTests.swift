import SwiftUI
import UIKit
import XCTest

@testable import MadeGood

/// The paddling target badge's colors (`Theme.Target`, `TargetPalette`) against what they
/// sit on, in light and dark mode and on the watch: badge text needs 4.5:1 (it is caption
/// size), the fills and outlines 3:1 as graphics (WCAG 2.x). Design review TGT-3; the
/// independent review of #285 found the On target text at 3.4:1 on the light card.
@MainActor
final class TargetBadgeContrastTests: XCTestCase {
    private struct RGBA {
        var red, green, blue, alpha: Double
    }

    private func resolve(_ color: UIColor, dark: Bool) -> RGBA {
        let traits = UITraitCollection(userInterfaceStyle: dark ? .dark : .light)
        var (red, green, blue, alpha): (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
        color.resolvedColor(with: traits).getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        return RGBA(red: red, green: green, blue: blue, alpha: alpha)
    }

    private func hex(_ value: UInt32) -> UIColor {
        UIColor(
            red: CGFloat(value >> 16 & 0xFF) / 255, green: CGFloat(value >> 8 & 0xFF) / 255,
            blue: CGFloat(value & 0xFF) / 255, alpha: 1)
    }

    /// `color` drawn over the opaque `background`, as the screen shows it.
    private func over(_ color: RGBA, _ background: RGBA, opacity: Double = 1) -> RGBA {
        let alpha = color.alpha * opacity
        func mix(_ a: Double, _ b: Double) -> Double { a * alpha + b * (1 - alpha) }
        return RGBA(
            red: mix(color.red, background.red), green: mix(color.green, background.green),
            blue: mix(color.blue, background.blue), alpha: 1)
    }

    private func luminance(_ color: RGBA) -> Double {
        func linear(_ channel: Double) -> Double {
            channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(color.red) + 0.7152 * linear(color.green) + 0.0722 * linear(color.blue)
    }

    private func contrast(_ foreground: RGBA, on background: RGBA, opacity: Double = 1) -> Double {
        let (a, b) = (luminance(over(foreground, background, opacity: opacity)), luminance(background))
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    /// The backgrounds a live badge sits on: the cards and the grouped page behind the
    /// primary metric.
    private func backgrounds(dark: Bool) -> [(String, RGBA)] {
        [
            ("card", resolve(.secondarySystemGroupedBackground, dark: dark)),
            ("page", resolve(.systemGroupedBackground, dark: dark)),
        ]
    }

    func testIPhoneBadgeColorsMeetContrastInLightAndDark() {
        for dark in [false, true] {
            let mode = dark ? "dark" : "light"
            func color(_ color: Color) -> RGBA { resolve(UIColor(color), dark: dark) }
            let low = color(Theme.Target.low)
            let high = color(Theme.Target.high)
            // Text on its fill.
            XCTAssertGreaterThanOrEqual(contrast(color(Theme.Target.onLow), on: low), 4.5, "\(mode): Low text")
            XCTAssertGreaterThanOrEqual(contrast(color(Theme.Target.onHigh), on: high), 4.5, "\(mode): High text")
            for (name, background) in backgrounds(dark: dark) {
                // On target has no fill: its text and outline sit on the background.
                let onTarget = contrast(color(Theme.Target.onTarget), on: background)
                XCTAssertGreaterThanOrEqual(onTarget, 4.5, "\(mode) \(name): On target text \(onTarget):1")
                // The shapes: Low's fill, and High's edge (its bright fill alone fades on white).
                let lowFill = contrast(low, on: background)
                XCTAssertGreaterThanOrEqual(lowFill, 3, "\(mode) \(name): Low fill \(lowFill):1")
                let highEdge = contrast(color(Theme.Target.highLine), on: background)
                XCTAssertGreaterThanOrEqual(highEdge, 3, "\(mode) \(name): High edge \(highEdge):1")
            }
        }
    }

    /// The watch is always dark, on black. Always on draws the glyph alone, at 80% of its
    /// line color.
    func testWatchBadgeColorsMeetContrastOnBlack() {
        let black = RGBA(red: 0, green: 0, blue: 0, alpha: 1)
        let white = RGBA(red: 1, green: 1, blue: 1, alpha: 1)
        func color(_ value: UInt32) -> RGBA { resolve(hex(value), dark: true) }
        XCTAssertGreaterThanOrEqual(contrast(white, on: color(TargetPalette.lowDark)), 4.5, "Low text")
        XCTAssertGreaterThanOrEqual(contrast(black, on: color(TargetPalette.high)), 4.5, "High text")
        XCTAssertGreaterThanOrEqual(contrast(color(TargetPalette.onTargetWatch), on: black), 4.5, "On target text")
        XCTAssertGreaterThanOrEqual(contrast(color(TargetPalette.lowDark), on: black), 3, "Low fill")
        XCTAssertGreaterThanOrEqual(contrast(color(TargetPalette.high), on: black), 3, "High fill")
        for line in [TargetPalette.lowLineDark, TargetPalette.high, TargetPalette.onTargetWatch] {
            let ratio = contrast(color(line), on: black, opacity: 0.8)
            XCTAssertGreaterThanOrEqual(ratio, 3, "always-on glyph \(String(line, radix: 16)): \(ratio):1")
        }
    }

    /// The secondary label style the first version used fell short on the light card.
    func testSecondaryStyleFailedOnTheLightCard() {
        let card = resolve(.secondarySystemGroupedBackground, dark: false)
        XCTAssertLessThan(contrast(resolve(.secondaryLabel, dark: false), on: card), 4.5)
    }
}
