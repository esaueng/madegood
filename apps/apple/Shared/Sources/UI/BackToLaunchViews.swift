import SwiftUI

/// The turnaround alert's banner. Solid, like the distance alert's, so it stays readable over
/// numbers, in sunlight and in water lock. **Heading back**, a large button for wet hands,
/// ends the alert for the rest of the session (`TurnaroundAlert.headBack`), here or, from a
/// mirroring iPhone, on the watch. **Later**, or a tap on "Turn back", dismisses it: on the
/// recording device that also snoozes the alert for 2 min (`dismiss`), and it then repeats
/// every 2 min.
struct TurnBackBanner: View {
    /// Whether "Later" snoozes the alert (the recording device) or only hides the banner (a
    /// mirroring iPhone, where the watch keeps its own repeats).
    var snoozes: Bool
    let headingBack: () -> Void
    let dismiss: () -> Void

    var body: some View {
        VStack(spacing: 6) {
            Button(action: dismiss) {
                Label(BackToLaunchText.turnBack, systemImage: "arrow.uturn.backward")
                    .font(.headline)
                    .foregroundStyle(.black)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .frame(maxWidth: .infinity, minHeight: 28)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Turnaround alert. Turn back toward launch.")
            .accessibilityHint(laterHint)
            .accessibilityIdentifier("turnaround.banner")
            HStack(spacing: 6) {
                Button(action: headingBack) {
                    Text(BackToLaunchText.headingBack)
                        .font(.headline)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .padding(.horizontal, 10)
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .background(.black, in: .capsule)
                        .contentShape(.capsule)
                }
                .buttonStyle(.plain)
                .accessibilityHint("Stops the turnaround alert for the rest of this session.")
                .accessibilityIdentifier("turnaround.headingBack")
                Button(action: dismiss) {
                    Text(BackToLaunchText.later)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.black)
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .padding(.horizontal, 10)
                        .frame(minWidth: 56, minHeight: 48)
                        .overlay(Capsule().strokeBorder(.black, lineWidth: 2))
                        .contentShape(.capsule)
                }
                .buttonStyle(.plain)
                .accessibilityHint(laterHint)
                .accessibilityIdentifier("turnaround.later")
            }
        }
        .padding(8)
        .background(Theme.coral, in: .rect(cornerRadius: 24))
        .shadow(color: .black.opacity(0.4), radius: 6, y: 2)
        .padding(.horizontal, 8)
    }

    private var laterHint: String {
        snoozes ? "Dismisses the alert for 2 minutes." : "Hides the banner."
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
