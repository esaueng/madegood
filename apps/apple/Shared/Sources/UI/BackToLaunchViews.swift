import SwiftUI

/// The turnaround alert's banner. Solid, like the distance alert's, so it stays readable over
/// numbers, in sunlight and in water lock. A tap dismisses it: on the recording device that
/// also stops the repeats (`dismiss`).
struct TurnBackBanner: View {
    /// Whether a tap stops the repeats (the recording device) or only hides the banner (a
    /// mirroring iPhone).
    var stopsRepeats: Bool
    let dismiss: () -> Void

    var body: some View {
        Button(action: dismiss) {
            Label(BackToLaunchText.turnBack, systemImage: "arrow.uturn.backward")
                .font(.headline)
                .foregroundStyle(.black)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Theme.coral, in: .capsule)
                .shadow(color: .black.opacity(0.4), radius: 6, y: 2)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Turnaround alert. Turn back toward launch.")
        .accessibilityHint(stopsRepeats ? "Dismisses the alert and stops its repeats." : "Hides the banner.")
        .accessibilityIdentifier("turnaround.banner")
    }
}

/// The arrow toward launch, or the house at launch, in back to launch's color role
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
/// rests on color alone. Spoken as part of the time (`BackToLaunchText.spokenTimeHome`).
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
