import SwiftUI

/// The arrow toward launch, or the house at launch, in back to launch's colour role
/// (`Theme.Launch.direction`). Hidden from VoiceOver: the distance element says where
/// launch is (`BackToLaunchText.spokenDistance`).
struct BackToLaunchArrow: View {
    let readings: BackToLaunchReadings
    var size: CGFloat = 40

    var body: some View {
        Group {
            if let arrow = readings.arrow, readings.bearing != nil {
                Image(systemName: "location.north.fill")
                    .rotationEffect(.degrees(arrow))
            } else {
                Image(systemName: "house.fill")
            }
        }
        .font(.system(size: size))
        .foregroundStyle(Theme.Launch.direction)
        // Square, so turning it never moves the text around it.
        .frame(width: size * 1.1, height: size * 1.1)
        .accessibilityHidden(true)
    }
}

/// "Rough" beside a rough time home: a word in a capsule, so it survives glare and never
/// rests on colour alone. Spoken as part of the time (`BackToLaunchText.spokenTimeHome`).
struct RoughTag: View {
    var body: some View {
        Text(BackToLaunchText.rough)
            .font(.caption.weight(.bold))
            .foregroundStyle(Theme.Launch.onCaution)
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(Theme.Launch.caution, in: .capsule)
            .fixedSize()
            // A label beside the time home's caption: it stops growing at AX2 so it stays
            // beside "Time home" rather than wrapping it.
            .dynamicTypeSize(...DynamicTypeSize.accessibility2)
            .accessibilityHidden(true)
    }
}
