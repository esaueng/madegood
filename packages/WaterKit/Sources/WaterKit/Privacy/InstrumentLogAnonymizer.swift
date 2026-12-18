import Foundation

/// Hides where, when and whose an instrument log was recorded (#129), so a log from a real
/// boat can be published as a fixture (fixtures/README.md, docs/instruments.md):
///
/// - **Kept:** only what the parser reads. Every other sentence or Signal K path goes:
///   AIS and other vessels, proprietary sentences, text, waypoints and routes,
///   satellites, and the server's name. In NMEA, only the sentences
///   `NMEADecoder.supportedTypes` lists; in Signal K, only this boat's deltas.
/// - **Positions** move to the fake origin as `Anonymizer` moves a track: distances and
///   bearings from the first position are kept. GGA altitude, geoid separation and DGPS
///   station are cleared.
/// - **Times** shift by whole seconds so the first absolute time (a tag block's `c:`, RMC,
///   ZDA, a Signal K timestamp) is 2000-01-01 12:00:00 UTC. Times of day without a date
///   shift by the same amount.
/// - **Magnetic values** would give the region away through the variation. They are
///   rewritten as if the variation were 0 (magnetic equals true), from the log's own
///   variation or, without one, the World Magnetic Model's at the first position and time.
///   With neither, they are dropped.
/// - **Names:** tag blocks keep only `c:`; XDR transducers and Signal K sources and
///   engines get generic names.
///
/// `InstrumentLogCheck` verifies the result.
public struct InstrumentLogAnonymizer: Sendable {
    public enum Format: Sendable {
        case nmea, signalK
    }

    /// The format a file name says: `*.nmea`, or `*.signalk.ndjson`.
    public static func format(ofFileNamed name: String) -> Format? {
        if name.hasSuffix(".nmea") { return .nmea }
        if name.hasSuffix(".signalk.ndjson") { return .signalK }
        return nil
    }

    /// The fake boat's Signal K context.
    public static let selfContext = "vessels.urn:mrn:signalk:uuid:00000000-0000-4000-8000-000000000000"

    public init() {}

    public func anonymize(_ text: String, format: Format) -> String {
        let lines = text.split(whereSeparator: { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }).map(String.init)
        let output = format == .nmea ? anonymizeNMEA(lines) : anonymizeSignalK(lines)
        return output.map { $0 + "\n" }.joined()
    }

    // MARK: NMEA

    public func anonymizeNMEA(_ lines: [String]) -> [String] {
        let sentences = lines.compactMap { try? NMEASentence.parse($0).get() }.filter {
            $0.start == "$" && $0.talker != "P" && NMEADecoder.supportedTypes.contains($0.type)
        }
        let decoded = sentences.map { NMEADecoder.readings(from: $0) }
        var reference: (lat: Double, lon: Double)?
        var firstTime: Double?
        var firstTimeOfDay: Double?
        var variations: [Double?] = []
        var lastVariation: Double?
        for (sentence, readings) in zip(sentences, decoded) {
            for reading in readings {
                switch reading {
                case .position(let lat, let lon) where reference == nil: reference = (lat, lon)
                case .time(let time) where firstTime == nil: firstTime = time
                case .magneticVariation(let variation): lastVariation = variation
                default: break
                }
            }
            if firstTime == nil, let time = sentence.tagTime, Self.isPlausible(time) { firstTime = time }
            if firstTimeOfDay == nil, let index = Self.timeOfDayField[sentence.type],
                let seconds = Fields(sentence.fields).timeOfDay(index)
            {
                firstTimeOfDay = seconds
            }
            variations.append(lastVariation)
        }
        let shift = Self.shift(firstTime: firstTime, firstTimeOfDay: firstTimeOfDay)
        let modelled = Self.modelVariation(at: reference, time: firstTime)
        let firstVariation = variations.lazy.compactMap { $0 }.first
        var rewriter = NMEARewriter(reference: reference, shift: shift)
        var output: [String] = []
        for (index, sentence) in sentences.enumerated() {
            // The variation in effect: the latest the log gave, else its first, else the model's.
            let variation = variations[index] ?? firstVariation ?? modelled
            if let line = rewriter.rewrite(sentence, variation: variation) { output.append(line) }
        }
        return output
    }

