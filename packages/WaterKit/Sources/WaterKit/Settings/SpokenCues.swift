// Spoken cues (docs/metrics.md, "Spoken cues"): optional speech on laps, distance alerts
// and a timer that says the sport's headline values in the display units. The text and
// the timing live here, pure and testable; the apps only hand the text to the speech
// synthesizer (`CueSpeaker`).

/// One sport's spoken-cue triggers. All off by default; each trigger is its own setting.
public struct SpokenCueSettings: Sendable, Hashable {
    /// Speak when the user closes a lap.
    public var onLap: Bool
    /// Speak at each distance alert (needs the distance alert setting).
    public var onDistanceAlert: Bool
    /// Speak every this many minutes of session time; 0 for off.
    public var everyMinutes: Int
    /// Windsurfing: a haptic and a sentence at the end of each run (`RunCallouts`). Read and
    /// stored for windsurfing only.
    public var runCallouts: Bool

    public init(onLap: Bool = false, onDistanceAlert: Bool = false, everyMinutes: Int = 0, runCallouts: Bool = false) {
        self.onLap = onLap
        self.onDistanceAlert = onDistanceAlert
        self.everyMinutes = everyMinutes
        self.runCallouts = runCallouts
    }

    public static let off = SpokenCueSettings()

    /// Whether any trigger is on.
    public var isEnabled: Bool { onLap || onDistanceAlert || intervalSeconds != nil || runCallouts }

    /// Timed-cue intervals offered, in minutes (0 is off).
    public static let intervalChoices = [0, 1, 2, 5, 10, 15, 30]

    /// The timed-cue interval in seconds, or nil when off.
    public var intervalSeconds: Double? {
        everyMinutes > 0 ? Double(everyMinutes) * 60 : nil
    }

    // MARK: Storage

    /// Key names in the settings store, alongside `SportSettings.Key`.
    public enum Key {
        public static func onLap(_ sport: Sport) -> String { "settings.speakLaps.\(sport.rawValue)" }
        public static func onDistanceAlert(_ sport: Sport) -> String {
            "settings.speakDistanceAlerts.\(sport.rawValue)"
        }
        public static func everyMinutes(_ sport: Sport) -> String { "settings.speakEvery.\(sport.rawValue)" }
        /// Windsurfing only.
        public static let runCallouts = "settings.runCallouts.windsurfing"

        public static func all(_ sport: Sport) -> [String] {
            let keys = [onLap(sport), onDistanceAlert(sport), everyMinutes(sport)]
            return sport == .windsurfing ? keys + [runCallouts] : keys
        }
    }

    /// Reads one sport's triggers; missing or unreadable values are off, so settings from
    /// builds before spoken cues read as off.
    public init(sport: Sport, reading value: (String) -> Any?) {
        self = .off
        if let on = SportSettings.bool(value(Key.onLap(sport))) { onLap = on }
        if let on = SportSettings.bool(value(Key.onDistanceAlert(sport))) { onDistanceAlert = on }
        if let minutes = SportSettings.number(value(Key.everyMinutes(sport))), minutes.isFinite, minutes >= 0,
            minutes <= 240
        {
            everyMinutes = Int(minutes)
        }
        if sport == .windsurfing, let on = SportSettings.bool(value(Key.runCallouts)) { runCallouts = on }
    }

    /// Writes one sport's triggers; off is stored as no value.
    public func write(sport: Sport, to set: (String, Any?) -> Void) {
        set(Key.onLap(sport), onLap ? true : nil)
        set(Key.onDistanceAlert(sport), onDistanceAlert ? true : nil)
        set(Key.everyMinutes(sport), everyMinutes > 0 ? everyMinutes : nil)
        if sport == .windsurfing { set(Key.runCallouts, runCallouts ? true : nil) }
    }
}

/// What made a cue.
public enum SpokenCueTrigger: Sendable, Hashable {
    /// The user closed lap `index` (1 for the first lap).
    case lap(index: Int)
    /// The distance alert reached this milestone, m.
    case distanceAlert(distance: Double)
    /// The timer reached this much session time, s.
    case interval(elapsed: Double)
    /// Windsurfing runs ended (`RunCallouts`), oldest first: normally one; a stop that
    /// confirms a turn ends two on one fix, and they are said together.
    case runs([RunCallout])
    /// Live running bests beat stored personal records (`PersonalRecordWatch`). Spoken when
    /// any of the sport's cues is on; the alert's haptic does not depend on it.
    case personalRecord(PersonalRecordAlert)
}

