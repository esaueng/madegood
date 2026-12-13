import SwiftUI
import WaterKit

struct SessionMomentsSection: View {
    let presentation: SessionDetailView.Presentation
    let source: SessionLibrary.Source
    let display: LiveDisplay
    let highlightedTitle: String?
    let strokeIntervals: [PaddlingStrokeInterval]
    let windEditable: Bool
    let saveWind: (Double?) throws -> Void
    let windChanged: () -> Void
    let select: (SessionReplayView.Highlight) -> Void

    private var wind: Double? { source.windFromDegreesTrue }
    @State private var editingWind = false
    @State private var sailingResult: (request: SailingRequest, analysis: SailingAnalysis)?
    /// Fetched forecasts and fetch state per query; only the one for the displayed
    /// selection is shown, so a trimmed or edited selection in another area or on another
    /// day asks again, and a late answer for an earlier selection stays with it.
    @State private var forecasts = SessionWeatherForecasts()

    private var forecastState: SessionWeatherForecasts.State { forecasts.state(for: forecastQuery) }

    private var forecastQuery: SessionWeatherWind.Query? {
        SessionWeatherWind.query(track: presentation.selection.track, duration: presentation.selection.duration)
    }

    /// The forecast for the displayed selection, if one has been fetched for it.
    private var currentForecast: SessionWeatherWind? { forecasts.wind(for: forecastQuery) }

    private struct SailingRequest: Equatable {
        let source: SessionLibrary.Source
        let wind: Double?
        let prior: Double?
    }

    var body: some View {
        let selection = presentation.selection
        let sport = selection.track.sport
        let splits = selection.replay.paddlingSplits
        if sport == .sailing {
            sailingSection
                .task(id: forecastQuery) { loadCachedForecast() }
                .task(id: forecasts.nextExpiry) {
                    guard let expiry = forecasts.nextExpiry else { return }
                    do {
                        while expiry > .now {
                            try await Task.sleep(for: .seconds(max(0, expiry.timeIntervalSinceNow)))
                        }
                        try Task.checkCancellation()
                        let now = Date.now
                        if let displayed = forecasts.comparison(for: forecastQuery), displayed.expiresAt <= now {
                            windChanged()
                        }
                        forecasts.prune(now: now)
                    } catch {}
                }
        } else if !splits.isEmpty {
            Section {
                ForEach(splits, id: \.index) { split in
                    let title = split.isComplete ? "Split \(split.index)" : "Split \(split.index) (partial)"
                    let distance = display.distance(split.distance)
                    let time = Formatting.elapsed(split.movingTime)
                    let speed = display.speed(split.averageSpeed)
                    momentRow(
                        title, id: "split.\(split.index)", detail: "\(distance) · \(time) moving · \(speed)"
                    ) {
                        select(
                            SessionReplayView.Highlight(
                                title: title, range: split.elapsedRange, ranges: split.movingRanges,
                                data: presentation.replayData))
                    }
                }
            } header: {
                Text("Moments")
            } footer: {
                Text("Splits every 1 km of moving distance.")
            }
        }
        if !strokeIntervals.isEmpty {
            Section {
                ForEach(strokeIntervals, id: \.index) { interval in
                    let title =
                        interval.isComplete
                        ? "Stroke interval \(interval.index)" : "Stroke interval \(interval.index) (partial)"
                    let strokes = interval.strokeCount == 1 ? "1 stroke" : "\(interval.strokeCount) strokes"
                    let detail =
                        interval.movingTime > 0
                        ? "\(strokes) · \(display.distance(interval.distance)) · \(Formatting.elapsed(interval.movingTime)) moving"
                        : strokes
                    momentRow(title, id: "strokeInterval.\(interval.index)", detail: detail) {
                        select(
                            SessionReplayView.Highlight(
                                title: title, range: interval.elapsedRange, ranges: interval.movingRanges,
                                data: presentation.replayData))
                    }
                }
            } header: {
                Text("Stroke intervals")
            } footer: {
                Text("Intervals every \(PaddlingStrokeInterval.targetStrokeCount) detected strokes.")
            }
        }
    }