    /// A time since 1970 a log could hold: from 1970 to the year 9999, so shifting and
    /// formatting it can't overflow.
    static func isPlausible(_ time: Double) -> Bool {
        time >= 0 && time < 253_402_300_800
    }

    /// The field holding a time of day, by sentence type.
    static let timeOfDayField: [String: Int] = ["RMC": 0, "GLL": 4, "GGA": 0, "ZDA": 0]

    /// Whole seconds to add to every time: the first absolute time to `Anonymizer.fakeStart`,
    /// else the first time of day to noon.
    static func shift(firstTime: Double?, firstTimeOfDay: Double?) -> Double {
        if let firstTime { return (Anonymizer.fakeStart - firstTime).rounded() }
        if let firstTimeOfDay { return (12 * 3600 - firstTimeOfDay).rounded() }
        return 0
    }

    /// The model's variation where and when the log starts, if it has a position and a time
    /// the model covers.
    static func modelVariation(at position: (lat: Double, lon: Double)?, time: Double?) -> Double? {
        guard let position, let time else { return nil }
        return MagneticDeclination.declination(
            latitude: position.lat, longitude: position.lon, date: Date(timeIntervalSince1970: time))?.degrees
    }

    // MARK: Signal K

    public func anonymizeSignalK(_ lines: [String]) -> [String] {
        let decoder = JSONDecoder()
        let messages = lines.compactMap { line -> [String: JSONValue]? in
            guard case .object(let object)? = try? decoder.decode(JSONValue.self, from: Data(line.utf8)) else { return nil }
            return object
        }
        var signalK = SignalKDecoder()
        var reference: (lat: Double, lon: Double)?
        var firstTime: Double?
        var firstVariation: Double?
        var ownDeltas: [Bool] = []
        for message in messages {
            let data = (try? JSONEncoder().encode(JSONValue.object(message))) ?? Data()
            switch signalK.decode(data) {
            case .hello:
                ownDeltas.append(false)
                if firstTime == nil, case .string(let stamp)? = message["timestamp"] {
                    firstTime = SignalKTime.seconds(stamp)
                }
            case .delta(let samples):
                ownDeltas.append(!samples.isEmpty)
                for sample in samples {
                    if firstTime == nil { firstTime = sample.time }
                    switch sample.reading {
                    case .position(let lat, let lon) where reference == nil: reference = (lat, lon)
                    case .time(let time) where firstTime == nil: firstTime = time
                    case .magneticVariation(let variation) where firstVariation == nil: firstVariation = variation
                    default: break
                    }
                }
            case .other:
                ownDeltas.append(false)
            }
        }
        let shift = Self.shift(firstTime: firstTime, firstTimeOfDay: nil)
        var rewriter = SignalKRewriter(
            reference: reference, shift: shift,
            variation: firstVariation ?? Self.modelVariation(at: reference, time: firstTime))
        var output: [String] = []
        if let hello = messages.first(where: { $0["version"] != nil && $0["updates"] == nil }) {
            output.append(rewriter.hello(hello))
        }
        for (message, own) in zip(messages, ownDeltas) where own {
            if let line = rewriter.delta(message) { output.append(line) }
        }
        return output
    }
}

// MARK: - NMEA rewriting

struct NMEARewriter {
    let reference: (lat: Double, lon: Double)?
    let shift: Double
    /// Engine numbers (RPM) and IDs (XDR names) as written, to generic ones: 0, 1...
    private var engines: [String: String] = [:]

    init(reference: (lat: Double, lon: Double)?, shift: Double) {
        self.reference = reference
        self.shift = shift
    }