/// The live values a cue may say, SI.
public struct SpokenCueValues: Sendable, Hashable {
    /// Session distance, m.
    public var distance: Double
    /// Current speed, m/s.
    public var speed: Double?
    /// Paddling stroke rate, strokes per minute.
    public var strokeRate: Double?
    /// Sailing VMG, m/s; nil without a wind estimate.
    public var vmg: Double?
    /// Best 10 s mean speed, m/s (windsurfing).
    public var best10s: Double?

    public init(
        distance: Double, speed: Double? = nil, strokeRate: Double? = nil, vmg: Double? = nil,
        best10s: Double? = nil
    ) {
        self.distance = distance
        self.speed = speed
        self.strokeRate = strokeRate
        self.vmg = vmg
        self.best10s = best10s
    }
}

/// The words of a spoken cue.
public enum SpokenCue {
    /// The sentence for `trigger`: a lead ("Lap 2", "20 minutes") for laps and timed cues,
    /// then the sport's headline values in the display units, comma separated. Distance
    /// alerts lead with the milestone instead of the live distance. Values not yet known
    /// (no speed, no stroke rate, no wind) are left out. Run callouts have their own sentence
    /// (`runs(_:speedUnit:)`).
    public static func text(
        for trigger: SpokenCueTrigger, sport: Sport, values: SpokenCueValues, speedUnit: SpeedUnit,
        distanceUnit: DistanceUnit
    ) -> String {
        var parts: [String] = []
        var distance = values.distance
        switch trigger {
        case .lap(let index): parts.append("Lap \(max(1, index))")
        case .interval(let elapsed): parts.append(duration(elapsed))
        case .distanceAlert(let milestone): distance = milestone
        case .runs(let callouts): return runs(callouts, speedUnit: speedUnit)
        case .personalRecord(let alert):
            return personalRecord(alert, sport: sport, speedUnit: speedUnit, distanceUnit: distanceUnit)
        }
        let distanceText = Self.distance(distance, unit: distanceUnit)
        parts.append(sport == .motorboating ? "trip \(distanceText)" : distanceText)
        if let speed = values.speed, speed.isFinite { parts.append(Self.speed(speed, unit: speedUnit)) }
        switch sport {
        case .kayak, .canoe, .sup:
            if let rate = values.strokeRate, rate.isFinite, rate > 0 {
                let whole = Int(rate.rounded())
                parts.append("\(whole) \(whole == 1 ? "stroke" : "strokes") a minute")
            }
        case .sailing:
            if let vmg = values.vmg, vmg.isFinite { parts.append("VMG \(Self.speed(vmg, unit: speedUnit))") }
        case .windsurfing:
            if let best = values.best10s, best.isFinite, best > 0 {
                // As in a run callout: the unit was just said with the speed.
                let saidSpeed = values.speed?.isFinite == true
                let value = saidSpeed ? number(speedUnit.display(best)) : Self.speed(best, unit: speedUnit)
                parts.append("ten second best \(value)")
            }
        case .motorboating:
            break
        }
        return parts.joined(separator: ", ")
    }

    /// A run callout. The record word sits next to the number it names, so the words caught
    /// in the wind still say which best it was:
    /// - no best: "Run 7, top 24.8 knots. Ten second best 23.1."
    /// - a new top speed (best 2 s): "New top speed. Run 8, 27.2 knots. Ten second best 23.1."
    /// - a new 10 s best: "Run 9, top 25 knots. New ten second best, 24.4."
    /// - both: "New top speed and ten second best. Run 10, 28 knots. Ten second 25.2."
    /// The 10 s best is in the same unit, so the unit is not repeated.
    public static func run(_ callout: RunCallout, speedUnit: SpeedUnit) -> String {
        runSentence(
            lead: "Run \(max(1, callout.number))", top: callout.top, fastestWord: "top",
            sessionBest10s: callout.sessionBest10s, isNewBest2s: callout.isNewBest2s,
            isNewBest10s: callout.isNewBest10s, speedUnit: speedUnit)
    }

