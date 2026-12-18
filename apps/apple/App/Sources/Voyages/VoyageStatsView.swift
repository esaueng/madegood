#if MADEGOOD_VOYAGES
    import SwiftUI
    import WaterKit

    /// A voyage's stats (#122, docs/voyage-log.md, "Voyage stats"): distance, time under way,
    /// under sail and under engine, average and max speed, nights at sea and the day's
    /// runs, in the sailing units.
    struct VoyageStatsView: View {
        let voyage: Voyage
        let recorder: VoyageRecorder
        @State private var stats: VoyageStats?
        @State private var loadError: String?

        private var display: LiveDisplay { UserSettings.display(for: .sailing) }

        var body: some View {
            ThemedList {
                if let stats {
                    Section {
                        row("Distance", display.distance.display(stats.distance).text, id: "distance")
                        row("Time under way", Formatting.duration(stats.timeUnderway), id: "timeUnderway")
                        row("Under sail", Formatting.duration(stats.timeUnderSail), id: "underSail")
                        row("Under engine", Formatting.duration(stats.timeUnderEngine), id: "underEngine")
                        row("Average speed", speed(stats.averageSpeed), id: "average")
                        row("Max speed", speed(stats.maxSpeed), id: "max")
                        row("Nights at sea", stats.nightsAtSea.formatted(), id: "nights")
                    } footer: {
                        Text(
                            "Distance follows the saved positions, leaving out stops and capture gaps. Speeds are GPS speeds; the max is the best minute. Time under engine comes from the log, with the engine off until an entry says it’s on."
                        )
                    }
                    if !stats.daysRuns.isEmpty {
                        Section("Day’s Runs, Noon to Noon") {
                            ForEach(stats.daysRuns, id: \.start) { run in
                                LabeledContent {
                                    Text(display.distance.display(run.distance).text)
                                } label: {
                                    // Noon on the first day to noon on the next.
                                    let start = Date(timeIntervalSince1970: run.start)
                                    let end = start.addingTimeInterval(86_400)
                                    Text(
                                        "\(start.formatted(.dateTime.month().day())) – \(end.formatted(.dateTime.month().day()))"
                                    )
                                }
                                .accessibilityIdentifier("voyage.stats.dayRun")
                            }
                        }
                    }
                } else if let loadError {
                    Label(loadError, systemImage: "exclamationmark.triangle")
                } else {
                    ProgressView()
                }
            }
            .navigationTitle("Voyage Stats")
            .navigationBarTitleDisplayMode(.inline)
            .task(id: voyage.legs.count) { load() }
        }

        private func speed(_ value: Double?) -> String {
            value.map { display.speed.display($0).text } ?? "–"
        }

        private func row(_ label: String, _ value: String, id: String) -> some View {
            LabeledContent(label, value: value)
                .accessibilityIdentifier("voyage.stats.\(id)")
        }

        private func load() {
            do {
                let legs = try voyage.legs.map { VoyageStats.Leg(leg: $0, track: try recorder.track(for: $0)) }
                stats = VoyageStats(
                    legs: legs, log: voyage.log, now: Date.now.timeIntervalSince1970,
                    utcOffset: { TimeInterval(TimeZone.current.secondsFromGMT(for: Date(timeIntervalSince1970: $0))) })
            } catch {
                loadError = "Couldn’t read the saved positions."
            }
        }
    }
#endif
