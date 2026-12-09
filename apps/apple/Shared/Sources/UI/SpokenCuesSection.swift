import SwiftUI
import WaterKit

/// The sport's spoken-cue triggers (docs/metrics.md, "Spoken cues"), in `SportSettingsForm`.
struct SpokenCuesSection: View {
    let sport: Sport
    @State private var store = SettingsStore.shared

    var body: some View {
        let settings = store[sport]
        Section {
            Toggle("On each lap", isOn: store.binding(sport, \.spokenCues.onLap))
                .accessibilityIdentifier("sportSettings.speakLaps")
            Toggle("At each distance alert", isOn: store.binding(sport, \.spokenCues.onDistanceAlert))
                .accessibilityIdentifier("sportSettings.speakDistanceAlerts")
            Picker("Every", selection: store.binding(sport, \.spokenCues.everyMinutes)) {
                ForEach(SpokenCueSettings.intervalChoices, id: \.self) { minutes in
                    Text(minutes == 0 ? "Off" : "\(minutes) min").tag(minutes)
                }
            }
            .accessibilityIdentifier("sportSettings.speakEvery")
        } header: {
            Text("Spoken cues")
        } footer: {
            Text(footer(settings))
        }
    }

    private func footer(_ settings: SportSettings) -> String {
        let says =
            switch sport {
            case .kayak, .canoe, .sup: "distance, speed and stroke rate"
            case .sailing: "distance, speed and, once there is a wind estimate, VMG"
            case .windsurfing: "distance, speed and your 10 s best"
            case .motorboating: "trip distance and speed"
            }
        #if os(watchOS)
            let route = "through AirPods or the watch speaker (not while water lock is on)"
        #else
            let route = "through AirPods or the speaker, even in Silent mode"
        #endif
        var text = "Says the \(says) \(route), alongside the tap."
        if settings.spokenCues.onDistanceAlert, settings.distanceAlert == nil {
            text += " Set a distance alert above for distance alert cues."
        }
        return text
    }
}
