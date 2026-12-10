/// What the on-device session debrief is told about a session (docs/session-debrief.md):
/// numbers the app has already computed, each under a fact ID, plus a few plain notes.
///
/// It holds only durations, distances, speeds, counts, percentages and angles on the
/// session clock. It never holds positions, fixes, place names, dates, times of day,
/// device names, session IDs or other identifiers, and it leaves out heart rate. Values
/// are SI (m, s, m/s); the app formats them in the user's units when it fills them in.
public struct DebriefInput: Sendable, Hashable, Codable {
    /// How a fact's value is measured, and so how the app writes it.
    public enum Kind: String, Sendable, Hashable, Codable, CaseIterable {
        /// Meters.
        case distance
        /// Seconds.
        case duration
        /// Meters per second.
        case speed
        /// A whole number.
        case count
        /// 0–100.
        case percent
        /// Degrees.
        case angle
        /// Strokes per minute.
        case strokeRate
        /// Meters, written in short units (m or ft): distance per stroke.
        case shortLength
        /// A lap's 1-based number, written "lap 3".
        case lapNumber
    }

    public struct Fact: Sendable, Hashable, Codable {
        /// Lowercase letters, digits and underscores; the model names a fact by its ID.
        public var id: String
        /// What the number is, in words, for the model.
        public var label: String
        public var kind: Kind
        /// SI, or as `kind` says.
        public var value: Double

        public init(id: String, label: String, kind: Kind, value: Double) {
            self.id = id
            self.label = label
            self.kind = kind
            self.value = value
        }
    }

    /// Bumped when the facts or prompt change, so cached debriefs are not reused.
    public static let version = 2
    /// At most this many laps get their own figures, to stay well inside the model's
    /// context. The lap count and the fastest and slowest lap always cover every lap.
    public static let maximumLaps = 12

    /// Laps shorter than this, s, get no figures and are not ranked: a few seconds of a
    /// just-started lap says nothing, and a lap that can be compared can also be ranked.
    public static let minimumLapTime = 60.0

    public var sport: Sport
    public var facts: [Fact]
    /// Context without numbers, such as where the wind direction came from.
    public var notes: [String]

    public init(sport: Sport, facts: [Fact], notes: [String]) {
        self.sport = sport
        self.facts = facts
        self.notes = notes
    }

    public func fact(_ id: String) -> Fact? { facts.first { $0.id == id } }
}

extension DebriefInput {
    /// The debrief input for a selection, from the same analyses the session screen shows.
    /// `windFromDegreesTrue` is the wind the user entered, if any; `strokes` is the
    /// selection's stroke analysis for the paddling sports.
    public init(selection: SessionSelection, windFromDegreesTrue: Double? = nil, strokes: StrokeAnalysis? = nil) {
        let sport = selection.track.sport
        self.init(
            sport: sport, metrics: selection.replay.metrics, totalTime: selection.retainedDuration,
            sailing: sport == .sailing ? selection.sailingAnalysis(windFromDegreesTrue: windFromDegreesTrue) : nil,
            strokes: sport.isPaddling ? strokes : nil,
            windsurf: selection.windsurfAnalysis(windFromDegreesTrue: windFromDegreesTrue))
    }

