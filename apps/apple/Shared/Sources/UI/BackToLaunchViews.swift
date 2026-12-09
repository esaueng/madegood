import SwiftUI

/// The turnaround alert's banner. Solid, like the distance alert's, so it stays readable
/// over numbers, in sunlight and in water lock.
struct TurnBackBanner: View {
    var body: some View {
        Label(BackToLaunchText.turnBack, systemImage: "arrow.uturn.backward")
            .font(.headline)
            .foregroundStyle(.black)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(Theme.coral, in: .capsule)
            .shadow(color: .black.opacity(0.4), radius: 6, y: 2)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Turnaround alert. Turn back toward launch.")
            .accessibilityIdentifier("turnaround.banner")
    }
}

/// The arrow toward launch, or a dot at launch.
struct BackToLaunchArrow: View {
    let readings: BackToLaunchReadings
    var size: CGFloat = 40

    var body: some View {
        Group {
            if let arrow = readings.arrow, let bearing = readings.bearing {
                Image(systemName: "location.north.fill")
                    .rotationEffect(.degrees(arrow))
                    .accessibilityLabel("Launch, bearing \(Int(bearing.rounded()) % 360) degrees true")
            } else {
                Image(systemName: "house.fill")
                    .accessibilityLabel("At launch")
            }
        }
        .font(.system(size: size))
        .foregroundStyle(Theme.brightPetrol)
    }
}
