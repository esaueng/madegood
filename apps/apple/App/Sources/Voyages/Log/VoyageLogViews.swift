#if MADEGOOD_VOYAGES
    import SwiftUI
    import WaterKit

    /// The log state of one voyage's screen: the voice composer and the entry being edited.
    /// The voyage screen owns it, so the editor sheet hangs off the screen's list.
    @MainActor @Observable
    final class VoyageLogController {
        let composer: VoiceLogComposer
        var editing: VoyageLogEntry?

        init(voyageID: UUID, recorder: VoyageRecorder) {
            let position = { @MainActor [recorder] () -> VoyagePosition? in
                guard recorder.activeVoyage?.id == voyageID, let fix = recorder.lastFix,
                    Date.now.timeIntervalSince1970 - fix.timestamp < 600
                else { return nil }
                return fix
            }
            var composer: VoiceLogComposer?
            #if DEBUG
                composer = VoiceLogComposer.uiTestComposer(position: position)
            #endif
            self.composer =
                composer
                ?? VoiceLogComposer(
                    transcriber: LiveVoiceLogTranscriber(), extractor: LiveVoiceLogExtractor(),
                    safety: LiveVoiceLogSafety(), cues: CueSpeaker.shared, position: position)
        }
    }

    /// The voyage's log on its screen: hold to speak, type an entry, and the entries,
    /// newest first.
    struct VoyageLogSection: View {
        let voyage: Voyage
        let log: VoyageLogController

        var body: some View {
            Section {
                VoiceLogControls(composer: log.composer)
                    .listRowSeparator(.hidden)
                ForEach(voyage.log.reversed()) { entry in
                    Button {
                        log.editing = entry
                    } label: {
                        VoyageLogRow(entry: entry, speedUnit: VoyageLogText.speedUnit)
                    }
                    .foregroundStyle(.primary)
                    .accessibilityIdentifier("voyage.log.entry")
                }
            } header: {
                Text("Log")
            } footer: {
                Text("Spoken entries are transcribed on this iPhone. The audio isn’t saved.")
            }
        }
    }

    extension View {
        /// The log entry editor for `log`, presented from the voyage screen.
        func voyageLogEditor(_ log: VoyageLogController, voyage: Voyage, recorder: VoyageRecorder) -> some View {
            modifier(VoyageLogEditorPresenter(log: log, voyage: voyage, recorder: recorder))
        }
    }

    private struct VoyageLogEditorPresenter: ViewModifier {
        let log: VoyageLogController
        let voyage: Voyage
        let recorder: VoyageRecorder
        @Environment(\.scenePhase) private var scenePhase

        private struct Item: Identifiable {
            let entry: VoyageLogEntry
            let isNew: Bool
            let message: String?
            var id: UUID { entry.id }
        }

        private var item: Binding<Item?> {
            Binding {
                if let entry = log.composer.review {
                    Item(entry: entry, isNew: true, message: log.composer.message)
                } else {
                    log.editing.map { Item(entry: $0, isNew: false, message: nil) }
                }
            } set: { item in
                guard item == nil else { return }
                log.composer.endReview()
                log.editing = nil
            }
        }

        func body(content: Content) -> some View {
            content
                // Leaving the screen or the app ends listening and forgets the hold, so a
                // VoiceOver start can't keep the microphone on.
                .onDisappear { Task { await log.composer.cancel() } }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .background { Task { await log.composer.cancel() } }
                }
                .sheet(item: item) { item in
                    VoyageLogEditor(
                        form: VoyageLogForm(item.entry, speedUnit: VoyageLogText.speedUnit), isNew: item.isNew,
                        message: item.message,
                        save: { entry in
                            item.isNew
                                ? recorder.addLogEntry(entry, to: voyage.id)
                                : recorder.updateLogEntry(entry, in: voyage.id)
                        },
                        delete: item.isNew ? nil : { recorder.deleteLogEntry(item.entry.id, in: voyage.id) })
                }
        }
    }

    /// The large hold-to-speak button and its states, for use with wet hands.
    private struct VoiceLogControls: View {
        let composer: VoiceLogComposer

        var body: some View {
            VStack(spacing: 12) {
                switch composer.phase {
                case .offerDownload:
                    Text(
                        "On-device speech for your language isn’t on this iPhone yet. It downloads once, then works offline."
                    )
                    .font(.callout)
                    Button {
                        Task { await composer.downloadSpeech() }
                    } label: {
                        Label("Download On-Device Speech", systemImage: "arrow.down.circle")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .accessibilityIdentifier("voyage.log.downloadSpeech")
                case .downloading(let fraction):
                    ProgressView("Downloading on-device speech…", value: fraction)
                default:
                    HoldToSpeakButton(composer: composer)
                }
                if case .listening(let partial) = composer.phase, !partial.isEmpty {
                    Text(partial)
                        .font(.body)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("voyage.log.partial")
                }
                if let message = composer.message, composer.review == nil {
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("voyage.log.message")
                }
                Button {
                    composer.typeEntry()
                } label: {
                    Label("Type Entry", systemImage: "square.and.pencil")
                        .font(.title3.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 56)
                }
                .buttonStyle(.bordered)
                .disabled(composer.isBusy)
                .accessibilityIdentifier("voyage.log.type")
            }
            .padding(.vertical, 4)
        }
    }

    private struct HoldToSpeakButton: View {
        let composer: VoiceLogComposer

        private var title: String {
            switch composer.phase {
            case .preparing: "Getting Ready…"
            case .listening: "Release to Finish"
            case .transcribing: "Transcribing…"
            case .filling: "Filling In Readings…"
            default: "Hold to Speak"
            }
        }

        var body: some View {
            let listening = composer.isListening
            Label(title, systemImage: listening ? "waveform" : "mic.fill")
                .font(.title2.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 96)
                .foregroundStyle(.white)
                .background(
                    listening ? Color.red : Color.accentColor,
                    in: RoundedRectangle(cornerRadius: 22, style: .continuous)
                )
                .opacity(composer.isBusy && !listening && composer.phase != .preparing ? 0.6 : 1)
                .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                // Any distance: a wet finger or a moving boat should not end the hold.
                .onLongPressGesture(minimumDuration: .infinity, maximumDistance: .infinity) {
                } onPressingChanged: { pressing in
                    composer.press(pressing)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(listening ? "Finish Speaking" : "Speak Log Entry")
                .accessibilityHint(
                    listening ? "" : "Hold while you speak. With VoiceOver, double-tap to start and again to finish."
                )
                .accessibilityAddTraits(.isButton)
                .accessibilityAction {
                    composer.press(!listening)
                }
                .accessibilityIdentifier("voyage.log.speak")
        }
    }

    /// One entry in the list.
    private struct VoyageLogRow: View {
        let entry: VoyageLogEntry
        let speedUnit: SpeedUnit

        var body: some View {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(Date(timeIntervalSince1970: entry.time), format: .dateTime.month().day().hour().minute())
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    if entry.transcript != nil {
                        Image(systemName: "mic").accessibilityLabel("Spoken")
                    }
                }
                let readings = VoyageLogText.readings(entry.fields, speedUnit: speedUnit)
                if !readings.isEmpty {
                    Text(readings.joined(separator: " · ")).font(.callout)
                }
                if !entry.text.isEmpty {
                    Text(entry.text).font(.callout).foregroundStyle(.secondary)
                } else if let transcript = entry.transcript, readings.isEmpty {
                    Text("“\(transcript)”").font(.callout).foregroundStyle(.secondary)
                }
                if !entry.unconfirmed.isEmpty {
                    Label("Unconfirmed readings", systemImage: "questionmark.circle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
    }

    /// Readable values for a log entry's fields.
    enum VoyageLogText {
        /// The speed unit the log shows: the sailing setting's (knots by default).
        @MainActor static var speedUnit: SpeedUnit { UserSettings.display(for: .sailing).speed }

        static func readings(_ fields: VoyageLogFields, speedUnit: SpeedUnit) -> [String] {
            var parts: [String] = []
            if let wind = wind(fields, speedUnit: speedUnit) { parts.append(wind) }
            if let barometer = fields.barometer { parts.append("\(hectopascals(barometer)) hPa") }
            if let sails = fields.sails { parts.append(sails) }
            if let reefs = fields.reefs { parts.append(reefsText(reefs)) }
            if let engine = fields.engineOn { parts.append(engine ? "Engine on" : "Engine off") }
            if let course = fields.course { parts.append("Course \(degrees(course))") }
            if let speed = fields.speed { parts.append("Speed \(speedUnit.display(speed).text)") }
            if let sea = fields.seaState { parts.append("Sea \(sea.name.lowercased())") }
            return parts
        }

        static func wind(_ fields: VoyageLogFields, speedUnit: SpeedUnit) -> String? {
            var speed: String?
            if let force = fields.windBeaufort, let value = fields.windSpeed {
                speed = "force \(force) (≈\(speedUnit.display(value).text))"
            } else if let value = fields.windSpeed {
                speed = speedUnit.display(value).text
            }
            let direction = fields.windDirection.map { "from \(compassPoint($0)) (\(degrees($0)))" }
            guard speed != nil || direction != nil else { return nil }
            return (["Wind"] + [speed, direction].compactMap { $0 }).joined(separator: " ")
        }

        static func degrees(_ value: Double) -> String {
            "\(Int(value.rounded()) % 360)°T"
        }

        static func compassPoint(_ degrees: Double) -> String {
            let points = [
                "N", "NNE", "NE", "ENE", "E", "ESE", "SE", "SSE", "S", "SSW", "SW", "WSW", "W", "WNW", "NW", "NNW",
            ]
            let index = Int((degrees / 22.5).rounded()) % 16
            return points[(index + 16) % 16]
        }

        static func hectopascals(_ pascals: Double) -> String {
            (pascals / 100).formatted(.number.grouping(.never).precision(.fractionLength(0...1)))
        }

        static func reefsText(_ reefs: Int) -> String {
            switch reefs {
            case 0: "Full main"
            case 1: "1 reef"
            default: "\(reefs) reefs"
            }
        }
    }
#endif