    @ViewBuilder
    private var sailingSection: some View {
        let request = SailingRequest(source: sourceWithoutWind, wind: wind, prior: currentForecast?.fromDegrees)
        let current = sailingResult?.request == request ? sailingResult?.analysis : nil
        // A new wind or forecast prior for the same recording keeps the previous answer on
        // screen until the new one is ready. Swapping a long maneuver list for one progress
        // row collapsed the list, and the scroll position jumped when the rows came back.
        let analysis = current ?? (sailingResult?.request.source == request.source ? sailingResult?.analysis : nil)
        let isUpdating = current == nil && analysis != nil
        Section {
            Button {
                editingWind = true
            } label: {
                LabeledContent(windTitle(analysis), value: windText(analysis))
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(!windEditable)
            .accessibilityHint("Edit the wind direction used for this analysis")
            .accessibilityIdentifier("moments.wind.edit")
            .sheet(isPresented: $editingWind) {
                SessionWindEditor(wind: wind) { value in
                    guard wind != value else { return }
                    try saveWind(value)
                }
            }

            if let analysis {
                if analysis.windFrom == nil {
                    Text("Add a wind direction to look for tacks and gybes.").foregroundStyle(.secondary)
                } else {
                    if analysis.maneuvers.isEmpty {
                        Text("No tacks or gybes detected.").foregroundStyle(.secondary)
                    } else {
                        maneuverRows(analysis.maneuvers, resolved: analysis.windResolved)
                    }
                    vmgRows(analysis)
                }
            } else {
                ProgressView("Analyzing maneuvers")
            }
            forecastRow
            if wind == nil, let estimate = analysis?.estimate {
                DisclosureGroup("Wind estimate details") {
                    LabeledContent("Axis confidence", value: "\(Int((estimate.axisConfidence * 100).rounded()))%")
                    LabeledContent("Angle between legs", value: "\(Int(estimate.legAngle.rounded()))°")
                    if case .priorInconclusive(let prior) = estimate.side {
                        Text("Apple Weather’s \(Int(prior.rounded()) % 360)° is too far from either end of the axis to choose a side.")
                    }
                }
                .font(.subheadline)
            }
        } header: {
            HStack(spacing: 6) {
                Text("Moments")
                if isUpdating {
                    ProgressView()
                        .controlSize(.mini)
                        .accessibilityLabel("Updating maneuvers")
                        .accessibilityIdentifier("moments.updating")
                }
            }
        } footer: {
            Text(footer(analysis))
        }
        .task(id: request) {
            await analyzeSailing(request)
        }
    }

    /// Wind edits keep the previous result visible for the same recording and selection.
    private var sourceWithoutWind: SessionLibrary.Source {
        var result = source
        result.windFromDegreesTrue = nil
        return result
    }

    /// "Wind axis" while only the axis is known, else "True wind from".
    private func windTitle(_ analysis: SailingAnalysis?) -> String {
        guard wind == nil, let analysis, analysis.windSource == .estimate, !analysis.windResolved else {
            return "True wind from"
        }
        return "Wind axis"
    }

    private func windText(_ analysis: SailingAnalysis?) -> String {
        if let wind { return "\(wind.formatted(.number))°" }
        guard let analysis, analysis.windSource == .estimate, let estimate = analysis.estimate else {
            return "Optional"
        }
        let direction = Int(estimate.fromDegrees.rounded()) % 360
        guard analysis.windResolved else { return "\(direction)°/\((direction + 180) % 360)° (estimated)" }
        return "\(direction)° (estimated)"
    }

    private func footer(_ analysis: SailingAnalysis?) -> String {
        Self.windFooter(wind: wind, estimate: analysis?.estimate)
    }

    /// One short note on an estimated wind: how sure the axis is and, when it matters, why
    /// tacks and gybes are not told apart. Nothing once the user has entered a direction.
    static func windFooter(wind: Double?, estimate: WindEstimate?) -> String {
        guard wind == nil, let estimate else { return "" }
        let axis = "Wind estimated from your two most-sailed courses, ±\(Int(estimate.axisUncertainty.rounded()))°."
        switch estimate.side {
        case .resolvedByPrior:
            return axis + " Apple Weather chose the side."
        case .unresolved, .priorInconclusive:
            return axis + " Add a wind direction to tell tacks from gybes."
        }
    }

    @ViewBuilder
    private var forecastRow: some View {
        if let forecast = currentForecast {
            LabeledContent("Apple Weather wind") {
                Text("\(Int(forecast.fromDegrees.rounded()) % 360)° · \(display.speed(forecast.speed))")
                    .monospacedDigit()
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("moments.appleWeather.result")
            if let attribution = AppleWeatherAttribution.available {
                AppleWeatherAttributionLink(attribution: attribution)
            }
        } else if forecastQuery != nil {
            Button {
                Task { await fetchForecast() }
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(forecastState == .failed ? "Apple Weather unavailable. Try again" : "Compare with Apple Weather")
                        // Said before the tap: what leaves the phone.
                        Text("Shares an approximate area (~11 km) and time range with Apple")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if forecastState == .loading { ProgressView() }
                }
            }
            .disabled(forecastState == .loading)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("moments.appleWeather.fetch")
        }
    }

    @ViewBuilder
    private func vmgRows(_ analysis: SailingAnalysis) -> some View {
        if analysis.windResolved {
            if analysis.upwindVMG != nil || analysis.downwindVMG != nil {
                LabeledContent("VMG upwind", value: display.speed(analysis.upwindVMG))
                    .accessibilityIdentifier("moments.vmg.upwind")
                LabeledContent("VMG downwind", value: display.speed(analysis.downwindVMG))
                    .accessibilityIdentifier("moments.vmg.downwind")
                if let pointing = analysis.pointingAngle {
                    LabeledContent("Pointing", value: "\(Int(pointing.rounded()))° off the wind")
                        .accessibilityIdentifier("moments.pointing")
                }
            }
            ForEach([("Starboard tack", analysis.starboard), ("Port tack", analysis.port)], id: \.0) { name, totals in
                if totals.time > 0 {
                    let value = "\(Formatting.elapsed(totals.time)) · \(display.distance(totals.distance))"
                    LabeledContent(name, value: value)
                        .monospacedDigit()
                }
            }
        } else if let axisVMG = analysis.axisVMG {
            // Only the axis is known: figures that do not depend on the side.
            LabeledContent("VMG along the wind axis", value: display.speed(axisVMG))
                .accessibilityIdentifier("moments.vmg.axis")
            if let angle = analysis.axisAngle {
                LabeledContent("Angle to the axis", value: "\(Int(angle.rounded()))°")
                    .accessibilityIdentifier("moments.axisAngle")
            }
        }
    }

    private func maneuverRows(_ maneuvers: [SailingManeuver], resolved: Bool) -> some View {
        ForEach(maneuvers.indices, id: \.self) { index in
            let maneuver = maneuvers[index]
            let name = Self.maneuverName(maneuver, resolved: resolved)
            let title = "\(name) · \(SessionReplayView.Highlight.time(maneuver.event.t))"
            momentRow(title, id: "maneuver.\(index)", detail: Self.maneuverDetail(maneuver)) {
                select(
                    SessionReplayView.Highlight(
                        title: title, range: maneuver.range, eventTime: maneuver.event.t,
                        data: presentation.replayData))
            }
        }
    }

    /// "Tack" or "Gybe" only when the wind's side is known.
    static func maneuverName(_ maneuver: SailingManeuver, resolved: Bool) -> String {
        guard resolved else { return "Tack or gybe" }
        return maneuver.event.type == .tack ? "Tack" : "Gybe"
    }

    /// "Turn 92° · 0:06 · speed loss 41 %".
    static func maneuverDetail(_ maneuver: SailingManeuver) -> String {
        var parts: [String] = []
        if let angle = maneuver.turnAngle { parts.append("Turn \(Int(angle.rounded()))°") }
        parts.append(Formatting.duration(maneuver.duration))
        if let loss = maneuver.speedLossPercent { parts.append("speed loss \(Int(loss.rounded())) %") }
        return parts.joined(separator: " · ")
    }

    private func analyzeSailing(_ request: SailingRequest) async {
        let selection = presentation.selection
        let analysis = await Task.detached(priority: .userInitiated) {
            selection.sailingAnalysis(windFromDegreesTrue: request.wind, windPrior: request.prior)
        }.value
        guard !Task.isCancelled else { return }
        sailingResult = (request, analysis)
    }

    private func loadCachedForecast() {
        guard currentForecast == nil, AppleWeatherAttribution.available != nil, let query = forecastQuery,
            let cached = PhoneWeather.shared.cachedWind(for: query)
        else { return }
        completeForecast(query, with: cached)
    }

    private func completeForecast(_ query: SessionWeatherWind.Query, with result: SessionWeatherWind.Comparison) {
        if let expiresAt = AppleWeatherAttribution.displayExpiry(weatherExpiresAt: result.expiresAt) {
            forecasts.complete(query, with: .init(wind: result.wind, expiresAt: expiresAt))
        } else {
            forecasts.fail(query)
        }
    }

    private func fetchForecast() async {
        // The query is fixed now: the answer is filed under it even if the selection changes.
        guard let query = forecastQuery else { return }
        forecasts.start(query)
        do {
            let result = try await PhoneWeather.shared.wind(for: query)
            if AppleWeatherAttribution.available == nil { try await AppleWeatherAttribution.prepare() }
            completeForecast(query, with: result)
        } catch {
            forecasts.fail(query)
        }
    }

    private func momentRow(_ title: String, id: String, detail: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.body.weight(.medium))
                    Text(detail).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "arrow.up.left")
                    .font(.caption)
                    .foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title), \(detail)")
        .accessibilityHint("Show this interval in replay")
        .accessibilityAddTraits(highlightedTitle == title ? .isSelected : [])
        .accessibilityIdentifier("moments.\(id)")
    }
}

