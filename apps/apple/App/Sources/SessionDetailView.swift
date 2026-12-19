import Charts
import SwiftUI
import WaterKit

/// One session: a map colored by speed, the stats, speed and heart-rate charts, laps,
/// and export. Everything is recomputed from the raw recording by `SessionReplay`.
struct SessionDetailView: View {
    let item: SessionLibrary.Item
    let library: SessionLibrary

    @State private var settings = SettingsStore.shared
    @State private var analysis: Analysis?
    @State private var selectedReplayElapsed: Double?
    @State private var isPlaying = false
    @State private var replayHighlight: SessionReplayView.Highlight?
    @State private var editing: Analysis?
    @State private var operationError: String?
    @State private var failed = false
    @State private var share: ShareFile?
    /// Progress of preparing the raw recording for sharing (nil when not preparing).
    @State private var rawExportProgress: Double?
    /// Why the last attempt to prepare the raw recording failed, shown on its row.
    @State private var rawExportError: String?
    /// The session as it was when Delete Session was tapped: what the card shows and deletes.
    @State private var deleting: SessionLibrary.Item?
    @State private var panelDetent = PanelDetent.middle
    @State private var editingDetails = false
    /// A name suggested by the debrief, filled in when the name editor opens from it.
    @State private var suggestedName: SuggestedName?
    @AppStorage(UserSettings.Key.sessionDebrief) private var debriefEnabled = false
    /// The debrief and the recording it was written for (a trim or wind edit is a new one).
    @State private var debrief: (source: SessionLibrary.Source, phase: SessionDebriefSection.Phase)?
    /// Bumped when a file arrives from the watch, to reload a recording still arriving.
    @State private var reloads = 0
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    struct Presentation: Sendable {
        let selection: SessionSelection
        let replayData: SessionReplayView.Data
        let summary: SessionLibrary.Summary
        let heartRateZones: HeartRateZones
        let zoneDurations: [HeartRateZones.Zone: Double]
        let windsurf: WindsurfAnalysis?

        init(
            selection: SessionSelection, display: LiveDisplay, isTrimmed: Bool, trimUnavailable: Bool = false
        ) {
            self.selection = selection
            let timeline = SessionReplayTimeline(
                replay: selection.replay, recordedFixes: selection.track.gps, endTime: selection.duration)
            replayData = SessionReplayView.Data(timeline: timeline, speedUnit: display.speed)
            heartRateZones = UserSettings.heartRateZones
            zoneDurations = heartRateZones.durations(in: selection)
            summary = SessionLibrary.Summary(
                selection: selection, isTrimmed: isTrimmed, trimUnavailable: trimUnavailable)
            windsurf = selection.windsurfAnalysis()
        }
    }

    struct Analysis: Identifiable, Sendable {
        var id: SessionLibrary.Source { source }
        var source: SessionLibrary.Source
        let session: RawSession
        let profile: SportProfile
        let original: Presentation
        var current: Presentation
        var trim: SessionTrim?
        let display: LiveDisplay
        /// Strokes over the whole recording (kayak, canoe, SUP), detected once from the
        /// motion stream; nil for other sports. Trims re-derive `strokes` from it.
        let strokeDetection: StrokeAnalysis.Detection?
        /// Whether the recording has a motion stream at all.
        let hasMotion: Bool
        var strokes: StrokeAnalysis?
    }

    struct SuggestedName: Identifiable {
        let id = UUID()
        let name: String
    }

    struct ShareFile: Identifiable {
        let id = UUID()
        let url: URL
    }

    /// The library's copy of this session, not the one it was opened with: its name and
    /// notes can change here or in another tab's detail of the same session.
    private var current: SessionLibrary.Item { library.items.first { $0.id == item.id } ?? item }

