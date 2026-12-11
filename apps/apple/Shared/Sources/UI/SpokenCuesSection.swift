import SwiftUI
import WaterKit

/// The sport's spoken-cue triggers (docs/metrics.md, "Spoken cues"), in `AlertsAndCuesForm`.
struct SpokenCuesSection: View {
    let sport: Sport
    @State private var store = SettingsStore.shared
    /// The last sample could not play (a countdown, man overboard or the anchor alarm owns
    /// the audio, or water lock mutes the watch speaker).
    @State private var sampleBlocked = false

    var body: some View {
        let settings = store[sport]
        let noDistanceAlert = settings.distanceAlert == nil
        let controller = SessionController.shared
        let canSample = Self.canPlaySample(
            recorder: controller.recorder.state, countingDown: controller.countdown != nil)
        Section {
            Toggle("On each lap", isOn: store.binding(sport, \.spokenCues.onLap))
                .accessibilityIdentifier("sportSettings.speakLaps")
            // Without a distance alert this cue never fires: say so on the row, and keep the
            // stored value for when an alert is set.
            Toggle(isOn: store.binding(sport, \.spokenCues.onDistanceAlert)) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("At each distance alert")
                    if noDistanceAlert {
                        Text("\(Image(systemName: "exclamationmark.circle")) Set a distance alert first")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("sportSettings.speakDistanceAlertsNeedsAlert")
                    }
                }
            }
            .disabled(noDistanceAlert)
            .accessibilityIdentifier("sportSettings.speakDistanceAlerts")
            Picker("On a timer", selection: store.binding(sport, \.spokenCues.everyMinutes)) {
                ForEach(SpokenCueSettings.intervalChoices, id: \.self) { minutes in
                    Text(Self.timerText(minutes)).tag(minutes)
                }
            }
            .accessibilityIdentifier("sportSettings.speakEvery")
            Button {
                let sample = SpokenCue.sample(
                    sport: sport, runCallouts: settings.spokenCues.runCallouts,
                    speedUnit: settings.resolvedSpeedUnit(for: sport),
                    distanceUnit: settings.resolvedDistanceUnit(for: sport))
                sampleBlocked = !CueSpeaker.shared.speak(sample)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Label("Play a sample cue", systemImage: "speaker.wave.2")
                    if !canSample {
                        Text("Available when not recording")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else if sampleBlocked {
                        Text("Can't play right now")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            // A made-up lap must never cut off a live cue.
            .disabled(!canSample)
            .accessibilityIdentifier("sportSettings.playCueSample")
        } header: {
            Text("Spoken cues")
        } footer: {
            Text(footer(on: settings.hasActiveSpokenCues))
        }
    }

    /// Whether "Play a sample cue" may speak: not while this device records or counts
    /// down to a session, so a sample never cuts off a live cue.
    static func canPlaySample(recorder: SessionRecorder.State, countingDown: Bool) -> Bool {
        recorder == .idle && !countingDown
    }

    /// "Off", "Every minute", "Every 5 min".
    static func timerText(_ minutes: Int) -> String {
        switch minutes {
        case 0: "Off"
        case 1: "Every minute"
        default: "Every \(minutes) min"
        }
    }

    /// What the cues say and where they play; it reads as an offer while every cue is off.
    private func footer(on: Bool) -> String {
        let says =
            switch sport {
            case .kayak, .canoe, .sup: "distance, speed and stroke rate"
            case .sailing: "distance, speed and VMG"
            case .windsurfing: "distance, speed and 10 s best"
            case .motorboating: "trip distance and speed"
            }
        let what = on ? "Says \(says)." : "Hear your \(says)."
        #if os(watchOS)
            return "\(what) Water lock mutes the watch speaker; AirPods still get cues."
        #else
            return "\(what) Plays through AirPods or the speaker, even in Silent mode."
        #endif
    }
}

/// Windsurfing run callouts (docs/metrics.md, "Run callouts"), in `AlertsAndCuesForm`. The
/// footer names the planing speed rather than a rounded figure, which could sit just above a
/// top speed that counts (5 m/s is 9.719 kn, shown as 9.7 kn).
struct RunCalloutsSection: View {
    let sport: Sport
    @State private var store = SettingsStore.shared

    var body: some View {
        Section {
            Toggle("Run callouts", isOn: store.binding(sport, \.spokenCues.runCallouts))
                .accessibilityIdentifier("sportSettings.runCallouts")
        } footer: {
            Text(
                "At the end of each run of 10 s or more that reaches your planing speed: a tap, then its top speed and your 10 s best. A new best gets a different tap. Planing speed is set on the \(sport.displayName) page."
            )
        }
    }
}

/// The new personal record alert (docs/metrics.md "Personal records"), in `AlertsAndCuesForm`.
struct PersonalRecordAlertSection: View {
    let sport: Sport
    @State private var store = SettingsStore.shared

    var body: some View {
        Section {
            Toggle("New personal best", isOn: store.binding(sport, \.recordAlert))
                .accessibilityIdentifier("sportSettings.recordAlert")
        } footer: {
            Text(Self.footer(sport: sport))
        }
    }

    /// What can be beaten live, and what makes it speak.
    static func footer(sport: Sport) -> String {
        let records =
            switch sport {
            case .kayak, .canoe, .sup: "your fastest 500 m, 1 km or 5 km, or your longest or farthest session"
            case .windsurfing: "a speed record or your longest or farthest session"
            case .sailing, .motorboating: "your longest or farthest session"
            }
        return "On Apple Watch, a tap and a banner when you beat \(records). Not spoken, and silent for the rest of the session after man overboard or Turn back. Personal bests from your iPhone's History, not certified."
    }
}
