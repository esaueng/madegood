import SwiftUI
import WaterKit

/// Bearing, distance and time back to where the session started (docs/metrics.md "Back to
/// launch"). Not for navigation: a straight line, which can cross land.
struct BackToLaunchPage: View {
    let recorder: SessionRecorder
    let sport: Sport

    var body: some View {
        let display = UserSettings.display(for: sport)
        ScrollView {
            VStack(spacing: 3) {
                if let readings = recorder.backToLaunch {
                    BackToLaunchArrow(readings: readings, size: 36)
                    Text(display.distance(readings.distance))
                        .font(.title2.weight(.semibold).monospacedDigit())
                        .accessibilityIdentifier("launch.distance")
                    Text(BackToLaunchText.bearing(readings))
                        .font(.footnote.weight(.semibold).monospacedDigit())
                        .foregroundStyle(Theme.brightPetrol)
                        .accessibilityIdentifier("launch.bearing")
                    Text(BackToLaunchText.timeHome(readings))
                        .font(.footnote.monospacedDigit())
                        .accessibilityIdentifier("launch.timeHome")
                    if !readings.isAtLaunch, let basis = BackToLaunchText.basis(readings) {
                        Text(basis).font(.caption2).foregroundStyle(.secondary)
                    }
                } else {
                    Image(systemName: "location.slash").font(.title2).foregroundStyle(.secondary)
                    Text("Back to launch").font(.headline)
                    Text("Waiting for a current position")
                        .font(.footnote).foregroundStyle(.secondary)
                        .accessibilityIdentifier("launch.waiting")
                }
                Text(BackToLaunchText.notForNavigation)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("launch.notForNavigation")
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            // Clear of the page dots on the right (`clearOfPageIndicator`), and centred.
            .padding(.horizontal, 10)
        }
        .accessibilityIdentifier("page.launch")
    }
}