    var body: some View {
        Group {
            if let analysis {
                ScrollViewReader { scroll in
                    layout(analysis, scroll: scroll)
                }
            } else if failed {
                ThemedList {
                    ContentUnavailableView(
                        "Can't read this recording", systemImage: "exclamationmark.triangle",
                        description: Text("It may still be arriving from the watch."))
                    ReceivingDiagnostics(folder: item.entry.folder)
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle(
            current.details.name.isEmpty ? item.entry.meta?.sport.displayName ?? "Session" : current.details.name
        )
        .navigationBarTitleDisplayMode(.inline)
        // The session fills the screen, as a chart or a followed route does: the floating
        // tab bar would cover the panel's lower part. Back returns to the list.
        .toolbar(.hidden, for: .tabBar)
        .task(id: reloads) { await load() }
        // Here, not on the card: a lazy row that scrolls away would cancel the model.
        .task(id: showsDebrief ? analysis?.source : nil) { await loadDebrief() }
        .onReceive(NotificationCenter.default.publisher(for: RecordingTransfer.didReceiveFile)) { _ in
            reloads += 1
        }
        // A trim, name, notes or wind edited on another device.
        .onReceive(NotificationCenter.default.publisher(for: SyncModel.didApplyChanges)) { _ in
            reloads += 1
        }
        .onReceive(NotificationCenter.default.publisher(for: UserSettings.didChangeRemotely)) { _ in
            reloads += 1
        }
        .onChange(of: settings.heartRateZones) {
            reloads += 1
        }
        .onChange(of: analysis?.source) {
            if editing?.source != analysis?.source { editing = nil }
        }
        .sheet(item: $editing) { analysis in
            SessionTrimEditor(
                analysis: analysis, boundaryPack: DemoOffWater.boundaryPack(for: analysis.session.meta.sessionId)
            ) { trim, preview in
                try applyTrim(trim, preview: preview, to: analysis)
            }
        }
        .sheet(isPresented: $editingDetails) {
            // From the loaded recording: the item may predate its metadata arriving.
            if let meta = analysis?.session.meta {
                SessionDetailsEditor(details: current.details, sport: meta.sport) { details in
                    try library.updateDetails(details, sessionId: meta.sessionId, folder: item.entry.folder)
                }
            }
        }
        // The suggestion travels with the presentation: it is only filled in, never saved
        // unless the user saves.
        .sheet(item: $suggestedName) { suggestion in
            if let meta = analysis?.session.meta {
                SessionDetailsEditor(details: current.details, sport: meta.sport, initialName: suggestion.name) {
                    details in
                    try library.updateDetails(details, sessionId: meta.sessionId, folder: item.entry.folder)
                }
            }
        }
        .sheet(item: $share) { file in
            ShareSheet(url: file.url) { ExportFiles.discard(file.url) }
        }
        .confirmationCard(item: $deleting) { deleting in
            ConfirmationCard.deleteSession(deleting) {
                do {
                    // The library's copy, not the one this screen opened with: a recording
                    // that finished arriving since then has a newer revision.
                    try library.delete(deleting)
                    dismiss()
                } catch {
                    operationError = "Couldn't delete this session."
                }
            }
        }
        .alert(
            "Session",
            isPresented: Binding(
                get: { operationError != nil }, set: { if !$0 { operationError = nil } })
        ) {
            Button("OK") { operationError = nil }
        } message: {
            Text(operationError ?? "")
        }
    }

    private func load() async {
        let folder = item.entry.folder
        let result = await Task.detached(priority: .userInitiated) { () -> Analysis? in
            guard let source = SessionLibrary.source(for: folder), let loaded = source.analyze(detectingStrokes: true)
            else { return nil }
            let display = UserSettings.display(for: loaded.session.meta.sport)
            let original = Presentation(selection: loaded.original, display: display, isTrimmed: false)
            let current =
                loaded.trim != nil || loaded.trimUnavailable
                ? Presentation(
                    selection: loaded.selection, display: display, isTrimmed: loaded.trim != nil,
                    trimUnavailable: loaded.trimUnavailable)
                : original
            let sport = loaded.session.meta.sport
            let detection = sport.isPaddling ? loaded.strokeDetection : nil
            let hasMotion = loaded.hasMotion
            return Analysis(
                source: source, session: loaded.session, profile: loaded.profile, original: original,
                current: current, trim: loaded.trim, display: display, strokeDetection: detection,
                hasMotion: hasMotion,
                strokes: detection.map { StrokeAnalysis(detection: $0, sport: sport, selection: current.selection) })
        }.value
        guard !Task.isCancelled else { return }
        if let result, SessionLibrary.source(for: folder) != result.source {
            reloads += 1
            return
        }
        if analysis?.source != result?.source { clearReplay() }
        analysis = result
        failed = result == nil
    }

    private var showsDebrief: Bool {
        SessionDebriefGate.showsCard(enabled: debriefEnabled, availability: DebriefModels.shared.availability)
    }

    private func loadDebrief() async {
        guard showsDebrief, let analysis else { return }
        let source = analysis.source
        let phase = await SessionDebriefSection.load(
            sessionID: analysis.session.meta.sessionId, selection: analysis.current.selection,
            strokes: analysis.strokes
        ) {
            debrief = (source, .writing)
        }
        guard let phase, !Task.isCancelled else { return }
        debrief = (source, phase)
    }

    private func applyTrim(_ trim: SessionTrim?, preview: Presentation, to original: Analysis) throws {
        var edited = original
        edited.source = try library.updateTrim(
            trim, for: original.session, source: original.source, summary: preview.summary)
        edited.trim = trim
        edited.current = preview
        edited.strokes = original.strokeDetection.map {
            StrokeAnalysis(detection: $0, sport: original.session.meta.sport, selection: preview.selection)
        }
        clearReplay()
        analysis = edited
    }

    private func clearReplay() {
        isPlaying = false
        selectedReplayElapsed = nil
        replayHighlight = nil
    }

    private func selectRange(
        _ range: ClosedRange<Double>, ranges: [ClosedRange<Double>]? = nil, title: String,
        data: SessionReplayView.Data, scroll: ScrollViewProxy, showsSpeedWindow: Bool = false
    ) {
        selectHighlight(
            SessionReplayView.Highlight(
                title: title, range: range, ranges: ranges, data: data, showsSpeedWindow: showsSpeedWindow),
            scroll: scroll)
    }

    private func selectHighlight(_ highlight: SessionReplayView.Highlight, scroll: ScrollViewProxy) {
        isPlaying = false
        replayHighlight = highlight
        selectedReplayElapsed = highlight.eventTime ?? highlight.range.lowerBound
        scroll.scrollTo("session.replay", anchor: .top)
    }

    /// The mark after a tile's title that says a tap shows it in replay.
    private static var replayMark: AnyView {
        AnyView(
            Image(systemName: "arrow.up.left")
                .font(.caption2.weight(.bold))
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true))
    }

    /// Columns for a block of tiles: fewer as the text grows, one at the accessibility sizes.
    private func tileColumns(_ count: Int) -> [GridItem] {
        let count = dynamicTypeSize.isAccessibilitySize ? 1 : (dynamicTypeSize > .large ? 2 : count)
        return Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .topLeading), count: count)
    }

