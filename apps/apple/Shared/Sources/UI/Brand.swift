import SwiftUI

/// Brand colors from the logo (assets/icon.svg). The apps' accent is AccentColor in each
/// asset catalog; these are for the few places that need the full palette.
enum Theme {
    /// The logo's mid petrol blue (#0B5470), the light-mode accent.
    static let petrol = Color(red: 0x0B / 255, green: 0x54 / 255, blue: 0x70 / 255)
    static let lagoon = Color(red: 0x23 / 255, green: 0x87 / 255, blue: 0xA6 / 255)
    /// The logo's glyph: a cool pearl white (#F4F5F2).
    static let pearl = Color(red: 0xF4 / 255, green: 0xF5 / 255, blue: 0xF2 / 255)
    static let coral = Color(red: 0xEE / 255, green: 0x7B / 255, blue: 0x57 / 255)
    /// The dark-mode accent (#4AAED4): petrol lifted for contrast on black.
    static let brightPetrol = Color(red: 0x4A / 255, green: 0xAE / 255, blue: 0xD4 / 255)

    static let deepSea = Color(red: 0x04 / 255, green: 0x24 / 255, blue: 0x3A / 255)
}

/// Color the rows as well as the space between sections. A row may still
/// supply its own background, for example a custom card or a transparent picker.
struct ThemedForm<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        #if os(watchOS)
        // Keep the system's rounded Watch rows and black background.
        Form { content }
        #else
        Form { content.listRowBackground(Theme.card) }
            .scrollContentBackground(.hidden)
            .background(Theme.canvas)
        #endif
    }
}
