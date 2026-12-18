#if MADEGOOD_VOYAGES
    import SwiftUI
    import WaterKit

    /// Voyages > Instruments (#128): where the boat's instruments are, whether to connect,
    /// and what arrives, to check the connection works.
    struct InstrumentSettingsView: View {
        let feed: InstrumentFeed
        @State private var draft: InstrumentSource
        @State private var portText: String

        init(feed: InstrumentFeed) {
            self.feed = feed
            _draft = State(initialValue: feed.source)
            // A port that wasn't one was saved as 0: show it empty, for the placeholder.
            _portText = State(initialValue: feed.source.port == 0 ? "" : String(feed.source.port))
        }

        var body: some View {
            ThemedList {
                Section {
                    Toggle(isOn: Binding(get: { feed.isEnabled }, set: { feed.update(source: edited, enabled: $0) })) {
                        Label("Connect", systemImage: "antenna.radiowaves.left.and.right")
                    }
                    .accessibilityIdentifier("instruments.connect")
                    Picker("Type", selection: $draft.kind) {
                        Text("NMEA 0183 (TCP)").tag(InstrumentSource.Kind.nmeaTCP)
                        Text("NMEA 0183 (UDP)").tag(InstrumentSource.Kind.nmeaUDP)
                        Text("Signal K").tag(InstrumentSource.Kind.signalK)
                    }
                    .accessibilityIdentifier("instruments.kind")
                    if draft.kind.needsHost {
                        LabeledContent("Address") {
                            TextField("192.168.1.10", text: $draft.host)
                                .multilineTextAlignment(.trailing)
                                .keyboardType(.URL)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .submitLabel(.done)
                                .accessibilityIdentifier("instruments.host")
                        }
                    }
                    LabeledContent("Port") {
                        TextField(String(draft.kind.defaultPort), text: $portText)
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.numberPad)
                            .accessibilityIdentifier("instruments.port")
                    }
                } header: {
                    Text("Connection")
                } footer: {
                    Text(help).foregroundStyle(Theme.caption)
                }

                if feed.isEnabled {
                    Section("Status") {
                        TimelineView(.periodic(from: .now, by: 1)) { _ in
                            let time = InstrumentClock.now()
                            Label(statusText(at: time), systemImage: statusSymbol(at: time))
                                .accessibilityIdentifier("instruments.status")
                        }
                        if feed.received > 0 || feed.unreadable > 0 {
                            LabeledContent(feed.source.kind == .signalK ? "Messages" : "Sentences") {
                                Text(feed.unreadable > 0 ? "\(feed.received) (\(feed.unreadable) unreadable)" : "\(feed.received)")
                            }
                            .accessibilityIdentifier("instruments.received")
                        }
                    }

                    if !feed.readings.entries.isEmpty {
                        Section {
                            // One row each: a timeline around them all would make one row.
                            ForEach(feed.readings.sorted, id: \.key) { key, entry in
                                TimelineView(.periodic(from: .now, by: 1)) { _ in
                                    reading(key, entry, at: InstrumentClock.now())
                                }
                            }
                        } header: {
                            Text("Readings")
                        } footer: {
                            Text("As your instruments send them, unchecked. Not for navigation.")
                                .foregroundStyle(Theme.caption)
                        }
                    }
                }
            }
            .scrollDismissesKeyboard(.immediately)
            .navigationTitle("Instruments")
            .onChange(of: draft.kind) { old, new in
                // Keep a port the user typed; swap a default for the new type's.
                if portText.isEmpty || portText == String(old.defaultPort) { portText = String(new.defaultPort) }
            }
            // Leaving the screen before the pause below still keeps the edits.
            .onDisappear { feed.update(source: edited, enabled: feed.isEnabled) }
            // Apply edits once typing pauses, so each keystroke doesn't reconnect.
            .task(id: DraftKey(source: draft, port: portText)) {
                try? await Task.sleep(for: .milliseconds(700))
                guard !Task.isCancelled else { return }
                feed.update(source: edited, enabled: feed.isEnabled)
            }
        }

        /// The fields as a source: the host trimmed, the port parsed (0 if it isn't one).
        private var edited: InstrumentSource {
            var source = draft
            source.host = draft.trimmedHost
            source.port = UInt16(portText.trimmingCharacters(in: .whitespaces)) ?? 0
            return source
        }

        private struct DraftKey: Equatable {
            var source: InstrumentSource
            var port: String
        }

        private var help: String {
            switch draft.kind {
            case .nmeaTCP:
                "Your Wi-Fi gateway's address and port, from its manual or app. Most use port 10110; some use 2000."
            case .nmeaUDP:
                "Listens on this port for NMEA your gateway sends to this iPhone's address. Gateways that broadcast to every device aren't supported yet."
            case .signalK:
                "Your Signal K server's address and port, usually 3000. MadeGood reads this boat's data only."
            }
        }

        private func reading(_ key: InstrumentReadings.Key, _ entry: InstrumentReadings.Entry, at time: Date) -> some View {
            let fresh = feed.readings.isFresh(entry, at: time)
            return LabeledContent(InstrumentDisplay.title(key)) {
                VStack(alignment: .trailing) {
                    Text(InstrumentDisplay.value(entry.reading)).monospacedDigit()
                    if !fresh {
                        Text(InstrumentDisplay.age(time.timeIntervalSince(entry.received)))
                            .font(.caption)
                    }
                }
                .foregroundStyle(fresh ? .primary : .secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("instruments.reading")
        }

        private func statusText(at time: Date) -> String {
            switch feed.status {
            case .off: return "Off"
            case .incomplete:
                return feed.source.kind.needsHost ? "Enter the address and port." : "Enter the port."
            case .connecting: return "Connecting…"
            case .ready:
                guard let last = feed.lastData else {
                    return feed.source.kind == .nmeaUDP
                        ? "Listening on port \(feed.source.port)" : "Connected, waiting for data"
                }
                let quiet = time.timeIntervalSince(last)
                return quiet <= InstrumentReadings.freshFor ? "Receiving" : "Nothing received for \(InstrumentDisplay.age(quiet).replacingOccurrences(of: " ago", with: ""))"
            case .retrying(let problem, let at):
                let wait = max(0, Int(at.timeIntervalSince(time).rounded(.up)))
                let again = wait > 0 ? " Trying again in \(wait) s." : " Trying again…"
                switch problem {
                case .localNetworkDenied:
                    return "Allow Local Network for MadeGood in Settings > Privacy & Security > Local Network." + again
                case .closed:
                    return "The connection closed." + again
                case .unreachable(let reason):
                    return "Can't connect: \(reason)" + again
                }
            }
        }

        private func statusSymbol(at time: Date) -> String {
            switch feed.status {
            case .off, .incomplete: "circle.dashed"
            case .connecting: "ellipsis.circle"
            case .ready:
                feed.lastData.map { time.timeIntervalSince($0) <= InstrumentReadings.freshFor } == true
                    ? "checkmark.circle" : "clock"
            case .retrying: "exclamationmark.triangle"
            }
        }
    }
#endif
