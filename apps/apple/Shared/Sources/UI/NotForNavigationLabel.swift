import SwiftUI

/// Required on every map that shows a mark or a route, and beside every bearing (AGENTS.md,
/// "Labels"). A capsule, so it reads as a label rather than body text. `inset` is the space
/// around it, for a map overlay; 0 in a column of text.
struct NotForNavigationLabel: View {
    var inset: CGFloat = 8
    var identifier = "label.notForNavigation"

    var body: some View {
        Text("Not for navigation")
            .font(.caption2.weight(.semibold))
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.regularMaterial, in: .capsule)
            .padding(inset)
            .accessibilityIdentifier(identifier)
    }
}