    /// One sentence anonymized, or nil to drop it.
    mutating func rewrite(_ sentence: NMEASentence, variation: Double?) -> String? {
        var fields = sentence.fields
        func field(_ index: Int) -> String { index < fields.count ? fields[index] : "" }
        func set(_ index: Int, _ value: String) {
            if index < fields.count { fields[index] = value }
        }
        /// A magnetic value in `index` made true (variation 0), or cleared if the variation
        /// isn't known. False if it was there and couldn't be kept.
        func magnetic(_ index: Int) -> Bool {
            guard let value = Fields(fields).number(index) else { return true }
            guard let variation else {
                set(index, "")
                return false
            }
            set(index, Self.format(InstrumentUnits.direction(value + variation), like: field(index)))
            return true
        }
        func position(_ index: Int) -> Bool {
            guard case .position(let lat, let lon)? = Fields(fields).position(index), let reference else {
                return Fields(fields).position(index) == nil
            }
            let moved = Anonymizer.move(lat: lat, lon: lon, reference: reference)
            set(index, Self.angleText(abs(moved.lat), degreeDigits: 2))
            set(index + 1, moved.lat < 0 ? "S" : "N")
            set(index + 2, Self.angleText(abs(moved.lon), degreeDigits: 3))
            set(index + 3, moved.lon < 0 ? "W" : "E")
            return true
        }
        func variationFields(_ index: Int) {
            guard !field(index).isEmpty || !field(index + 1).isEmpty else { return }
            set(index, variation == nil ? "" : "0.0")
            set(index + 1, variation == nil ? "" : "E")
        }

        switch sentence.type {
        case "RMC":
            guard position(2) else { return nil }
            shiftDateTime(&fields, time: 0, date: 8)
            variationFields(9)
        case "GLL":
            guard position(0) else { return nil }
            shiftTimeOfDay(&fields, 4)
        case "GGA":
            guard position(1) else { return nil }
            shiftTimeOfDay(&fields, 0)
            for index in 8...13 { set(index, "") }
        case "ZDA":
            guard let time = NMEADecoder.readings(from: sentence).first.flatMap(Self.time) else { return nil }
            let shifted = time + shift
            let days = (shifted / 86_400).rounded(.down)
            let (year, month, day) = CivilDate.date(days: Int(days))
            let two = { (value: Int) in value < 10 ? "0\(value)" : "\(value)" }
            set(0, Self.timeText(shifted - days * 86_400, like: field(0)))
            set(1, two(day))
            set(2, two(month))
            set(3, String(year))
            set(4, "00")
            set(5, "00")
        case "HDG":
            guard let variation, let sensor = Fields(fields).number(0) else { return nil }
            set(0, Self.format(InstrumentUnits.direction(sensor + variation), like: field(0)))
            set(3, "0.0")
            set(4, "E")
        case "HDM":
            guard magnetic(0), !field(0).isEmpty else { return nil }
        case "VHW": _ = magnetic(2)
        case "VTG": _ = magnetic(2)
        case "MWD": _ = magnetic(2)
        case "MDA": _ = magnetic(14)
        case "RPM":
            guard let id = engine(field(1).isEmpty ? "0" : field(1)) else { return nil }
            set(1, id)
        case "XDR":
            guard let groups = xdrGroups(fields) else { return nil }
            fields = groups
        default:
            break
        }
        fields = Self.canonical(sentence.type, fields)
        var tags: [String: String] = [:]
        if let time = sentence.tags["c"].flatMap(Double.init), time.isFinite {
            let milliseconds = time > 100_000_000_000
            let shifted = time + shift * (milliseconds ? 1000 : 1)
            if Self.isLayoutNumber(sentence.tags["c"] ?? ""),
                InstrumentLogAnonymizer.isPlausible(milliseconds ? time / 1000 : time),
                InstrumentLogAnonymizer.isPlausible(milliseconds ? shifted / 1000 : shifted)
            {
                tags["c"] = Self.format(shifted, like: sentence.tags["c"] ?? "")
            }
        }
        let rewritten = NMEASentence(talker: sentence.talker, type: sentence.type, fields: fields, tags: tags)
        return rewritten.line
    }