    /// Builds the input from computed results. Only the fields read here reach the model:
    /// never `metrics.latitude`, `longitude`, `course` or heart rate.
    public init(
        sport: Sport, metrics: LiveMetrics, totalTime: Double, sailing: SailingAnalysis?, strokes: StrokeAnalysis?,
        windsurf: WindsurfAnalysis?
    ) {
        var builder = Builder()
        var notes = ["Sport: \(Self.sportName(sport))."]

        // Equal times invite "pauses beyond" claims; say there were none instead.
        if totalTime - metrics.movingTime < 1 {
            notes.append("There were no pauses.")
        } else {
            builder.add("total_time", "Total time, including pauses", .duration, totalTime)
        }
        builder.add("moving_time", "Moving time", .duration, metrics.movingTime)
        builder.add("distance", "Distance", .distance, metrics.distance)
        builder.add("average_speed", "Average speed while moving", .speed, metrics.averageSpeed)
        builder.add("max_speed_10s", "Best 10-second average speed", .speed, metrics.maxSpeed10s)
        builder.add("max_speed_2s", "Best 2-second average speed", .speed, metrics.maxSpeed2s)
        if sport == .motorboating {
            builder.add("under_way_time", "Time under way", .duration, metrics.underWayTime)
        }

        if !metrics.laps.isEmpty {
            let laps = metrics.laps + [metrics.currentLap]
            builder.add("lap_count", "Number of laps", .count, Double(laps.count))
            // One set of laps for both the figures and the ranking, so a lap the model can
            // compare is never left out of "fastest".
            let described = laps.filter { $0.movingTime >= Self.minimumLapTime && $0.averageSpeed != nil }
            for lap in described.prefix(Self.maximumLaps) {
                let id = "lap_\(lap.index)"
                builder.add("\(id)_distance", "Lap \(lap.index) distance", .distance, lap.distance)
                builder.add("\(id)_moving_time", "Lap \(lap.index) moving time", .duration, lap.movingTime)
                builder.add("\(id)_average_speed", "Lap \(lap.index) average speed", .speed, lap.averageSpeed)
            }
            // Ranked against every lap the session screen lists, short ones included: a
            // short lap that is faster (or reads the same) means no lap is named fastest.
            // It takes two laps of a minute or more to name either.
            let speeds = laps.compactMap { lap in lap.averageSpeed.map { (index: lap.index, speed: $0) } }
            let ranked = described.count >= 2 ? Set(described.map(\.index)) : []
            if let fastest = Self.unmatched(speeds, by: >), ranked.contains(fastest) {
                builder.add("fastest_lap", "Lap with the highest average speed", .lapNumber, Double(fastest))
            }
            if let slowest = Self.unmatched(speeds, by: <), ranked.contains(slowest) {
                builder.add("slowest_lap", "Lap with the lowest average speed", .lapNumber, Double(slowest))
            }
            if described.count < laps.count {
                notes.append("Laps shorter than a minute have no figures and are never named fastest or slowest.")
            }
            if described.count > Self.maximumLaps {
                notes.append(
                    "Figures are listed for the first laps only; the fastest and slowest lap cover every lap of a minute or more."
                )
            }
            let auto = laps.contains(where: \.isAuto)
            notes.append(auto ? "Some laps were closed automatically by distance." : "Laps were marked by hand.")
        }

        if let categories = metrics.speedCategories {
            builder.add("best_5x10s", "Average of the best 10 seconds of five runs", .speed, categories.best5x10s)
            builder.add("best_100m", "Best 100 m average speed", .speed, categories.best100m?.speed)
            builder.add("best_500m", "Best 500 m average speed", .speed, categories.best500m?.speed)
            builder.add("best_nautical_mile", "Best nautical mile average speed", .speed, categories.nauticalMile?.speed)
            builder.add("best_hour", "Best hour average speed", .speed, categories.hour?.speed)
            builder.add("alpha_500", "Best Alpha 500 (out and back through one turn)", .speed, categories.alpha500?.speed)
        }

        if let windsurf {
            if let planing = windsurf.planing, planing.observedTime > 0 {
                builder.add("planing_time", "Time planing", .duration, planing.time)
                builder.add("planing_share", "Share of observed time planing", .percent, planing.fraction * 100)
            }
            builder.add("estimated_gybes", "Estimated gybes", .count, windsurf.estimatedGybeCount.map(Double.init))
        }

        if let sailing { Self.addSailing(sailing, to: &builder, notes: &notes) }
        if let strokes { Self.addStrokes(strokes, to: &builder) }

        self.init(sport: sport, facts: builder.facts, notes: notes)
    }