    /// Runs that ended together, in one sentence so the latest is never dropped: one run is
    /// `run(_:speedUnit:)`; more are "Runs 6 and 7, fastest 25.1 knots. Ten second best
    /// 23.4.", with the fastest top, the 10 s best as of the latest run's end, and the record
    /// words of `run(_:speedUnit:)` when any of them set one ("New top speed. Runs 6 and 7,
    /// …", "…, fastest 25.1 knots. New ten second best, 23.4.").
    public static func runs(_ callouts: [RunCallout], speedUnit: SpeedUnit) -> String {
        guard let latest = callouts.last else { return "" }
        guard callouts.count > 1 else { return run(latest, speedUnit: speedUnit) }
        let numbers = callouts.map { "\(max(1, $0.number))" }
        let list = numbers.dropLast().joined(separator: ", ") + " and " + numbers[numbers.count - 1]
        let top = callouts.map(\.top).max() ?? latest.top
        return runSentence(
            lead: "Runs \(list)", top: top, fastestWord: "fastest", sessionBest10s: latest.sessionBest10s,
            isNewBest2s: callouts.contains(where: \.isNewBest2s),
            isNewBest10s: callouts.contains(where: \.isNewBest10s), speedUnit: speedUnit)
    }

    private static func runSentence(
        lead: String, top: Double, fastestWord: String, sessionBest10s: Double?, isNewBest2s: Bool,
        isNewBest10s: Bool, speedUnit: SpeedUnit
    ) -> String {
        let best10s = sessionBest10s.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        // A new 10 s best is only said with the value it names.
        let new10s = isNewBest10s && best10s != nil
        var text =
            switch (isNewBest2s, new10s) {
            case (true, true): "New top speed and ten second best. "
            case (true, false): "New top speed. "
            default: ""
            }
        // A lone run that set the top speed needs no "top": the lead just said it.
        let topWord = isNewBest2s && fastestWord == "top" ? "" : "\(fastestWord) "
        text += "\(lead), \(topWord)\(speed(top, unit: speedUnit))."
        if let best10s {
            let value = number(speedUnit.display(best10s))
            let tail =
                switch (isNewBest2s, new10s) {
                case (true, true): " Ten second \(value)."
                case (false, true): " New ten second best, \(value)."
                default: " Ten second best \(value)."
                }
            text += tail
        }
        return text
    }

    /// A new personal record (all-time, not this session's). It leads with "New personal
    /// best", which no other cue says, so it is never mistaken for a run callout's "New top
    /// speed" or "New ten second best" (session bests). Each record is named with its value:
    /// "New personal best. 500 meters in 2 minutes 5 seconds.", "New personal bests. Two
    /// second speed, 27.2 knots. Ten second speed, 24.4 knots." At most three are named; the
    /// rest are counted ("And 2 more.").
    public static func personalRecord(
        _ alert: PersonalRecordAlert, sport: Sport, speedUnit: SpeedUnit, distanceUnit: DistanceUnit
    ) -> String {
        let named = alert.kinds.prefix(Self.maxNamedRecords).compactMap { kind -> String? in
            guard let value = alert.values[kind], value.isFinite else { return nil }
            return recordPhrase(kind, value: value, speedUnit: speedUnit, distanceUnit: distanceUnit)
        }
        guard !named.isEmpty else { return "" }
        var text = alert.kinds.count == 1 ? "New personal best." : "New personal bests."
        for phrase in named { text += " \(phrase.prefix(1).uppercased())\(phrase.dropFirst())." }
        let more = alert.kinds.count - named.count
        if more > 0 { text += " And \(more) more." }
        return text
    }

    /// Records named in one sentence; more are counted.
    static let maxNamedRecords = 3

    private static func recordPhrase(
        _ kind: PersonalRecordKind, value: Double, speedUnit: SpeedUnit, distanceUnit: DistanceUnit
    ) -> String {
        func at(_ name: String) -> String { "\(name), \(speed(value, unit: speedUnit))" }
        switch kind {
        case .longestTime: return "longest session, \(duration(value))"
        case .longestDistance: return "farthest session, \(distance(value, unit: distanceUnit))"
        case .paddle500m: return "500 meters in \(clock(value))"
        case .paddle1km: return "1 kilometer in \(clock(value))"
        case .paddle5km: return "5 kilometers in \(clock(value))"
        case .speed2s: return at("two second speed")
        case .speed10s: return at("ten second speed")
        case .speed5x10s: return at("five by ten seconds")
        case .speed100m: return at("100 meters")
        case .speed500m: return at("500 meters")
        case .speedNauticalMile: return at("nautical mile")
        case .speed1h: return at("one hour")
        case .alpha500: return at("alpha 500")
        case .upwindVMG: return at("upwind VMG")
        }
    }