    /// A generic engine ID for one as written, by first appearance; nil past the hundredth
    /// engine, which has no generic name (`isGenericIndex`).
    private mutating func engine(_ id: String) -> String? {
        Self.generic(id, in: &engines)
    }

    /// The generic number for `id` in `known`, adding it if new: 0 to 99, nil past that.
    static func generic(_ id: String, in known: inout [String: String]) -> String? {
        if let number = known[id] { return number }
        guard known.count < 100 else { return nil }
        let number = String(known.count)
        known[id] = number
        return number
    }

    /// The fields a published sentence may have, by type: `n` a number, `a` one letter.
    /// Anything longer is cut and a field of the wrong kind cleared, so only values and
    /// their unit and status letters, in their standard places, can stay. XDR repeats `ana`
    /// plus a generic name.
    static let layouts: [String: String] = [
        "MWV": "nanaa", "VWR": "nananana", "VWT": "nananana", "MWD": "nananana",
        "MDA": "nananana" + "nnna" + "nananana", "DPT": "nnn", "DBT": "nanana", "DBS": "nanana",
        "DBK": "nanana", "VHW": "nananana", "HDG": "nnana", "HDM": "na", "HDT": "na", "THS": "na",
        "RMC": "nananannnnaaa", "GLL": "nananaa", "GGA": "nnanannnnanann", "VTG": "nanananaa",
        "ZDA": "nnnnnn", "MTW": "na", "RPM": "annna",
    ]

    /// `fields` cut and cleared to the layout for `type`.
    static func canonical(_ type: String, _ fields: [String]) -> [String] {
        if type == "XDR" {
            return fields.enumerated().map { index, field in
                switch index % 4 {
                case 1: isLayoutNumber(field) ? field : ""
                case 3: isGenericXDRName(field) ? field : ""
                default: isLayoutLetter(field) ? field : ""
                }
            }
        }
        let layout = Array(layouts[type] ?? "")
        return zip(fields, layout).map { field, kind in
            (kind == "n" ? isLayoutNumber(field) : isLayoutLetter(field)) ? field : ""
        }
    }

    /// Why `fields` don't fit the layout for `type`, or nil if they do.
    static func layoutProblem(_ type: String, _ fields: [String]) -> String? {
        if type != "XDR", fields.count > (layouts[type]?.count ?? 0) { return "fields the parser doesn't read" }
        return canonical(type, fields) == fields ? nil : "a field that isn't a number or a letter"
    }

    /// A plain decimal number: a sign, digits and one point; no exponent, at most 16 long.
    static func isLayoutNumber(_ text: String) -> Bool {
        let body = text.first == "-" || text.first == "+" ? text.dropFirst() : Substring(text)
        return text.count <= 16 && body.contains(where: \.isASCIIDigit)
            && body.allSatisfy { $0.isASCIIDigit || $0 == "." } && body.filter { $0 == "." }.count <= 1
    }

    static func isLayoutLetter(_ text: String) -> Bool {
        text.isEmpty || (text.count == 1 && text.allSatisfy { $0.isASCII && $0.isLetter })
    }

    private static func time(_ reading: InstrumentReading) -> Double? {
        if case .time(let time) = reading { return time }
        return nil
    }

    /// RMC's date and time of day from the shifted absolute time, or the time of day alone.
    private func shiftDateTime(_ fields: inout [String], time: Int, date: Int) {
        let f = Fields(fields)
        guard let seconds = f.timeOfDay(time) else {
            // A date without a time can't be shifted with the rest.
            if time < fields.count { fields[time] = "" }
            if date < fields.count { fields[date] = "" }
            return
        }
        guard let day = f.date(date), date < fields.count else {
            if date < fields.count { fields[date] = "" }
            shiftTimeOfDay(&fields, time)
            return
        }
        let (text, secondsOfDay) = Self.dateFields(day + seconds + shift)
        fields[date] = text
        fields[time] = Self.timeText(secondsOfDay, like: fields[time])
    }