    @ViewBuilder
    private func speedTile(
        _ title: String, value: Double?, range: ClosedRange<Double>?, ranges: [ClosedRange<Double>]? = nil,
        size: MetricValue.Size = .medium, analysis: Analysis, scroll: ScrollViewProxy
    ) -> some View {
        let opens = range != nil && !analysis.current.replayData.timeline.points.isEmpty
        let tile = MetricValue(
            title: title, value: analysis.display.speed(value), color: Theme.Metric.speed, size: size,
            identifier: "stat.\(title)", accessory: opens ? Self.replayMark : nil)
        if let range, opens {
            Button {
                // Several windows (5 × 10 s) are highlighted on the route; the speed window
                // view is for one span.
                selectRange(
                    range, ranges: ranges, title: title, data: analysis.current.replayData, scroll: scroll,
                    showsSpeedWindow: ranges == nil)
            } label: {
                // The whole tile, not just its text, takes the tap with the plain style.
                tile.contentShape(.rect)
            }
            // Plain, so the tile keeps its own colors: a borderless button tinted the
            // caption and value with the accent.
            .buttonStyle(.plain)
            .accessibilityLabel("\(title), \(analysis.display.speed(value))")
            .accessibilityHint("Show this interval in replay")
            .accessibilityAddTraits(replayHighlight?.title == title ? .isSelected : [])
            .accessibilityIdentifier("replay.\(title)")
        } else {
            tile
        }
    }

    /// Windsurfing: the speedsurfing categories beyond the 2 s and 10 s maxima above.
    private func speedBests(_ categories: SpeedCategories, analysis: Analysis, scroll: ScrollViewProxy) -> some View {
        let fiveByTen = categories.best5x10sRanges
        let fiveByTenSpan = fiveByTen.first.flatMap { first in fiveByTen.last.map { first.lowerBound...$0.upperBound } }
        return Section {
            LazyVGrid(columns: tileColumns(3), alignment: .leading, spacing: 14) {
                speedTile(
                    "5 × 10 s", value: categories.best5x10s, range: fiveByTenSpan, ranges: fiveByTen,
                    analysis: analysis, scroll: scroll)
                speedTile(
                    "100 m", value: categories.best100m?.speed, range: categories.best100m?.range,
                    analysis: analysis, scroll: scroll)
                speedTile(
                    "500 m", value: categories.best500m?.speed, range: categories.best500m?.range,
                    analysis: analysis, scroll: scroll)
                speedTile(
                    "Nautical mile", value: categories.nauticalMile?.speed, range: categories.nauticalMile?.range,
                    analysis: analysis, scroll: scroll)
                speedTile(
                    "1 hour", value: categories.hour?.speed, range: categories.hour?.range,
                    analysis: analysis, scroll: scroll)
                speedTile(
                    "Alpha 500", value: categories.alpha500?.speed, range: categories.alpha500?.range,
                    analysis: analysis, scroll: scroll)
            }
            .padding(.vertical, 6)
            if let windsurf = analysis.current.windsurf {
                LabeledContent("Planing time", value: LiveDisplay.planing(windsurf.planing))
                LabeledContent("Estimated gybes", value: windsurf.estimatedGybeCount.map(String.init) ?? "–")
            }
        } header: {
            Text("Speed bests")
        } footer: {
            Text(
                """
                Personal bests from Doppler speed, not certified. Alpha 500: the fastest 250–500 m out \
                and back through one turn, ending within 50 m of its start.
                """)
        }
        .id("session.speedBests")
    }

    /// Paddling: the fastest 500 m, 1 km and 5 km (docs/metrics.md "Paddling distance bests"),
    /// the values the records page compares. Each one with a span opens it in replay.
    private func distanceBests(
        _ bests: PaddlingDistanceBests, analysis: Analysis, scroll: ScrollViewProxy
    ) -> some View {
        Section {
            LazyVGrid(columns: tileColumns(3), alignment: .leading, spacing: 14) {
                ForEach(bests.all, id: \.distance) { entry in
                    distanceTile(entry.distance, best: entry.best, analysis: analysis, scroll: scroll)
                }
            }
            .padding(.vertical, 6)
        } header: {
            Text("Fastest distances")
        } footer: {
            Text("The shortest time for each distance without a pause or a GPS gap. Not certified.")
        }
        .id("session.distanceBests")
    }