    /// A time to the second in words: "58 seconds", "2 minutes 5 seconds", "1 hour 2 minutes".
    public static func clock(_ seconds: Double) -> String {
        let total = seconds.isFinite ? max(0, Int(seconds.rounded())) : 0
        let (hours, minutes, rest) = (total / 3600, total % 3600 / 60, total % 60)
        func count(_ n: Int, _ unit: String) -> String { "\(n) \(unit)\(n == 1 ? "" : "s")" }
        var parts: [String] = []
        if hours > 0 { parts.append(count(hours, "hour")) }
        if minutes > 0 { parts.append(count(minutes, "minute")) }
        if rest > 0 || parts.isEmpty { parts.append(count(rest, "second")) }
        return parts.joined(separator: " ")
    }

    /// A representative cue for the settings' "Play a sample cue" button, in the sport's
    /// units, so volume and the route (AirPods or speaker) can be checked on shore: a lap
    /// cue, or a run callout for windsurfing with run callouts on. The values are made up.
    public static func sample(
        sport: Sport, runCallouts: Bool, speedUnit: SpeedUnit, distanceUnit: DistanceUnit
    ) -> String {
        let knot = 1852.0 / 3600
        if sport == .windsurfing, runCallouts {
            let run = SpeedRun(start: 0, end: 60, top: SpeedBest(speed: 24.8 * knot, range: 10...12))
            let callout = RunCallout(
                number: 1, run: run, sessionBest10s: 23.1 * knot, isNewBest2s: false, isNewBest10s: false)
            return self.run(callout, speedUnit: speedUnit)
        }
        let values: SpokenCueValues =
            switch sport {
            case .kayak, .canoe, .sup: SpokenCueValues(distance: 850, speed: 2, strokeRate: 60)
            case .sailing: SpokenCueValues(distance: 1852, speed: 6 * knot, vmg: 4 * knot)
            case .windsurfing: SpokenCueValues(distance: 5000, speed: 20 * knot, best10s: 23.1 * knot)
            case .motorboating: SpokenCueValues(distance: 9260, speed: 22 * knot)
            }
        return text(
            for: .lap(index: 1), sport: sport, values: values, speedUnit: speedUnit, distanceUnit: distanceUnit)
    }

    /// A distance in words, at the display precision without trailing zeros: "850 meters",
    /// "2 kilometers", "1.25 nautical miles".
    public static func distance(_ metres: Double, unit: DistanceUnit) -> String {
        let shown = unit.display(metres)
        let word: (singular: String, plural: String) =
            switch shown.symbol {
            case "m": ("meter", "meters")
            case "km": ("kilometer", "kilometers")
            case "nm": ("nautical mile", "nautical miles")
            case "mi": ("mile", "miles")
            default: (shown.symbol, shown.symbol)
            }
        return words(shown, word.singular, word.plural)
    }

    /// A speed in words: "7.4 kilometers an hour", "1 knot".
    public static func speed(_ metresPerSecond: Double, unit: SpeedUnit) -> String {
        let shown = unit.display(metresPerSecond)
        let word: (singular: String, plural: String) =
            switch unit {
            case .knots: ("knot", "knots")
            case .kilometresPerHour: ("kilometer an hour", "kilometers an hour")
            case .milesPerHour: ("mile an hour", "miles an hour")
            case .metresPerSecond: ("meter a second", "meters a second")
            }
        return words(shown, word.singular, word.plural)
    }

    /// Session time in words, whole minutes: "20 minutes", "1 hour 5 minutes", "2 hours".
    public static func duration(_ seconds: Double) -> String {
        let minutes = seconds.isFinite ? max(0, Int((seconds / 60).rounded())) : 0
        let hours = minutes / 60
        let rest = minutes % 60
        func count(_ n: Int, _ unit: String) -> String { "\(n) \(unit)\(n == 1 ? "" : "s")" }
        switch (hours, rest) {
        case (0, _): return count(rest, "minute")
        case (_, 0): return count(hours, "hour")
        default: return "\(count(hours, "hour")) \(count(rest, "minute"))"
        }
    }

    /// A negative value (VMG away from the wind) says "minus": a hyphen is read as "minus",
    /// "dash" or nothing depending on the voice.
    private static func words(_ shown: DisplayQuantity, _ singular: String, _ plural: String) -> String {
        let text = number(shown)
        let unit = abs(shown.value) == 1 ? singular : plural
        // `DecimalText` never prints "-0", so a value rounding to zero is said as "0".
        return text.hasPrefix("-") ? "minus \(text.dropFirst()) \(unit)" : "\(text) \(unit)"
    }