    private func shiftTimeOfDay(_ fields: inout [String], _ index: Int) {
        guard index < fields.count else { return }
        guard let seconds = Fields(fields).timeOfDay(index) else {
            fields[index] = ""
            return
        }
        var shifted = (seconds + shift).truncatingRemainder(dividingBy: 86_400)
        if shifted < 0 { shifted += 86_400 }
        fields[index] = Self.timeText(shifted, like: fields[index])
    }

    /// `ddmmyy` and the seconds into that UTC day for a time since 1970.
    static func dateFields(_ time: Double) -> (String, Double) {
        let days = (time / 86_400).rounded(.down)
        let (year, month, day) = CivilDate.date(days: Int(days))
        let two = { (value: Int) in value < 10 ? "0\(value)" : "\(value)" }
        return (two(day) + two(month) + two(year % 100), time - days * 86_400)
    }

    /// `hhmmss` with as many decimals as `like` had, up to 6.
    static func timeText(_ seconds: Double, like original: String) -> String {
        let decimals = Self.decimals(original)
        let scale = pow(10, Double(decimals))
        let total = (seconds * scale).rounded() / scale
        let whole = Int(total.rounded(.down))
        let two = { (value: Int) in value < 10 ? "0\(value)" : "\(value)" }
        var text = two(whole / 3600 % 24) + two(whole / 60 % 60) + two(whole % 60)
        if decimals > 0 {
            let fraction = Int(((total - Double(whole)) * scale).rounded())
            let digits = String(fraction)
            text += "." + String(repeating: "0", count: max(0, decimals - digits.count)) + digits
        }
        return text
    }

    /// A latitude (2 degree digits) or longitude (3) as `ddmm.mmmmmm`.
    static func angleText(_ degrees: Double, degreeDigits: Int) -> String {
        var whole = Int(degrees.rounded(.down))
        var minutes = ((degrees - Double(whole)) * 60 * 1_000_000).rounded() / 1_000_000
        if minutes >= 60 {
            whole += 1
            minutes -= 60
        }
        let degreeText = String(repeating: "0", count: max(0, degreeDigits - String(whole).count)) + String(whole)
        let minuteText = Self.fixed(minutes, decimals: 6)
        return degreeText + (minutes < 10 ? "0" : "") + minuteText
    }

    /// `value` with as many decimals as `like` had, up to 6.
    static func format(_ value: Double, like original: String) -> String {
        fixed(value, decimals: decimals(original))
    }

    /// The decimals in a number as written, up to 6: more would overflow when formatting.
    static func decimals(_ text: String) -> Int {
        min(6, text.firstIndex(of: ".").map { text.distance(from: $0, to: text.endIndex) - 1 } ?? 0)
    }

    /// `value` with `decimals` decimals (0...6); empty if it's beyond 1e15 or not finite.
    static func fixed(_ value: Double, decimals: Int) -> String {
        guard value.isFinite, abs(value) < 1e15 else { return "" }
        let scale = pow(10, Double(decimals))
        let scaled = (abs(value) * scale).rounded()
        let whole = (scaled / scale).rounded(.down)
        var text = (value < 0 && scaled > 0 ? "-" : "") + String(Int(whole))
        if decimals > 0 {
            let fraction = String(Int(scaled - whole * scale))
            text += "." + String(repeating: "0", count: max(0, decimals - fraction.count)) + fraction
        }
        return text
    }