    private static func addSailing(_ sailing: SailingAnalysis, to builder: inout Builder, notes: inout [String]) {
        switch sailing.windSource {
        case .user: notes.append("The sailor entered the wind direction.")
        case .estimate: notes.append("The wind direction was estimated from the track.")
        case .none:
            notes.append("The wind direction is unknown, so tacks and gybes were not looked for.")
            return
        }
        let maneuvers = sailing.maneuvers
        func addTurns(_ turns: [SailingManeuver], id: String, name: String) {
            builder.add("\(id)_count", "Number of \(name)s", .count, Double(turns.count))
            guard !turns.isEmpty else { return }
            builder.add("\(id)_average_duration", "Average \(name) duration", .duration, mean(turns.map(\.duration)))
            builder.add(
                "\(id)_average_speed_loss", "Average speed lost in a \(name)", .percent,
                mean(turns.compactMap(\.speedLossPercent)))
            builder.add("\(id)_average_turn_angle", "Average \(name) turn angle", .angle, mean(turns.compactMap(\.turnAngle)))
        }
        if sailing.windResolved {
            addTurns(maneuvers.filter { $0.event.type == .tack }, id: "tack", name: "tack")
            addTurns(maneuvers.filter { $0.event.type == .gybe }, id: "gybe", name: "gybe")
            builder.add("upwind_vmg", "Average upwind VMG", .speed, sailing.upwindVMG)
            builder.add("downwind_vmg", "Average downwind VMG", .speed, sailing.downwindVMG)
            builder.add("pointing_angle", "Average angle to the true wind upwind", .angle, sailing.pointingAngle)
            for (id, name, totals) in [
                ("starboard", "starboard tack", sailing.starboard), ("port", "port tack", sailing.port),
            ] where totals.time > 0 {
                builder.add("\(id)_time", "Time on \(name)", .duration, totals.time)
                builder.add("\(id)_distance", "Distance on \(name)", .distance, totals.distance)
            }
        } else {
            notes.append("Which side the wind came from is unknown, so tacks and gybes are not told apart.")
            addTurns(maneuvers, id: "turn", name: "tack or gybe")
            builder.add("axis_vmg", "Average VMG along the wind axis", .speed, sailing.axisVMG)
            builder.add("axis_angle", "Average angle to the wind axis", .angle, sailing.axisAngle)
        }
    }

    private static func addStrokes(_ strokes: StrokeAnalysis, to builder: inout Builder) {
        guard strokes.strokeCount > 0 else { return }
        builder.add("stroke_count", "Strokes", .count, Double(strokes.strokeCount))
        builder.add("average_stroke_rate", "Average stroke rate", .strokeRate, strokes.averageStrokeRate)
        builder.add("distance_per_stroke", "Distance per stroke", .shortLength, strokes.distancePerStroke)
        if let balance = strokes.sideBalance {
            builder.add("first_side_share", "Share of strokes on the side paddled first", .percent, balance * 100)
        }
        // Halves of the paddling time, not of the clock: a trim or a pause doesn't move them.
        if let halves = strokes.rateHalves {
            builder.add("stroke_rate_first_half", "Average stroke rate in the first half", .strokeRate, halves.first)
            builder.add("stroke_rate_second_half", "Average stroke rate in the second half", .strokeRate, halves.second)
        }
    }

    /// The lap whose speed comes first by `order` (`>` for the fastest), when it reads
    /// differently from every other lap's in every speed unit the app shows; nil with fewer
    /// than two laps or a tie as the user would read it, in any unit.
    static func unmatched(_ laps: [(index: Int, speed: Double)], by order: (Double, Double) -> Bool) -> Int? {
        guard laps.count >= 2, let top = laps.min(by: { order($0.speed, $1.speed) }) else { return nil }
        for unit in SpeedUnit.allCases {
            let text = unit.display(top.speed).text
            if laps.contains(where: { $0.index != top.index && unit.display($0.speed).text == text }) { return nil }
        }
        return top.index
    }

    private static func mean(_ values: [Double]) -> Double? {
        values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
    }

    static func sportName(_ sport: Sport) -> String {
        switch sport {
        case .sailing: "sailing"
        case .windsurfing: "windsurfing"
        case .motorboating: "motorboating"
        case .kayak: "kayaking"
        case .canoe: "canoeing"
        case .sup: "stand-up paddleboarding"
        }
    }

    /// Facts with a finite value, in order, each ID once.
    private struct Builder {
        var facts: [Fact] = []

        mutating func add(_ id: String, _ label: String, _ kind: Kind, _ value: Double?) {
            guard let value, value.isFinite, value >= 0, !facts.contains(where: { $0.id == id }) else { return }
            facts.append(Fact(id: id, label: label, kind: kind, value: value))
        }
    }
}

extension DebriefInput {
    /// A stable key for this input: the same session analyzed the same way gives the same
    /// key on every launch (FNV-1a over a canonical text), so a cached debrief is reused
    /// only for exactly these numbers.
    public var cacheKey: String {
        var text = "v\(Self.version)|\(sport.rawValue)"
        for fact in facts {
            text += "|\(fact.id):\(fact.kind.rawValue):\(fact.value.bitPattern)"
        }
        for note in notes { text += "|\(note)" }
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        let hex = String(hash, radix: 16)
        return String(repeating: "0", count: 16 - hex.count) + hex
    }
}
