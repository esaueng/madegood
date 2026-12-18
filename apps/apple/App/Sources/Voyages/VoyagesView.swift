import SwiftUI
import WaterKit

struct VoyagesView: View {
    let recorder: VoyageRecorder
    @State private var path: [UUID] = []
    @State private var namingVoyage = false
    @State private var name = ""

    var body: some View {
        NavigationStack(path: $path) {
            ThemedList {
                if let active = recorder.activeVoyage {
                    Section("Active leg") {
                        NavigationLink(value: active.id) {
                            Label {
                                VStack(alignment: .leading) {
                                    Text(active.name)
                                    if !recorder.isCapturing {
                                        Text("Capture interrupted")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            } icon: {
                                Image(systemName: recorder.isCapturing ? "location.fill" : "pause.circle")
                            }
                        }
                        .accessibilityValue(recorder.isCapturing ? "Recording" : "Capture interrupted")
                        .accessibilityIdentifier("voyage.activeLeg")
                    }
                } else if let watching = recorder.watchingVoyage {
                    Section("Watching for departure") {
                        NavigationLink(value: watching.id) {
                            Label {
                                VStack(alignment: .leading) {
                                    Text(watching.name)
                                    Text(recorder.isCapturing ? (recorder.autoStatus ?? "") : "Location stopped")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            } icon: {
                                Image(systemName: recorder.isCapturing ? "anchor" : "pause.circle")
                            }
                        }
                        .accessibilityIdentifier("voyage.watching")
                    }
                }
                if let error = recorder.lastError {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                }
                #if MADEGOOD_VOYAGES
                    if RouteNavigator.shared.isFollowing {
                        Section("Following") {
                            NavigationLink {
                                RouteFollowView(navigator: .shared)
                            } label: {
                                Label(RouteNavigator.shared.routeName, systemImage: "location.north.line.fill")
                            }
                            .accessibilityIdentifier("voyages.following")
                        }
                    }
                    Section {
                        NavigationLink {
                            RoutesView(library: .shared)
                        } label: {
                            Label("Routes", systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                        }
                        .accessibilityIdentifier("voyages.routes")
                        NavigationLink {
                            ChartsView(library: .shared)
                        } label: {
                            Label("Charts", systemImage: "map")
                        }
                        .accessibilityIdentifier("voyages.charts")
                        NavigationLink {
                            InstrumentSettingsView(feed: .shared)
                        } label: {
                            LabeledContent {
                                Text(InstrumentFeed.shared.isEnabled ? "On" : "Off")
                            } label: {
                                Label("Instruments", systemImage: "gauge.with.dots.needle.33percent")
                            }
                        }
                        .accessibilityIdentifier("voyages.instruments")
                    }
                #endif
                if !recorder.isAvailable {
                    Button("Retry Opening Voyages", action: recorder.openLibrary)
                } else if recorder.voyages.isEmpty {
                    ContentUnavailableView(
                        "No Voyages", systemImage: "sailboat",
                        description: Text("Create a voyage to start recording legs on this iPhone."))
                } else {
                    Section("Voyages") {
                        ForEach(recorder.voyages) { voyage in
                            NavigationLink(voyage.name, value: voyage.id)
                        }
                    }
                }
            }
            #if DEBUG && MADEGOOD_VOYAGES
                .task { RouteFollowDemo.startIfRequested(library: .shared, navigator: .shared) }
            #endif
            .navigationTitle("Voyages")
            .task { recorder.openLibrary() }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("New Voyage", systemImage: "plus") {
                        name = ""
                        namingVoyage = true
                    }
                    .disabled(!recorder.isAvailable)
                }
            }
            .alert("New Voyage", isPresented: $namingVoyage) {
                TextField("Voyage name", text: $name)
                Button("Create") {
                    if let voyage = recorder.createVoyage(named: name) { path.append(voyage.id) }
                }
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Cancel", role: .cancel) {}
            }
            .navigationDestination(for: UUID.self) { id in
                VoyageDetailView(id: id, recorder: recorder)
            }
        }
    }
}

private struct VoyageDetailView: View {
    let id: UUID
    let recorder: VoyageRecorder
    #if MADEGOOD_VOYAGES
        @State private var log: VoyageLogController

        init(id: UUID, recorder: VoyageRecorder) {
            self.id = id
            self.recorder = recorder
            _log = State(initialValue: VoyageLogController(voyageID: id, recorder: recorder))
        }
    #endif

    var body: some View {
        if let voyage = recorder.voyages.first(where: { $0.id == id }) {
            ThemedList {
                if recorder.activeVoyage?.id == id, let leg = recorder.activeLeg {
                    activeLeg(leg)
                    #if MADEGOOD_VOYAGES
                        InstrumentGlanceSection(
                            feed: .shared, speed: { UserSettings.display(for: .sailing).speed($0) })
                    #endif
                } else if recorder.watchingVoyage?.id == id {
                    watching
                } else if recorder.activeLeg == nil {
                    Section {
                        Button("Start Leg", systemImage: "location") { recorder.startLeg(in: id) }
                        Button("Watch for Departure", systemImage: "anchor") { recorder.watchForDeparture(in: id) }
                            .accessibilityIdentifier("voyage.watchForDeparture")
                    } footer: {
                        Text(
                            "MadeGood uses location in the background until you end the leg. A leg ends by itself 10 minutes after the boat stops, and the next one starts when it leaves. Watch for Departure starts the first one that way."
                        )
                    }
                } else {
                    Text("End the active leg before starting another.")
                        .foregroundStyle(.secondary)
                }
                if let error = recorder.lastError {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                }
                #if MADEGOOD_VOYAGES
                    VoyageLogSection(voyage: voyage, log: log)
                #endif
                let finished = voyage.legs.filter { $0.endedAt != nil }
                #if MADEGOOD_VOYAGES
                    if !voyage.legs.isEmpty {
                        Section {
                            NavigationLink {
                                VoyageStatsView(voyage: voyage, recorder: recorder)
                            } label: {
                                Label("Voyage Stats", systemImage: "chart.bar")
                            }
                            .accessibilityIdentifier("voyage.stats")
                        }
                    }
                #endif
                if !finished.isEmpty {
                    Section("Saved Legs") {
                        ForEach(finished.reversed()) { leg in
                            NavigationLink {
                                SavedVoyageLegView(voyage: voyage, leg: leg, recorder: recorder)
                            } label: {
                                Label {
                                    Text(
                                        Date(timeIntervalSince1970: leg.startedAt),
                                        format: .dateTime.month().day().hour().minute()
                                    )
                                } icon: {
                                    Image(systemName: "point.topleft.down.to.point.bottomright.curvepath")
                                }
                            }
                            .accessibilityIdentifier("voyage.savedLeg")
                        }
                    }
                }
            }
            #if MADEGOOD_VOYAGES
                .voyageLogEditor(log, voyage: voyage, recorder: recorder)
                .voyageExport(voyage: voyage, recorder: recorder)
            #endif
            .navigationTitle(voyage.name)
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    @ViewBuilder private var watching: some View {
        Section {
            if recorder.isCapturing {
                autoStatus
                if recorder.locationStatus != VoyageRecorder.watchingStatus {
                    Label(recorder.locationStatus, systemImage: "location")
                }
            } else {
                Text("Location stopped. Resume to keep watching for a departure.")
                    .foregroundStyle(.secondary)
                Button("Resume Watching", systemImage: "play.fill", action: recorder.resumeWatching)
            }
            Button("Start Leg", systemImage: "location") { recorder.startLeg(in: id) }
            Button("Stop Watching", role: .destructive, action: recorder.stopWatching)
                .accessibilityIdentifier("voyage.stopWatching")
        } header: {
            Text("Watching for departure")
        } footer: {
            Text(
                "MadeGood checks your position with low-power location and starts a leg when the boat leaves the mooring."
            )
        }
    }

    @ViewBuilder private var autoStatus: some View {
        if let status = recorder.autoStatus {
            LabeledContent("Status", value: status)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Status")
                .accessibilityValue(status)
                .accessibilityIdentifier("voyage.autoStatus")
        }
    }

    @ViewBuilder private func activeLeg(_ leg: VoyageLeg) -> some View {
        Section("Active leg") {
            if recorder.autoVoyageID == id { autoStatus }
            LabeledContent("Started") {
                Text(Date(timeIntervalSince1970: leg.startedAt), format: .dateTime.month().day().hour().minute())
            }
            LabeledContent("Positions saved", value: recorder.fixCount.formatted())
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Positions saved")
                .accessibilityValue(recorder.fixCount.formatted())
                .accessibilityIdentifier("voyage.activeFixCount")
            if let fix = recorder.lastFix {
                LastVoyagePosition(position: fix)
            }
            if recorder.isCapturing {
                Label(recorder.locationStatus, systemImage: "location.fill")
            } else {
                Text("Capture interrupted. Resume to keep recording this leg.")
                    .foregroundStyle(.secondary)
                Button("Resume Leg", systemImage: "play.fill", action: recorder.resumeLeg)
            }
            Button("End Leg", role: .destructive, action: recorder.endLeg)
            #if DEBUG
                if VoyageRecorder.isUITestLaunch {
                    Button("Stop Location Updates (UI test)", action: recorder.stopUpdatesForTest)
                        .accessibilityIdentifier("voyage.test.stopUpdates")
                }
            #endif
        }
        if let gap = recorder.latestGap {
            Section("Latest Capture Gap") {
                VoyageGapInterval(gap: gap)
            }
        }
    }
}

private struct SavedVoyageLegView: View {
    let voyage: Voyage
    let leg: VoyageLeg
    let recorder: VoyageRecorder
    @State private var track: [VoyageTrackPoint]?
    @State private var loadError: String?

    var body: some View {
        ThemedList {
            Section {
                legTime("Started", at: leg.startedAt)
                if let end = leg.endedAt { legTime("Ended", at: end) }
                if let track {
                    LabeledContent("Positions saved", value: track.count.formatted())
                    if let last = track.last?.position {
                        LastVoyagePosition(position: last)
                    }
                }
            }
            if let track {
                let gaps = track.compactMap(\.gapBefore) + [leg.endingGap].compactMap { $0 }
                if !gaps.isEmpty {
                    Section("Capture Gaps") {
                        ForEach(gaps, id: \.self) { gap in
                            VoyageGapInterval(gap: gap)
                        }
                    }
                }
            } else if let loadError {
                Label(loadError, systemImage: "exclamationmark.triangle")
            } else {
                ProgressView()
            }
        }
        .navigationTitle("Saved Leg")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            do {
                track = try recorder.track(for: leg)
            } catch {
                loadError = "Couldn’t read the saved positions."
            }
        }
    }

    private func legTime(_ label: String, at timestamp: TimeInterval) -> some View {
        LabeledContent(label) {
            Text(Date(timeIntervalSince1970: timestamp), format: .dateTime.month().day().hour().minute())
        }
    }
}

private struct LastVoyagePosition: View {
    let position: VoyagePosition

    var body: some View {
        let precision = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(5))
        LabeledContent {
            Text("\(position.latitude, format: precision), \(position.longitude, format: precision)")
                .monospacedDigit()
        } label: {
            Text("Last saved position")
            Text(
                Date(timeIntervalSince1970: position.timestamp),
                format: .dateTime.month().day().hour().minute().second())
        }
        .accessibilityIdentifier("voyage.lastSavedPosition")
    }
}

private struct VoyageGapInterval: View {
    let gap: VoyageGap

    var body: some View {
        Text(
            Date(timeIntervalSince1970: gap.start)..<Date(timeIntervalSince1970: gap.end),
            format: .interval.month().day().hour().minute().second()
        )
    }
}