    /// An XDR sentence's groups the parser reads, under generic names; nil if none.
    private mutating func xdrGroups(_ fields: [String]) -> [String]? {
        var groups: [String] = []
        var index = 0
        while index + 3 < fields.count {
            defer { index += 4 }
            let group = Array(fields[index..<(index + 4)])
            let readings = NMEADecoder.readings(
                from: NMEASentence(talker: "YX", type: "XDR", fields: group, hasChecksum: false))
            guard let reading = readings.first else { continue }
            let name: String
            switch reading {
            case .waterTemperature: name = "ENV_WATER_T"
            case .airTemperature: name = "ENV_OUTAIR_T"
            case .airPressure: name = "ENV_ATMOS_P"
            case .engineRevolutions(let id, _):
                guard let generic = engine(id) else { continue }
                name = "ENGINE#" + generic
            default: continue
            }
            groups += [group[0], group[1], group[2], name]
        }
        return groups.isEmpty ? nil : groups
    }

    /// The XDR names a published log may use.
    static func isGenericXDRName(_ name: String) -> Bool {
        ["ENV_WATER_T", "ENV_OUTAIR_T", "ENV_ATMOS_P"].contains(name)
            || (name.hasPrefix("ENGINE#") && isGenericIndex(name.dropFirst("ENGINE#".count)))
    }

    /// A generic engine or source number: 0 to 99, as the anonymizer counts them.
    static func isGenericIndex(_ text: Substring) -> Bool {
        (1...2).contains(text.count) && text.allSatisfy(\.isASCIIDigit) && (text == "0" || text.first != "0")
    }
}

extension CivilDate {
    /// Year, month and day for days since 1970-01-01 (Howard Hinnant's civil_from_days).
    static func date(days: Int) -> (year: Int, month: Int, day: Int) {
        let z = days + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let dayOfEra = z - era * 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let shiftedMonth = (5 * dayOfYear + 2) / 153
        let day = dayOfYear - (153 * shiftedMonth + 2) / 5 + 1
        let month = shiftedMonth < 10 ? shiftedMonth + 3 : shiftedMonth - 9
        return (yearOfEra + era * 400 + (month <= 2 ? 1 : 0), month, day)
    }
}

// MARK: - Signal K rewriting

struct SignalKRewriter {
    let reference: (lat: Double, lon: Double)?
    let shift: Double
    /// Degrees east, or nil if unknown: then magnetic values go.
    let variation: Double?
    private var sources: [String: String] = [:]
    private var engines: [String: String] = [:]

    init(reference: (lat: Double, lon: Double)?, shift: Double, variation: Double?) {
        self.reference = reference
        self.shift = shift
        self.variation = variation
    }

    func hello(_ hello: [String: JSONValue]) -> String {
        var object: [String: JSONValue] = [
            "name": .string("signalk-server"), "self": .string(InstrumentLogAnonymizer.selfContext),
            "roles": .array([.string("master"), .string("main")]),
        ]
        if case .string(let version)? = hello["version"], Self.isGenericVersion(version) {
            object["version"] = .string(version)
        } else {
            object["version"] = .string("2.0.0")
        }
        if case .string(let stamp)? = hello["timestamp"], let time = SignalKTime.seconds(stamp) {
            object["timestamp"] = .string(Self.stamp(time + shift))
        }
        return Self.line(.object(object))
    }

    /// This boat's delta anonymized, or nil if nothing in it is kept.
    mutating func delta(_ delta: [String: JSONValue]) -> String? {
        guard case .array(let updates)? = delta["updates"] else { return nil }
        var kept: [JSONValue] = []
        for case .object(let update) in updates {
            guard case .array(let values)? = update["values"] else { continue }
            // Past the hundredth source there are no generic names left: its values go,
            // before they can take engine numbers.
            let name = Self.sourceName(update)
            guard sources[name] != nil || sources.count < 100 else { continue }
            var keptValues: [JSONValue] = []
            for case .object(let value) in values {
                guard case .string(let path)? = value["path"], let rewritten = rewrite(path: path, value: value["value"])
                else { continue }
                keptValues.append(.object(["path": .string(rewritten.path), "value": rewritten.value]))
            }
            guard !keptValues.isEmpty else { continue }
            guard let source = NMEARewriter.generic(name, in: &sources).map({ "source" + $0 }) else { continue }
            var object: [String: JSONValue] = ["values": .array(keptValues), "$source": .string(source)]
            if case .string(let stamp)? = update["timestamp"], let time = SignalKTime.seconds(stamp) {
                object["timestamp"] = .string(Self.stamp(time + shift))
            }
            kept.append(.object(object))
        }
        guard !kept.isEmpty else { return nil }
        return Self.line(.object(["context": .string(InstrumentLogAnonymizer.selfContext), "updates": .array(kept)]))
    }

