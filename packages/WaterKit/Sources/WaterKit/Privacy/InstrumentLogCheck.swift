import Foundation

/// Verifies that an instrument log is safe to publish (#129): it has the shape
/// `InstrumentLogAnonymizer` writes. CI runs it, with `FixtureCheck`, over `fixtures/`
/// (`waterkit-anonymize --check`).
///
/// Anything the parser would skip could still hide real data, so it fails here too:
/// every NMEA line must be a sentence the parser reads, and every Signal K field one the
/// anonymizer writes.
public enum InstrumentLogCheck {
    public static func problems(in text: String, format: InstrumentLogAnonymizer.Format) -> [String] {
        let lines = text.split(whereSeparator: { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }).map(String.init)
        var problems = format == .nmea ? nmeaProblems(lines) : signalKProblems(lines)
        if lines.isEmpty { problems.append("empty log") }
        // One problem per kind is enough to act on; a long log would repeat it.
        var seen = Set<String>()
        problems = problems.filter { seen.insert($0.replacingOccurrences(of: #"^line \d+: "#, with: "", options: .regularExpression)).inserted }
        return problems
    }

    /// Times must fall within `FixtureCheck.maxDuration` of the anonymized start.
    static func isAnonymizedTime(_ time: Double) -> Bool {
        time >= Anonymizer.fakeStart - FixtureCheck.timeSlack
            && time <= Anonymizer.fakeStart + FixtureCheck.maxDuration + FixtureCheck.timeSlack
    }

    static func isNearOrigin(latitude: Double, longitude: Double) -> Bool {
        Geo.distance(
            lat1: Anonymizer.fakeOrigin.lat, lon1: Anonymizer.fakeOrigin.lon, lat2: latitude, lon2: longitude)
            <= Anonymizer.checkRadius
    }

    // MARK: NMEA

    static func nmeaProblems(_ lines: [String]) -> [String] {
        var problems: [String] = []
        for (index, line) in lines.enumerated() {
            let at = "line \(index + 1): "
            guard case .success(let sentence) = NMEASentence.parse(line) else {
                problems.append(at + "not a valid NMEA sentence")
                continue
            }
            guard sentence.start == "$", sentence.talker != "P", NMEADecoder.supportedTypes.contains(sentence.type)
            else {
                problems.append(at + "a sentence the parser doesn't read (\(sentence.talker)\(sentence.type))")
                continue
            }
            if !sentence.hasChecksum { problems.append(at + "no checksum") }
            if sentence.tags.keys.contains(where: { $0 != "c" }) { problems.append(at + "tag block fields besides c:") }
            if let stamp = sentence.tags["c"],
                !NMEARewriter.isLayoutNumber(stamp) || sentence.tagTime.map(isAnonymizedTime) != true
            {
                problems.append(at + "tag block time not anonymized")
            }
            if let problem = NMEARewriter.layoutProblem(sentence.type, sentence.fields) {
                problems.append(at + problem + " (\(sentence.type))")
            }
            for reading in NMEADecoder.readings(from: sentence) {
                switch reading {
                case .position(let lat, let lon) where !isNearOrigin(latitude: lat, longitude: lon):
                    problems.append(at + "position not near the fake origin")
                case .time(let time) where !isAnonymizedTime(time):
                    problems.append(at + "time not anonymized")
                case .magneticVariation(let variation) where variation != 0:
                    problems.append(at + "magnetic variation not 0")
                default: break
                }
            }
            let f = Fields(sentence.fields)
            switch sentence.type {
            case "GGA" where (8...13).contains(where: { !f[$0].isEmpty }):
                problems.append(at + "GGA altitude, geoid or DGPS fields")
            case "GLL", "GGA", "RMC":
                // A position or date the decoder skipped (no fix) is still there.
                let index = sentence.type == "GGA" ? 1 : sentence.type == "GLL" ? 0 : 2
                if case .position(let lat, let lon)? = f.position(index), !isNearOrigin(latitude: lat, longitude: lon) {
                    problems.append(at + "position not near the fake origin")
                }
                if sentence.type == "RMC", !f[8].isEmpty {
                    if let seconds = f.timeOfDay(0), let day = f.date(8) {
                        if !isAnonymizedTime(day + seconds) { problems.append(at + "time not anonymized") }
                    } else {
                        problems.append(at + "RMC date without a valid time")
                    }
                }
            case "ZDA" where f[4] != "00" || f[5] != "00":
                problems.append(at + "ZDA time zone")
            case "ZDA" where (1...3).contains(where: { !f[$0].isEmpty }) && zdaTime(f) == nil:
                problems.append(at + "ZDA date without a valid time")
            case "RPM" where !NMEARewriter.isGenericIndex(Substring(f[1])):
                problems.append(at + "engine number not generic")
            case "HDG" where !f[3].isEmpty && f.number(3) != 0:
                problems.append(at + "magnetic variation not 0")
            case "XDR":
                var group = 3
                while group < f.count {
                    if !NMEARewriter.isGenericXDRName(f[group]) { problems.append(at + "XDR name not generic") }
                    group += 4
                }
                if f.count % 4 != 0 { problems.append(at + "XDR fields not in groups of four") }
            default: break
            }
        }
        return problems
    }

    static func zdaTime(_ f: Fields) -> Double? {
        guard let seconds = f.timeOfDay(0), let day = Fields.digits(f[1]), let month = Fields.digits(f[2]),
            let year = Fields.digits(f[3]), let start = CivilDate.seconds(year: year, month: month, day: day)
        else { return nil }
        return start + seconds
    }

    // MARK: Signal K

    /// A timestamp as the anonymizer writes it (UTC, milliseconds) and anonymized: an
    /// offset would tell the time zone.
    static func isAnonymizedStamp(_ value: JSONValue?) -> Bool {
        guard case .string(let stamp)? = value, let time = SignalKTime.seconds(stamp) else { return false }
        return isAnonymizedTime(time) && SignalKRewriter.stamp(time) == stamp
    }

    static let helloKeys: Set<String> = ["name", "version", "self", "roles", "timestamp"]

    static func signalKProblems(_ lines: [String]) -> [String] {
        var problems: [String] = []
        let decoder = JSONDecoder()
        for (index, line) in lines.enumerated() {
            let at = "line \(index + 1): "
            guard case .object(let object)? = try? decoder.decode(JSONValue.self, from: Data(line.utf8)) else {
                problems.append(at + "not a JSON object")
                continue
            }
            if object["updates"] == nil {
                problems += helloProblems(object).map { at + $0 }
            } else {
                problems += deltaProblems(object).map { at + $0 }
            }
        }
        return problems
    }

    static func helloProblems(_ hello: [String: JSONValue]) -> [String] {
        var problems: [String] = []
        if Set(hello.keys).subtracting(helloKeys).isEmpty == false { problems.append("unexpected hello fields") }
        if hello["name"] != .string("signalk-server") { problems.append("hello name not generic") }
        if hello["self"] != .string(InstrumentLogAnonymizer.selfContext) { problems.append("hello self not the fake boat") }
        if hello["timestamp"] != nil, !isAnonymizedStamp(hello["timestamp"]) {
            problems.append("hello time not anonymized")
        }
        if let roles = hello["roles"], roles != .array([.string("master"), .string("main")]) {
            problems.append("hello roles not generic")
        }
        if let version = hello["version"] {
            guard case .string(let text) = version, !text.isEmpty, text.count <= 16,
                text.allSatisfy({ $0.isASCIIDigit || $0 == "." })
            else { return problems + ["hello version not a version number"] }
        }
        return problems
    }

    static func deltaProblems(_ delta: [String: JSONValue]) -> [String] {
        var problems: [String] = []
        if !Set(delta.keys).subtracting(["context", "updates"]).isEmpty { problems.append("unexpected delta fields") }
        if delta["context"] != .string(InstrumentLogAnonymizer.selfContext) { problems.append("context not the fake boat") }
        guard case .array(let updates)? = delta["updates"] else { return problems + ["updates not a list"] }
        for update in updates {
            guard case .object(let update) = update else {
                problems.append("an update not an object")
                continue
            }
            if !Set(update.keys).subtracting(["$source", "timestamp", "values"]).isEmpty {
                problems.append("unexpected update fields")
            }
            guard case .string(let source)? = update["$source"], source.hasPrefix("source"),
                NMEARewriter.isGenericIndex(source.dropFirst("source".count))
            else {
                problems.append("source not generic")
                continue
            }
            if update["timestamp"] != nil, !isAnonymizedStamp(update["timestamp"]) {
                problems.append("update time not anonymized")
            }
            guard case .array(let values)? = update["values"] else {
                problems.append("values not a list")
                continue
            }
            for value in values { problems += valueProblems(value) }
        }
        return problems
    }

    static func valueProblems(_ value: JSONValue) -> [String] {
        guard case .object(let value) = value, Set(value.keys) == ["path", "value"], case .string(let path)? = value["path"]
        else { return ["a value not {path, value}"] }
        let readings = SignalKDecoder.readings(path: path, value: value["value"])
        guard !readings.isEmpty else { return ["a path or value the parser doesn't read (\(path))"] }
        if path.hasPrefix("propulsion."),
            !NMEARewriter.isGenericIndex(path.dropFirst("propulsion.".count).dropLast(".revolutions".count))
        {
            return ["engine name not generic"]
        }
        // Only the shapes the anonymizer writes: anything else could carry more than the reading.
        switch (path, value["value"]) {
        case ("navigation.position", .object(let position)?) where Set(position.keys) == ["latitude", "longitude"]:
            break
        case ("navigation.datetime", let stamp) where isAnonymizedStamp(stamp):
            break
        case ("navigation.position", _), ("navigation.datetime", _):
            return ["a \(path) value not as the anonymizer writes it"]
        case (_, .number?):
            break
        default:
            return ["a value not a number (\(path))"]
        }
        var problems: [String] = []
        for reading in readings {
            switch reading {
            case .position(let lat, let lon) where !isNearOrigin(latitude: lat, longitude: lon):
                problems.append("position not near the fake origin")
            case .time(let time) where !isAnonymizedTime(time):
                problems.append("time not anonymized")
            case .magneticVariation(let variation) where variation != 0:
                problems.append("magnetic variation not 0")
            default: break
            }
        }
        return problems
    }
}