    private func distanceTile(
        _ distance: Double, best: PaddlingDistanceBest?, analysis: Analysis, scroll: ScrollViewProxy
    ) -> some View {
        let title = distance >= 1000 ? "\(Int(distance / 1000)) km" : "\(Int(distance)) m"
        let value = best.map { Formatting.elapsed($0.time.rounded()) } ?? "–"
        let opens = best != nil && !analysis.current.replayData.timeline.points.isEmpty
        let tile = MetricValue(
            title: title, value: value, color: Theme.Metric.speed, size: .medium,
            identifier: "stat.distanceBest.\(Int(distance))", accessory: opens ? Self.replayMark : nil)
        return Group {
            if let best, opens {
                Button {
                    selectRange(
                        best.range, ranges: nil, title: "Fastest \(title)", data: analysis.current.replayData,
                        scroll: scroll, showsSpeedWindow: false)
                } label: {
                    tile.contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Fastest \(title), \(value)")
                .accessibilityHint("Show this stretch in replay")
                .accessibilityAddTraits(replayHighlight?.title == "Fastest \(title)" ? .isSelected : [])
            } else {
                tile
            }
        }
    }

    /// The map fills the screen; the panel over it holds the replay controls and the rest.
    private func layout(_ analysis: Analysis, scroll: ScrollViewProxy) -> some View {
        let data = analysis.current.replayData
        let cursor = SessionReplayView.cursor(
            data: data, elapsed: selectedReplayElapsed, isPlaying: isPlaying, highlight: replayHighlight)
        return GeometryReader { geometry in
            // The panel's heights are shares of the space between the bars; the map fills
            // the whole screen behind it, as a background so it never changes that space.
            let insets = geometry.safeAreaInsets
            let panelHeight = panelDetent.height(in: geometry.size.height)
            VStack(alignment: .trailing, spacing: 0) {
                // On the map just above the panel, across from the Maps logo, so it follows
                // the panel while it is dragged and never covers the header. Capped in
                // size: at the largest text sizes it covered the session's date.
                if !data.timeline.points.isEmpty {
                    NotForNavigationLabel()
                        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                        .padding(.trailing, 4)
                        .allowsHitTesting(false)
                }
                SessionPanel(detent: $panelDetent, available: geometry.size.height) {
                    panelHeader(analysis)
                } content: {
                    content(analysis, scroll: scroll)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            .background {
                if !data.timeline.points.isEmpty {
                    SessionReplayMap(
                        data: data, selection: cursor.selection, time: cursor.time, highlight: replayHighlight,
                        insideCut: cursor.insideCut && replayHighlight?.isTrim != true,
                        select: { seek($0, data: data) }, fitKey: panelDetent.rawValue
                    )
                    .safeAreaPadding(
                        EdgeInsets(top: insets.top, leading: 0, bottom: panelHeight + insets.bottom, trailing: 0)
                    )
                    .ignoresSafeArea()
                    // A new source (a saved or removed trim) starts a fresh camera on its route.
                    .id(analysis.source)
                } else {
                    Theme.canvas.ignoresSafeArea()
                }
            }
        }
        .toolbarBackground(.hidden, for: .navigationBar)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                shareMenu(analysis)
                moreMenu(analysis)
            }
        }
    }

    /// Exports. The header says what a file holds before anything leaves the phone.
    private func shareMenu(_ analysis: Analysis) -> some View {
        Menu {
            Section {
                Button("Export GPX", systemImage: "point.topleft.down.to.point.bottomright.curvepath") {
                    exportGPX(analysis)
                }
                Button("Share Raw Recording", systemImage: "doc.zipper") { exportZip() }
                    .disabled(rawExportProgress != nil)
            } header: {
                Text(
                    "Exports contain precise locations and times. Anonymize raw recordings before posting them publicly."
                )
            }
        } label: {
            Label("Share", systemImage: "square.and.arrow.up")
        }
        .accessibilityIdentifier("session.share")
    }

    /// Edits to this session, then deleting it.
    private func moreMenu(_ analysis: Analysis) -> some View {
        Menu {
            Button(
                current.details.hasNameOrNotes ? "Edit Name & Notes" : "Add Name & Notes", systemImage: "pencil"
            ) {
                isPlaying = false
                editingDetails = true
            }
            // A newer version's file stays as it is until an update can read it.
            .disabled(current.detailsUnreadable)
            .accessibilityIdentifier("session.editDetails")
            if analysis.current.summary.trimUnavailable {
                Button("Restore Original", systemImage: "arrow.uturn.backward") { restoreOriginal(analysis) }
                    .accessibilityIdentifier("session.restoreOriginal")
            } else if SessionTrim.availableEnd(in: analysis.session) > 0 {
                Button(analysis.trim == nil ? "Trim Session" : "Edit Trim", systemImage: "scissors") {
                    isPlaying = false
                    editing = analysis
                }
                .accessibilityIdentifier("session.trim")
            }
            // A divider, not a section: items in a menu section lose their identifiers.
            Divider()
            Button("Delete Session", systemImage: "trash", role: .destructive) { deleting = current }
                .accessibilityIdentifier("session.delete")
        } label: {
            Label("More", systemImage: "ellipsis")
        }
        .accessibilityIdentifier("session.more")
    }

    private func restoreOriginal(_ analysis: Analysis) {
        do {
            try applyTrim(nil, preview: analysis.original, to: analysis)
        } catch {
            operationError = "Couldn't remove the local trim."
        }
    }

    /// The name over the date, or the date over the time when there's no name.
    private func panelHeader(_ analysis: Analysis) -> some View {
        let name = current.details.name
        let startedAt = analysis.session.startedAt
        return HStack(spacing: 12) {
            SportBadge(sport: analysis.session.meta.sport, diameter: 40)
            VStack(alignment: .leading, spacing: 1) {
                Group {
                    if name.isEmpty {
                        // Shorter at the largest text sizes, where the long date truncated.
                        Text(
                            startedAt,
                            format: dynamicTypeSize.isAccessibilitySize
                                ? .dateTime.weekday(.abbreviated).day().month(.abbreviated).year()
                                : .dateTime.weekday(.wide).day().month(.wide).year()
                        )
                        .lineLimit(2)
                    } else {
                        Text(name).lineLimit(2)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .font(.headline)
                .fontDesign(.rounded)
                HStack(spacing: 8) {
                    if name.isEmpty {
                        Text(startedAt, format: .dateTime.hour().minute())
                    } else {
                        Text(startedAt, format: .dateTime.weekday(.abbreviated).day().month().year().hour().minute())
                    }
                    if analysis.trim != nil {
                        Label("Trimmed", systemImage: "scissors")
                    }
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 6)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier("session.header")
    }

    /// A tap on the map moves the replay there, as a tap on the chart does.
    private func seek(_ time: Double, data: SessionReplayView.Data) {
        isPlaying = false
        let time = data.timeline.selection(at: time).elapsed
        selectedReplayElapsed = time
        if replayHighlight?.range.contains(time) == false { replayHighlight = nil }
    }

    /// The summary leads the panel except at the replay height, where it follows the replay.
    static func leadsWithSummary(_ detent: PanelDetent) -> Bool { detent != .low }

    /// The session's totals and peaks in one block: first the four numbers its History card
    /// shows, then the rest smaller. A peak opens its window in replay.
    private func summarySection(_ analysis: Analysis, scroll: ScrollViewProxy) -> some View {
        let metrics = analysis.current.selection.replay.metrics
        let display = analysis.display
        return Section {
            VStack(alignment: .leading, spacing: 12) {
                LazyVGrid(columns: tileColumns(4), alignment: .leading, spacing: 12) {
                    MetricValue(
                        title: "Distance", value: display.distance(metrics.distance), color: Theme.Metric.distance,
                        size: .medium, identifier: "session.summary.distance")
                    MetricValue(
                        title: "Moving", value: Formatting.elapsed(metrics.movingTime), color: Theme.Metric.time,
                        size: .medium, identifier: "session.summary.moving")
                    MetricValue(
                        title: "Average", value: display.speed(metrics.averageSpeed), color: Theme.Metric.speed,
                        size: .medium, identifier: "session.summary.average")
                    speedTile(
                        "Max 10 s", value: metrics.maxSpeed10s, range: metrics.maxSpeed10sRange, analysis: analysis,
                        scroll: scroll)
                }
                Divider()
                LazyVGrid(columns: tileColumns(4), alignment: .leading, spacing: 12) {
                    MetricValue(
                        title: "Total time", value: Formatting.elapsed(analysis.current.selection.retainedDuration),
                        color: Theme.Metric.time, size: .small, identifier: "stat.Total time")
                    speedTile(
                        "Max 2 s", value: metrics.maxSpeed2s, range: metrics.maxSpeed2sRange, size: .small,
                        analysis: analysis, scroll: scroll)
                    if metrics.heartRateAverage != nil {
                        heartRateTile("Avg HR", spoken: "Average heart rate", bpm: metrics.heartRateAverage)
                        heartRateTile("Max HR", spoken: "Maximum heart rate", bpm: metrics.heartRateMax)
                    }
                }
            }
            .padding(.vertical, 4)
        }
        .listSectionSpacing(10)
        .id("session.summary")
    }

    @ViewBuilder
    private func content(_ analysis: Analysis, scroll: ScrollViewProxy) -> some View {
        let sport = analysis.session.meta.sport
        let display = analysis.display
        let selectedTrack = analysis.current.selection.track
        let metrics = analysis.current.selection.replay.metrics
        let replayData = analysis.current.replayData
        let strokeIntervals = analysis.strokes?.strokeIntervals ?? []
        let timeAxis = SessionTimeTicks(
            duration: replayData.timeline.duration,
            latestSample: max(
                ChartSeries.visibleEnd(selectedTrack.hr, time: \.t),
                analysis.hasMotion ? ChartSeries.visibleEnd(analysis.strokes?.rateSeries ?? [], time: \.t) : 0
            )
        )
        let summaryFirst = Self.leadsWithSummary(panelDetent)
        ThemedList {
            // Lead with the completed outing. The low detent keeps playback within reach and
            // moves the totals just below it, so they stay one scroll away at every height.
            if summaryFirst {
                summarySection(analysis, scroll: scroll)
            }

            if !current.details.notes.isEmpty {
                Section("Notes") {
                    Text(current.details.notes)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("session.notes")
                }
            }

            if !replayData.timeline.removedIntervals.isEmpty {
                Section {
                    ForEach(replayData.timeline.removedIntervals, id: \.self) { range in
                        let start = SessionReplayView.Highlight.time(range.lowerBound)
                        let end = SessionReplayView.Highlight.time(range.upperBound)
                        Label("\(start) to \(end)", systemImage: "scissors")
                            .monospacedDigit()
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("\(start) to \(end)")
                            .accessibilityIdentifier("replay.removedInterval")
                    }
                } header: {
                    Text("Removed intervals")
                } footer: {
                    Text("Times follow the replay clock. Playback skips the removed intervals.")
                }
            }

            if !replayData.timeline.points.isEmpty || !strokeIntervals.isEmpty {
                SessionReplayView(
                    data: replayData, display: display, elapsed: $selectedReplayElapsed, isPlaying: $isPlaying,
                    highlight: replayHighlight, showsMap: false,
                    // The map's own label says it when there is a route.
                    showsNavigationNote: replayData.timeline.points.isEmpty, showsReadingsOnlyWhenActive: true,
                    timeAxis: timeAxis
                ) { time in
                    if replayHighlight?.range.contains(time) == false { replayHighlight = nil }
                }
                .id(analysis.source)
                .id("session.replay")
            }

            if !summaryFirst {
                summarySection(analysis, scroll: scroll)
            }

            if showsDebrief {
                SessionDebriefSection(
                    phase: debrief?.source == analysis.source ? debrief?.phase ?? .writing : .writing,
                    display: display, offersTitle: current.details.name.isEmpty && !current.detailsUnreadable
                ) { name in
                    isPlaying = false
                    suggestedName = SuggestedName(name: name)
                }
            }

            if sport == .motorboating {
                MotorboatDetailSection(
                    metrics: metrics, startedAt: analysis.session.startedAt, display: display, library: library)
            }

            if let categories = metrics.speedCategories {
                speedBests(categories, analysis: analysis, scroll: scroll)
            }

            if sport.isPaddling, let bests = metrics.paddlingBests {
                distanceBests(bests, analysis: analysis, scroll: scroll)
            }

            let heartRate = ChartSeries.heartRate(selectedTrack.hr, cuts: replayData.timeline.removedIntervals)
            if heartRate.reduce(0, { $0 + $1.count }) > 1 {
                let start = min(replayData.timeline.start / 60, heartRate.first?.first?.minutes ?? 0)
                let end = max(heartRate.last?.last?.minutes ?? 0, replayData.timeline.duration / 60)
                Section("Heart rate (bpm)") {
                    Chart {
                        ForEach(replayHighlight?.ranges ?? [], id: \.self) { range in
                            RectangleMark(
                                xStart: .value("Start", range.lowerBound / 60),
                                xEnd: .value("End", range.upperBound / 60)
                            )
                            .foregroundStyle(Color.accentColor.opacity(0.2))
                        }
                        ForEach(heartRate.indices, id: \.self) { index in
                            ForEach(heartRate[index]) { point in
                                if heartRate[index].count == 1 {
                                    PointMark(x: .value("Minutes", point.minutes), y: .value("bpm", point.value))
                                        .foregroundStyle(Theme.Metric.heartRate)
                                } else {
                                    LineMark(
                                        x: .value("Minutes", point.minutes), y: .value("bpm", point.value),
                                        series: .value("Span", index)
                                    )
                                    .foregroundStyle(Theme.Metric.heartRate)
                                }
                            }
                        }
                    }
                    .chartXScale(domain: start...end)
                    .chartYScale(domain: .automatic(includesZero: false))
                    .sessionTimeAxis(timeAxis, endSeconds: end * 60)
                    .frame(height: 140)
                }
            }

            if !analysis.current.zoneDurations.isEmpty {
                Section {
                    ForEach(HeartRateZones.Zone.allCases, id: \.self) { zone in
                        LabeledContent {
                            Text(Formatting.elapsed(analysis.current.zoneDurations[zone, default: 0]))
                                .monospacedDigit()
                        } label: {
                            Text("Zone \(zone.rawValue)")
                        }
                    }
                } header: {
                    Text("Time in heart rate zones")
                } footer: {
                    Text("Maximum \(analysis.current.heartRateZones.maximum) bpm. Pauses and gaps are left out.")
                        .accessibilityIdentifier("session.heartRateZones.maximum")
                }
            }

            if let strokes = analysis.strokes {
                strokeSection(strokes, analysis: analysis, replayData: replayData, timeAxis: timeAxis)
            }

            SessionMomentsSection(
                presentation: analysis.current, source: analysis.source, display: display,
                highlightedTitle: replayHighlight?.title, strokeIntervals: strokeIntervals,
                windEditable: !current.detailsUnreadable,
                saveWind: { value in
                    try library.updateWind(value, sessionId: analysis.session.meta.sessionId, folder: item.entry.folder)
                    self.analysis?.source.windFromDegreesTrue = value
                    if replayHighlight?.eventTime != nil { replayHighlight = nil }
                },
                windChanged: {
                    if replayHighlight?.eventTime != nil { replayHighlight = nil }
                },
                select: { selectHighlight($0, scroll: scroll) })

            if !metrics.laps.isEmpty {
                Section("Laps") {
                    ForEach(metrics.laps + [metrics.currentLap], id: \.index) { lap in
                        let title = "Lap \(lap.index)"
                        let row = HStack {
                            Text(title).font(.body.weight(.medium))
                            if lap.isAuto { Text("auto").font(.caption).foregroundStyle(.secondary) }
                            Spacer()
                            Text(display.distance(lap.distance)).monospacedDigit()
                            Text(Formatting.elapsed(lap.movingTime)).monospacedDigit().foregroundStyle(.secondary)
                                .frame(minWidth: 56, alignment: .trailing)
                        }
                        if lap.start <= lap.end, !replayData.timeline.points.isEmpty {
                            Button {
                                selectRange(lap.start...lap.end, title: title, data: replayData, scroll: scroll)
                            } label: {
                                row.contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                            .accessibilityHint("Show this interval in replay")
                            .accessibilityAddTraits(replayHighlight?.title == title ? .isSelected : [])
                            .accessibilityIdentifier("replay.lap.\(lap.index)")
                        } else {
                            row
                        }
                    }
                }
            }

            // Trim and export live in the toolbar's menus; what they report shows here.
            if analysis.current.summary.trimUnavailable || current.detailsUnreadable || rawExportProgress != nil
                || rawExportError != nil
            {
                Section {
                    if current.detailsUnreadable {
                        Label(
                            "This session's name and notes were saved by a newer version of MadeGood. Update the app to see or edit them.",
                            systemImage: "exclamationmark.triangle"
                        )
                        .font(.footnote)
                    }
                    if analysis.current.summary.trimUnavailable {
                        Label(
                            "Couldn't read the saved trim. Showing the original recording.",
                            systemImage: "exclamationmark.triangle"
                        )
                        .font(.footnote)
                        Button("Restore Original") { restoreOriginal(analysis) }
                    }
                    if let rawExportProgress {
                        HStack {
                            Label("Preparing raw recording…", systemImage: "doc.zipper")
                            Spacer()
                            ProgressView(value: rawExportProgress).frame(width: 60)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("export.raw.progress")
                    }
                    if let rawExportError {
                        Text(rawExportError)
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("export.raw.error")
                    }
                }
            }

            Section {
                if analysis.session.meta.endedAt == nil {
                    Label(
                        "This recording did not stop cleanly; it holds everything saved before it ended.",
                        systemImage: "exclamationmark.triangle"
                    )
                    .font(.footnote)
                }
                // Details of the recording itself, for when a number looks wrong.
                DisclosureGroup("Recording details") {
                    LabeledContent("Device", value: analysis.session.meta.device.model)
                    LabeledContent("GPS fixes", value: "\(selectedTrack.gps.count) (\(metrics.rejectedFixes) rejected)")
                }
                .accessibilityIdentifier("session.recordingDetails")
            }
        }
        .contentMargins(.top, 4, for: .scrollContent)
        .onChange(of: analysis.trim) { _, trim in
            if trim != nil {
                scroll.scrollTo("session.summary", anchor: .top)
            }
        }
    }

    /// Paddling: stroke totals and the stroke rate over time (docs/metrics.md "Strokes").
    @ViewBuilder
    private func strokeSection(
        _ strokes: StrokeAnalysis, analysis: Analysis, replayData: SessionReplayView.Data, timeAxis: SessionTimeTicks
    ) -> some View {
        let display = analysis.display
        let distance = analysis.current.selection.replay.metrics.distance
        Section {
            if !analysis.hasMotion {
                Label("No wrist motion was recorded, so strokes aren't available.", systemImage: "waveform.slash")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                LazyVGrid(columns: tileColumns(3), alignment: .leading, spacing: 14) {
                    strokeTile("Strokes", value: LiveDisplay.strokeCount(strokes.strokeCount))
                    strokeTile("Avg stroke rate", value: LiveDisplay.strokeRate(strokes.averageStrokeRate))
                    strokeTile(
                        "Per stroke",
                        value: display.distancePerStroke(distance: distance, strokes: strokes.strokeCount),
                        color: Theme.Metric.distance)
                    if let balance = strokes.sideBalance {
                        let first = Int((balance * 100).rounded())
                        strokeTile("Side switches", value: "\(strokes.sideSwitches)")
                        strokeTile("Side balance", value: "\(first) / \(100 - first) %")
                    }
                }
                .padding(.vertical, 6)
                let spans = ChartSeries.strokeRate(strokes.rateSeries)
                if spans.reduce(0, { $0 + $1.count }) > 1 {
                    let start = min(replayData.timeline.start / 60, spans.first?.first?.minutes ?? 0)
                    let end = max(spans.last?.last?.minutes ?? 0, replayData.timeline.duration / 60)
                    Chart {
                        ForEach(replayHighlight?.ranges ?? [], id: \.self) { range in
                            RectangleMark(
                                xStart: .value("Start", range.lowerBound / 60),
                                xEnd: .value("End", range.upperBound / 60)
                            )
                            .foregroundStyle(Color.accentColor.opacity(0.2))
                        }
                        ForEach(spans.indices, id: \.self) { index in
                            ForEach(spans[index]) { point in
                                LineMark(
                                    x: .value("Minutes", point.minutes), y: .value("spm", point.value),
                                    series: .value("Span", index)
                                )
                                .foregroundStyle(Color.accentColor)
                            }
                        }
                    }
                    .chartXScale(domain: start...end)
                    .chartYScale(domain: .automatic(includesZero: false))
                    .sessionTimeAxis(timeAxis, endSeconds: end * 60)
                    .chartYAxisLabel("spm")
                    .frame(height: 140)
                    .accessibilityIdentifier("chart.strokeRate")
                }
            }
        } header: {
            Text("Strokes")
        } footer: {
            if analysis.hasMotion, strokes.sideBalance != nil {
                Text("Side balance is the share of strokes on the side paddled first, then on the other side.")
            }
        }
        .id("session.strokes")
    }

    /// A heart-rate figure under a short title that fits four across, read out in full.
    private func heartRateTile(_ title: String, spoken: String, bpm: Double?) -> some View {
        let value = LiveDisplay.heartRate(bpm)
        return MetricValue(title: title, value: value, color: Theme.Metric.heartRate, size: .small)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(spoken)
            .accessibilityValue(value)
            .accessibilityIdentifier("stat.\(spoken)")
    }

    private func strokeTile(_ title: String, value: String, color: Color = .secondary) -> some View {
        MetricValue(title: title, value: value, color: color, size: .medium, identifier: "stat.\(title)")
    }

    private func exportGPX(_ analysis: Analysis) {
        isPlaying = false
        let track = analysis.current.selection.track
        let name = "\(track.sport.rawValue)-\(Int(track.startedAt.timeIntervalSince1970)).gpx"
        do {
            let url = try ExportFiles.url(named: name)
            let title = current.details.name
            try GPXWriter(name: title.isEmpty ? nil : title).data(for: analysis.current.selection).write(
                to: url, options: .atomic)
            share = ShareFile(url: url)
        } catch {
            operationError = "Couldn't export this GPX file."
        }
    }

    private func exportZip() {
        isPlaying = false
        rawExportProgress = 0
        rawExportError = nil
        let folder = item.entry.folder
        Task {
            defer { rawExportProgress = nil }
            do {
                let url = try await ZipExport.zipRecording(folder: folder) { fraction in
                    Task { @MainActor in
                        if rawExportProgress != nil { rawExportProgress = fraction }
                    }
                }
                share = ShareFile(url: url)
            } catch {
                rawExportError = "Couldn't prepare the raw recording. Part of it could not be read; try again."
            }
        }
    }
}

/// Chart points, averaged into at most ~300 buckets so long sessions stay light.
enum ChartSeries {
    /// A single sample cannot draw a line, so it must not change other charts' units.
    static func visibleEnd<Sample>(_ samples: [Sample], time: KeyPath<Sample, Double>) -> Double {
        guard samples.count > 1, let last = samples.last else { return 0 }
        return last[keyPath: time]
    }

    struct Point: Identifiable {
        var id: Double { minutes }
        var minutes: Double
        var value: Double
    }

    static func heartRate(_ samples: [HRSample], cuts: [ClosedRange<Double>]) -> [[Point]] {
        var start = samples.startIndex
        var spans: [[Point]] = []
        for cut in cuts {
            let split = samples[start...].firstIndex { $0.t >= cut.upperBound } ?? samples.endIndex
            spans.append(bucket(samples[start..<split].map { ($0.t, $0.bpm) }))
            start = split
        }
        spans.append(bucket(samples[start...].map { ($0.t, $0.bpm) }))
        return spans.filter { !$0.isEmpty }
    }

    /// Stroke-rate points split at pauses (no point for 20 s), so a line never bridges one.
    static func strokeRate(_ points: [StrokeAnalysis.RatePoint]) -> [[Point]] {
        var spans: [[(t: Double, value: Double)]] = []
        var last: Double?
        for point in points {
            if let last, point.t - last <= 20 {
                spans[spans.count - 1].append((point.t, point.strokeRate))
            } else {
                spans.append([(point.t, point.strokeRate)])
            }
            last = point.t
        }
        let total = max(1, points.count)
        return spans.map { bucket($0, maxPoints: max(2, 300 * $0.count / total)) }
    }

    static func bucket(_ values: [(t: Double, value: Double)], maxPoints: Int = 300) -> [Point] {
        guard !values.isEmpty else { return [] }
        let size = max(1, values.count / maxPoints)
        return stride(from: 0, to: values.count, by: size).map { start in
            let slice = values[start..<min(start + size, values.count)]
            let t = slice.reduce(0) { $0 + $1.t } / Double(slice.count)
            let v = slice.reduce(0) { $0 + $1.value } / Double(slice.count)
            return Point(minutes: t / 60, value: v)
        }
    }
}

/// The system share sheet for one file (AirDrop, Files, Mail). `onComplete` runs once the
/// chosen activity has finished with the file, or the sheet was dismissed without one.
struct ShareSheet: UIViewControllerRepresentable {
    let url: URL
    var onComplete: () -> Void = {}

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in onComplete() }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