    /// The source an update names, as written.
    static func sourceName(_ update: [String: JSONValue]) -> String {
        var name = "signalk"
        if case .string(let given)? = update["$source"] {
            name = given
        } else if case .object(let source)? = update["source"], case .string(let label)? = source["label"] {
            name = label + "|" + (source["talker"].map { "\($0)" } ?? "") + "|" + (source["src"].map { "\($0)" } ?? "")
        }
        return name
    }

    /// A Signal K server version as published: up to three numbers of up to three digits,
    /// so a build number or date can't ride along.
    static func isGenericVersion(_ version: String) -> Bool {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        return (1...3).contains(parts.count)
            && parts.allSatisfy { (1...3).contains($0.count) && $0.allSatisfy(\.isASCIIDigit) }
    }

    private mutating func rewrite(path: String, value: JSONValue?) -> (path: String, value: JSONValue)? {
        guard let value, !SignalKDecoder.readings(path: path, value: value).isEmpty else { return nil }
        switch path {
        case "navigation.position":
            guard case .position(let lat, let lon)? = SignalKDecoder.readings(path: path, value: value).first,
                let reference
            else { return nil }
            let moved = Anonymizer.move(lat: lat, lon: lon, reference: reference)
            return (path, .object(["latitude": .number(moved.lat), "longitude": .number(moved.lon)]))
        case "navigation.datetime":
            guard case .string(let stamp) = value, let time = SignalKTime.seconds(stamp) else { return nil }
            return (path, .string(Self.stamp(time + shift)))
        case "navigation.headingMagnetic", "navigation.courseOverGroundMagnetic":
            guard let variation, case .number(let radians) = value else { return nil }
            let degrees = InstrumentUnits.direction(InstrumentUnits.degrees(radians: radians) + variation)
            return (path, .number(degrees * .pi / 180))
        case "navigation.magneticVariation":
            return variation == nil ? nil : (path, .number(0))
        default:
            if path.hasPrefix("propulsion.") {
                let id = String(path.dropFirst("propulsion.".count).dropLast(".revolutions".count))
                guard case .number(let hertz) = value else { return nil }
                guard let generic = NMEARewriter.generic(id, in: &engines) else { return nil }
                return ("propulsion.\(generic).revolutions", .number(hertz))
            }
            guard case .number(let number) = value else { return nil }
            return (path, .number(number))
        }
    }

    /// RFC 3339 in UTC with milliseconds.
    static func stamp(_ time: Double) -> String {
        let days = (time / 86_400).rounded(.down)
        let (year, month, day) = CivilDate.date(days: Int(days))
        let milliseconds = Int(((time - days * 86_400) * 1000).rounded())
        let seconds = milliseconds / 1000
        let pad = { (value: Int, width: Int) in
            String(repeating: "0", count: max(0, width - String(value).count)) + String(value)
        }
        return "\(pad(year, 4))-\(pad(month, 2))-\(pad(day, 2))T\(pad(seconds / 3600, 2)):\(pad(seconds / 60 % 60, 2)):"
            + "\(pad(seconds % 60, 2)).\(pad(milliseconds % 1000, 3))Z"
    }

    static func line(_ value: JSONValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: (try? encoder.encode(value)) ?? Data(), as: UTF8.self)
    }
}

extension Character {
    var isASCIIDigit: Bool { ("0"..."9").contains(self) }
}