private struct SessionWindEditor: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var text = ""
    @State private var saveFailed = false
    let wind: Double?
    let apply: (Double?) throws -> Void

    private var numberFormat: FloatingPointFormatStyle<Double> {
        .number.locale(locale).grouping(.never)
    }

    private func direction(from input: String) -> Double? {
        let scanner = Scanner(string: input)
        scanner.locale = locale
        scanner.charactersToBeSkipped = nil
        guard let value = scanner.scanDouble(), scanner.isAtEnd, (0...360).contains(value) else { return nil }
        return value
    }

    var body: some View {
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = direction(from: input)
        let invalid = !input.isEmpty && value == nil
        NavigationStack {
            ThemedForm {
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("True wind from (degrees)")
                        TextField("Optional", text: $text)
                            .keyboardType(.decimalPad)
                            .accessibilityLabel("True wind from (degrees)")
                            .accessibilityIdentifier("moments.wind.direction")
                    }
                    if invalid {
                        Text("Enter a number from 0 to 360.")
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("moments.wind.invalid")
                    }
                } footer: {
                    Text(
                        "Enter degrees clockwise from true north. The saved track and synced session use this direction. Leave it blank to clear."
                    )
                }
            }
            .navigationTitle("Wind direction")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        do {
                            try apply(value)
                            dismiss()
                        } catch {
                            saveFailed = true
                        }
                    }
                    .disabled(invalid)
                    .accessibilityIdentifier("moments.wind.apply")
                }
            }
            .alert("Couldn't save the wind direction", isPresented: $saveFailed) {
                Button("OK") {}
            }
        }
        .onAppear { text = wind.map { $0.formatted(numberFormat) } ?? "" }
    }
}