    private static func number(_ shown: DisplayQuantity) -> String {
        shown.value.isFinite ? DecimalText.fixed(shown.value, digits: shown.fractionDigits, trimZeros: true) : "0"
    }
}

/// Fires every `interval` seconds of session time (the timed-cue setting). A gap (the app
/// was suspended) fires once, for the last interval passed, like `DistanceAlert`.
public struct SpokenCueTimer: Sendable, Hashable {
    /// Seconds between cues.
    public let interval: Double
    /// How many intervals have passed.
    public private(set) var count = 0

    public init?(interval: Double?) {
        guard let interval, interval > 0, interval.isFinite else { return nil }
        self.interval = interval
    }

    /// Feeds the session time, s. Returns the time of the interval reached (a whole
    /// multiple of `interval`) when a new one was passed.
    public mutating func update(elapsed: Double) -> Double? {
        guard elapsed.isFinite else { return nil }
        let reached = Int((elapsed / interval + 1e-9).rounded(.down))
        guard reached > count else { return nil }
        count = reached
        return Double(reached) * interval
    }
}

/// What else may own the audio. Any of these silences cues: they are dropped, not queued.
public struct SpokenCueBlockers: Sendable, Hashable {
    /// A start countdown is running.
    public var countdown: Bool
    /// A man-overboard mark is active.
    public var manOverboard: Bool
    /// The anchor alarm is sounding.
    public var anchorAlarm: Bool
    /// The only output is the device speaker and it should stay quiet (the watch's water
    /// lock is on).
    public var speakerUnavailable: Bool

    public init(
        countdown: Bool = false, manOverboard: Bool = false, anchorAlarm: Bool = false,
        speakerUnavailable: Bool = false
    ) {
        self.countdown = countdown
        self.manOverboard = manOverboard
        self.anchorAlarm = anchorAlarm
        self.speakerUnavailable = speakerUnavailable
    }

    public static let none = SpokenCueBlockers()

    public var isBlocked: Bool { countdown || manOverboard || anchorAlarm || speakerUnavailable }
}

/// Decides which triggers become speech in one session.
public struct SpokenCueGate: Sendable, Hashable {
    /// A cue this soon after the last one spoken is dropped (a lap pressed at a distance
    /// alert says one sentence, not two), s.
    public static let minimumGap = 10.0

    public let settings: SpokenCueSettings
    /// Session time of the last cue spoken, s.
    public private(set) var lastSpokenAt: Double?

    public init(settings: SpokenCueSettings) {
        self.settings = settings
    }

    /// Whether `trigger`'s setting is on, regardless of anything else.
    public func isEnabled(_ trigger: SpokenCueTrigger) -> Bool {
        switch trigger {
        case .lap: settings.onLap
        case .distanceAlert: settings.onDistanceAlert
        case .interval: settings.intervalSeconds != nil
        case .runs: settings.runCallouts
        case .personalRecord: settings.isEnabled
        }
    }

    /// Whether to speak `trigger` at session time `now`, s; records it as spoken when so.
    /// Laps, distance alerts, run callouts and records are what the user is waiting for, so
    /// they speak even while paused; a timed cue is skipped while paused, since nothing changed.
    public mutating func shouldSpeak(
        _ trigger: SpokenCueTrigger, at now: Double, paused: Bool = false, blockers: SpokenCueBlockers = .none
    ) -> Bool {
        guard maySpeak(trigger, at: now, paused: paused, blockers: blockers) else { return false }
        recordSpoken(at: now)
        return true
    }

    /// `shouldSpeak` without recording it: for a caller whose speaker can still drop the cue
    /// (another cue it must not cut off), which records it with `recordSpoken(at:)` only if
    /// it was spoken, so a dropped cue starts no `minimumGap`.
    public func maySpeak(
        _ trigger: SpokenCueTrigger, at now: Double, paused: Bool = false, blockers: SpokenCueBlockers = .none
    ) -> Bool {
        guard isEnabled(trigger), !blockers.isBlocked else { return false }
        if case .interval = trigger, paused { return false }
        if let last = lastSpokenAt, now - last < Self.minimumGap, now >= last { return false }
        return true
    }

    /// Records a cue spoken at session time `now`, s.
    public mutating func recordSpoken(at now: Double) {
        lastSpokenAt = now
    }
}
