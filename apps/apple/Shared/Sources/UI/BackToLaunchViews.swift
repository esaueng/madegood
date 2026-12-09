import SwiftUI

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
