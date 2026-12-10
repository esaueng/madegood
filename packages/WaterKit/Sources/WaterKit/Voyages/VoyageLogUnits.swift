import Foundation

/// Reads one log field from the words that gave it ("15 knots", "southwest", "1012 hPa")
/// and returns the SI value, or nil when the words do not say it unambiguously.
///
/// Units are always explicit. A number without a unit, a range ("15 to 20 knots"), two
/// readings, a magnetic bearing (MadeGood has no declination model), a value outside a
/// plausible range, a sign ("-5", "minus five"), a leading decimal point (".5", "point
/// five") or a fraction ("and a half") all return nil, and so do gusts and bounds on a
/// speed ("gusting 20", "over 20"). The caller keeps the words in the note instead of
/// guessing. The two exceptions, both documented in docs/formats.md: a named compass point
/// is a true direction, and a bare barometer reading from 900 to 1100 is in hPa (no other
/// pressure unit has readings in that range).
public enum VoyageLogUnits {
    // MARK: Speeds

    /// Wind speed in m/s. A Beaufort force ("force 5", "F5", "Beaufort 5") returns the
    /// midpoint of that force's range and the force, so the caller can mark it approximate.
    public static func windSpeed(_ words: String) -> (speed: Double, beaufort: Int?)? {
        let tokens = tokenize(words)
        guard !changesTheNumber(tokens, bounds: true) else { return nil }
        switch beaufort(in: tokens) {
        case .force(let force): return (beaufortMidpoint(force), force)
        case .invalid: return nil
        case .none: break
        }
        guard let speed = speed(in: tokens), (0...windSpeedLimit).contains(speed) else { return nil }
        return (speed, nil)
    }

    /// Boat speed in m/s, in knots, m/s, km/h or mph. Beaufort forces are not boat speeds.
    public static func speed(_ words: String) -> Double? {
        let tokens = tokenize(words)
        guard !changesTheNumber(tokens, bounds: true) else { return nil }
        if beaufort(in: tokens) != .none { return nil }
        guard let speed = speed(in: tokens), (0...boatSpeedLimit).contains(speed) else { return nil }
        return speed
    }

    /// The midpoint of a Beaufort force's range in m/s (WMO table). Force 12 has no upper
    /// bound, so it returns the lower bound, 32.7 m/s.
    public static func beaufortMidpoint(_ force: Int) -> Double {
        let bounds: [(Double, Double)] = [
            (0, 0.2), (0.3, 1.5), (1.6, 3.3), (3.4, 5.4), (5.5, 7.9), (8.0, 10.7), (10.8, 13.8),
            (13.9, 17.1), (17.2, 20.7), (20.8, 24.4), (24.5, 28.4), (28.5, 32.6), (32.7, 32.7),
        ]
        let (low, high) = bounds[min(max(force, 0), 12)]
        return (low + high) / 2
    }

    static let windSpeedLimit = 80.0  // m/s, about 155 kn
    static let boatSpeedLimit = 50.0  // m/s, about 97 kn

    // MARK: Directions

    /// A direction in degrees true, 0..<360: a named compass point ("southwest", "SW",
    /// "north-northeast", "westerly") or degrees marked true ("220 true", "220°T").
    public static func direction(_ words: String) -> Double? {
        let tokens = tokenize(words)
        guard !changesTheNumber(tokens) else { return nil }
        var candidates: [Double] = []
        var index = 0
        while index < tokens.count {
            if case .number(let value) = tokens[index] {
                if isSpeed(at: index, in: tokens) {
                    index += 1
                    continue
                }
                var next = index + 1
                if next < tokens.count, case .word(let word) = tokens[next], degreeWords.contains(word) { next += 1 }
                guard next < tokens.count, case .word(let reference) = tokens[next] else {
                    return nil  // Degrees without a reference: true or magnetic is unknown.
                }
                if trueWords.contains(reference), (0...360).contains(value) {
                    candidates.append(value == 360 ? 0 : value)
                    index = next + 1
                    continue
                }
                return nil  // Magnetic, compass or an unknown reference.
            }
            if let (point, length) = compassPoint(in: tokens, at: index) {
                candidates.append(point)
                index += length
                continue
            }
            if let word = tokens[index].word, compassParts.contains(compassStem(word)) {
                return nil  // Compass words that name no point, as in "north south".
            }
            index += 1
        }
        guard candidates.count == 1 else { return nil }
        return candidates[0]
    }

    // MARK: Pressure

    /// Barometric pressure in pascals, from hPa, mbar, kPa or inches of mercury. A bare
    /// reading from 900 to 1100 is taken as hPa.
    public static func barometer(_ words: String) -> Double? {
        let tokens = tokenize(words)
        guard !changesTheNumber(tokens) else { return nil }
        let numbers = numberIndices(tokens)
        guard numbers.count == 1, case .number(let value) = tokens[numbers[0]] else { return nil }
        let unit = followingWords(numbers[0], in: tokens)
        let pascals: Double
        if let first = unit.first, hectopascalWords.contains(first) {
            pascals = value * 100
        } else if let first = unit.first, kilopascalWords.contains(first) {
            pascals = value * 1000
        } else if let first = unit.first, inchesOfMercuryWords.contains(first) {
            pascals = value * 3386.389
        } else if unit.first.map(isUnitLike) != true, (900...1100).contains(value) {
            pascals = value * 100
        } else {
            return nil
        }
        return (85_000...110_000).contains(pascals) ? pascals : nil
    }

    // MARK: Sails, engine, sea

    /// Reefs in the main. "two reefs", "a reef", "second reef", "double reefed", "full main" (0).
    /// Shaking a reef out, or "reefed" without a count, returns nil.
    public static func reefs(_ words: String) -> Int? {
        let tokens = tokenize(words)
        guard !changesTheNumber(tokens) else { return nil }
        let plain = tokens.compactMap(\.word)
        if plain.contains("out") || plain.contains("shook") || plain.contains("shake") || plain.contains("shaken") {
            return nil
        }
        var candidates = Set<Int>()
        for (index, token) in tokens.enumerated() {
            let next = tokens.indices.contains(index + 1) ? tokens[index + 1].word : nil
            switch token {
            case .number(let value):
                // "2 reefs", "2nd reef"
                let unit =
                    ["st", "nd", "rd", "th"].contains(next ?? "")
                    ? (tokens.indices.contains(index + 2) ? tokens[index + 2].word : nil) : next
                if unit == "reef" || unit == "reefs", value == value.rounded(), (0...4).contains(value) {
                    candidates.insert(Int(value))
                }
            case .word(let word):
                if let ordinal = ordinalReefs[word], next == "reef" { candidates.insert(ordinal) }
                if let multiple = multipleReefs[word], next == "reefed" || next == "reef" {
                    candidates.insert(multiple)
                }
                if word == "no", next == "reef" || next == "reefs" { candidates.insert(0) }
                if word == "a", next == "reef" { candidates.insert(1) }
                if word == "unreefed" { candidates.insert(0) }
                if word == "full", next == "main" || next == "mainsail" { candidates.insert(0) }
            default: break
            }
        }
        return candidates.count == 1 ? candidates.first : nil
    }

    /// Whether the words give or imply a reef count, whether or not it reads: a number, an
    /// ordinal or multiple ("second reef", "double reefed"), "a reef", "full main", "no
    /// reef" or "unreefed".
    static func mentionsReefCount(_ words: String) -> Bool {
        let tokens = tokenize(words)
        return tokens.indices.contains { index in
            let next = tokens.indices.contains(index + 1) ? tokens[index + 1].word : nil
            switch tokens[index] {
            case .number: return true
            case .word(let word):
                return ordinalReefs[word] != nil || multipleReefs[word] != nil || word == "unreefed"
                    || (word == "full" && (next == "main" || next == "mainsail"))
                    || (word == "no" && (next == "reef" || next == "reefs")) || (word == "a" && next == "reef")
            }
        }
    }

    /// Whether the engine is on: "engine on", "motoring", "started" or "off", "stopped".
    public static func engine(_ words: String) -> Bool? {
        let plain = Set(tokenize(words).compactMap(\.word))
        let on = !plain.isDisjoint(with: ["on", "running", "motoring", "motorsailing", "started", "start"])
        let off = !plain.isDisjoint(with: ["off", "stopped", "stop", "shut", "killed", "cut"])
        return on == off ? nil : on
    }

    /// Sea state from its Douglas name ("moderate", "very rough"), or calm for "flat" or "glassy".
    public static func seaState(_ words: String) -> VoyageSeaState? {
        let plain = tokenize(words).compactMap(\.word)
        var states = Set<VoyageSeaState>()
        var index = 0
        while index < plain.count {
            let word = plain[index]
            let next = plain.indices.contains(index + 1) ? plain[index + 1] : nil
            if word == "very", next == "rough" || next == "high" {
                states.insert(next == "rough" ? .veryRough : .veryHigh)
                index += 2
                continue
            }
            switch word {
            case "calm", "flat", "glassy", "rippled": states.insert(.calm)
            case "smooth": states.insert(.smooth)
            case "slight": states.insert(.slight)
            case "moderate": states.insert(.moderate)
            case "rough": states.insert(.rough)
            case "high": states.insert(.high)
            case "phenomenal": states.insert(.phenomenal)
            default: break
            }
            index += 1
        }
        return states.count == 1 ? states.first : nil
    }

    // MARK: Tokens

    enum Token: Equatable {
        case number(Double)
        case word(String)

        var word: String? {
            if case .word(let word) = self { word } else { nil }
        }
    }

    /// Lowercased words and numbers. Digits ("15", "1,012", "7.5") and number words
    /// ("fifteen", "twenty five", "one thousand twelve", digit by digit as in "two seven
    /// zero") become numbers. A number glued to a unit ("15kn", "F5", "220T") is split.
    /// A sign before a number becomes the word "minus" or "plus", and a leading decimal
    /// point (".5") the word "point", so `changesTheNumber` sees them rather than the
    /// number losing them.
    static func tokenize(_ text: String) -> [Token] {
        var normalized = markingSigns(text.lowercased())
        for (symbol, word) in [("m/s", " mps "), ("km/h", " kmh "), ("°", " deg "), ("º", " deg ")] {
            normalized = normalized.replacingOccurrences(of: symbol, with: word)
        }
        // Split on anything that is not a letter, a digit or a decimal point inside a number,
        // and between digits and letters. Drop thousands separators.
        var raw: [String] = []
        var current = ""
        let characters = Array(normalized)
        func flush() {
            if !current.isEmpty { raw.append(current) }
            current = ""
        }
        for (index, character) in characters.enumerated() {
            let previous = index > 0 ? characters[index - 1] : nil
            let next = index + 1 < characters.count ? characters[index + 1] : nil
            if character == ",", previous?.isNumber == true {
                // "1,012": a comma followed by exactly three digits.
                let after = characters[(index + 1)...].prefix(4)
                if after.prefix(3).count == 3, after.prefix(3).allSatisfy(\.isNumber),
                    after.count < 4 || !after.last!.isNumber
                {
                    continue
                }
            }
            if character == ".", previous?.isNumber == true, next?.isNumber == true {
                current.append(character)
                continue
            }
            guard character.isLetter || character.isNumber else {
                flush()
                continue
            }
            if let last = current.last, (last.isNumber || last == ".") != character.isNumber { flush() }
            current.append(character)
        }
        flush()

        var tokens: [Token] = []
        var index = 0
        while index < raw.count {
            if raw[index].first?.isNumber == true, let value = Double(raw[index]) {
                tokens.append(.number(value))
                index += 1
            } else if let (value, length) = numberWords(raw, at: index) {
                tokens.append(.number(value))
                index += length
            } else {
                tokens.append(.word(raw[index]))
                index += 1
            }
        }
        return tokens
    }

    /// Spells out a sign before a number ("-5", "\u{2212}5", "+5") as " minus " or " plus ", and a
    /// leading decimal point (".5") as " point ", so they survive splitting into words. A
    /// hyphen between words or numbers ("10-15", "F-5", "north-northeast") is not a sign.
    static func markingSigns(_ text: String) -> String {
        let characters = Array(text)
        var marked = ""
        for (index, character) in characters.enumerated() {
            let previous = index > 0 ? characters[index - 1] : nil
            let next = index + 1 < characters.count ? characters[index + 1] : nil
            let startsNumber =
                next?.isNumber == true
                || (next == "." && index + 2 < characters.count && characters[index + 2].isNumber)
            let afterWordOrNumber = previous?.isLetter == true || previous?.isNumber == true
            if ["-", "\u{2212}", "+"].contains(character), startsNumber, !afterWordOrNumber {
                marked += character == "+" ? " plus " : " minus "
            } else if character == ".", next?.isNumber == true, previous?.isNumber != true {
                marked += " point "
            } else {
                marked.append(character)
            }
        }
        return marked
    }

    private static let digitWords: [String: Int] = [
        "zero": 0, "oh": 0, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7,
        "eight": 8, "nine": 9, "niner": 9,
    ]
    private static let teenWords: [String: Int] = [
        "ten": 10, "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14, "fifteen": 15, "sixteen": 16,
        "seventeen": 17, "eighteen": 18, "nineteen": 19,
    ]
    private static let tensWords: [String: Int] = [
        "twenty": 20, "thirty": 30, "forty": 40, "fifty": 50, "sixty": 60, "seventy": 70, "eighty": 80, "ninety": 90,
    ]

    /// Whether a word is, or is part of, a number as said: digits ("15", "15kn", "2nd"),
    /// a number word ("fifteen", "twenty", "hundred"), or a reef count ("second", "double").
    static func isNumberWord(_ word: String) -> Bool {
        word.contains(where: \.isNumber) || (digitWords[word] != nil && word != "oh") || teenWords[word] != nil
            || tensWords[word] != nil || word == "hundred" || word == "thousand" || ordinalReefs[word] != nil
            || multipleReefs[word] != nil
    }

    /// A number spelled in words at `index`, and how many words it took.
    private static func numberWords(_ words: [String], at start: Int) -> (Double, Int)? {
        // Digit by digit: "two seven zero" is 270. "oh" alone is not a number.
        if digitWords[words[start]] != nil, start + 1 < words.count, digitWords[words[start + 1]] != nil {
            var digits = ""
            var index = start
            while index < words.count, let digit = digitWords[words[index]] {
                digits += String(digit)
                index += 1
            }
            return (Double(digits)!, index - start)
        }
        guard words[start] != "oh" else { return nil }
        var total = 0
        var group = 0
        var groupHasTens = false
        var groupHasUnits = false
        var consumed = 0
        var index = start
        while index < words.count {
            let word = words[index]
            if let units = digitWords[word], word != "oh", !groupHasUnits {
                group += units
                groupHasUnits = true
            } else if let teen = teenWords[word], !groupHasTens, !groupHasUnits {
                group += teen
                groupHasTens = true
                groupHasUnits = true
            } else if let tens = tensWords[word], !groupHasTens, !groupHasUnits {
                group += tens
                groupHasTens = true
            } else if word == "hundred", group > 0, group < 10 {
                group *= 100
                groupHasTens = false
                groupHasUnits = false
            } else if word == "thousand", group > 0, total == 0 {
                total = group * 1000
                group = 0
                groupHasTens = false
                groupHasUnits = false
            } else if word == "and", consumed > 0, index + 1 < words.count,
                digitWords[words[index + 1]] != nil || teenWords[words[index + 1]] != nil
                    || tensWords[words[index + 1]] != nil
            {
                // "one hundred and twelve"
            } else {
                break
            }
            index += 1
            consumed = index - start
        }
        guard consumed > 0 else { return nil }
        var value = Double(total + group)
        // "seven point five"
        if index + 1 < words.count, words[index] == "point", let tenths = digitWords[words[index + 1]] {
            value += Double(tenths) / 10
            consumed += 2
        }
        return (value, consumed)
    }

    /// Words that change what a number means: a sign, a decimal point with no whole part,
    /// a fraction, or an estimate ("about", "or so", "15ish"). With `bounds` (every field
    /// does), also gusts and limits, which are not the reading itself.
    private static let numberChangingWords: Set<String> = [
        "minus", "negative", "plus", "point", "half", "halves", "quarter", "quarters", "about", "around",
        "approximately", "approx", "roughly", "nearly", "almost", "circa", "ish", "so",
    ]
    private static let boundWords: Set<String> = [
        "gust", "gusts", "gusting", "gusty", "over", "under", "above", "below", "less", "more", "than", "up",
        "max", "maximum", "min", "minimum", "peak", "peaks", "peaking", "exceeding", "least", "most",
    ]

    private static func changesTheNumber(_ tokens: [Token], bounds: Bool = true) -> Bool {
        tokens.contains { token in token.word.map { changesTheNumber(word: $0, bounds: bounds) } == true }
    }

    /// Whether this word, next to a number, changes what it means.
    static func changesTheNumber(word: String, bounds: Bool) -> Bool {
        numberChangingWords.contains(word) || (bounds && boundWords.contains(word))
    }

    private static func numberIndices(_ tokens: [Token]) -> [Int] {
        tokens.indices.filter { if case .number = tokens[$0] { true } else { false } }
    }

    private static func followingWords(_ index: Int, in tokens: [Token]) -> [String] {
        Array(tokens[(index + 1)...].prefix { $0.word != nil }.compactMap(\.word))
    }

    private static func isUnitLike(_ word: String) -> Bool {
        speedUnit(["\(word)"]) != nil || hectopascalWords.contains(word) || kilopascalWords.contains(word)
            || inchesOfMercuryWords.contains(word) || ["mm", "cm", "m", "ft", "feet", "psi", "bar"].contains(word)
    }

    // MARK: Units

    private static let degreeWords: Set<String> = ["deg", "degree", "degrees"]
    private static let trueWords: Set<String> = ["true", "t"]
    private static let hectopascalWords: Set<String> = [
        "hpa", "hectopascal", "hectopascals", "mb", "mbar", "mbars", "millibar", "millibars",
    ]
    private static let kilopascalWords: Set<String> = ["kpa", "kilopascal", "kilopascals"]
    private static let inchesOfMercuryWords: Set<String> = ["inhg", "inches", "inch"]
    private static let beaufortWords: Set<String> = ["force", "beaufort", "bft", "f"]
    private static let ordinalReefs: [String: Int] = ["first": 1, "second": 2, "third": 3, "fourth": 4]
    private static let multipleReefs: [String: Int] = ["single": 1, "double": 2, "triple": 3]

    /// The speed unit that the words start with, and how many words it takes.
    private static func speedUnit(_ words: [String]) -> (unit: SpeedUnit, length: Int)? {
        guard let first = words.first else { return nil }
        switch first {
        case "knots", "knot", "kn", "kt", "kts", "kns": return (.knots, 1)
        case "mps": return (.metresPerSecond, 1)
        case "kmh", "kph", "kmph": return (.kilometresPerHour, 1)
        case "mph": return (.milesPerHour, 1)
        default: break
        }
        guard words.count >= 3, words[1] == "per" else { return nil }
        switch (first, words[2]) {
        case ("meters", "second"), ("metres", "second"), ("meter", "second"), ("metre", "second"):
            return (.metresPerSecond, 3)
        case ("kilometers", "hour"), ("kilometres", "hour"), ("kilometer", "hour"), ("kilometre", "hour"):
            return (.kilometresPerHour, 3)
        case ("miles", "hour"), ("mile", "hour"): return (.milesPerHour, 3)
        default: return nil
        }
    }

    /// The one number in the words with its explicit speed unit, in m/s.
    private static func speed(in tokens: [Token]) -> Double? {
        let numbers = numberIndices(tokens).filter { !isDirection(at: $0, in: tokens) }
        guard numbers.count == 1, case .number(let value) = tokens[numbers[0]],
            let (unit, _) = speedUnit(followingWords(numbers[0], in: tokens))
        else { return nil }
        return unit.toSI(value)
    }

    /// A number that is a direction ("220 true", "220 degrees magnetic"), not a speed.
    private static func isDirection(at index: Int, in tokens: [Token]) -> Bool {
        let following = followingWords(index, in: tokens)
        guard let first = following.first else { return false }
        return degreeWords.contains(first) || trueWords.contains(first)
            || ["magnetic", "mag", "compass"].contains(first)
    }

    /// A number with a speed unit after it, or a Beaufort force: not a direction.
    private static func isSpeed(at index: Int, in tokens: [Token]) -> Bool {
        if speedUnit(followingWords(index, in: tokens)) != nil { return true }
        let before = index > 0 ? tokens[index - 1].word : nil
        let after = followingWords(index, in: tokens).first
        return before.map(beaufortWords.contains) == true || after == "beaufort" || after == "bft"
    }

    private enum BeaufortReading: Equatable {
        case none, invalid
        case force(Int)
    }

    /// The Beaufort force the words give, if any. A force must be the only reading, and a
    /// whole number from 0 to 12.
    private static func beaufort(in tokens: [Token]) -> BeaufortReading {
        for (index, token) in tokens.enumerated() {
            guard case .number(let value) = token else { continue }
            let before = index > 0 ? tokens[index - 1].word : nil
            let after = index + 1 < tokens.count ? tokens[index + 1].word : nil
            guard before.map(beaufortWords.contains) == true || after == "beaufort" || after == "bft" else { continue }
            let others = numberIndices(tokens).filter { $0 != index && !isDirection(at: $0, in: tokens) }
            guard others.isEmpty, value == value.rounded(), (0...12).contains(value) else { return .invalid }
            return .force(Int(value))
        }
        return .none
    }

    private static let compassNames: [String: Double] = {
        let names = [
            "north", "northnortheast", "northeast", "eastnortheast", "east", "eastsoutheast", "southeast",
            "southsoutheast", "south", "southsouthwest", "southwest", "westsouthwest", "west", "westnorthwest",
            "northwest", "northnorthwest",
        ]
        let abbreviations = [
            "n", "nne", "ne", "ene", "e", "ese", "se", "sse", "s", "ssw", "sw", "wsw", "w", "wnw", "nw", "nnw",
        ]
        var table: [String: Double] = [:]
        for (index, name) in names.enumerated() {
            table[name] = Double(index) * 22.5
            table[abbreviations[index]] = Double(index) * 22.5
        }
        return table
    }()

    private static let compassParts: Set<String> = [
        "north", "south", "east", "west", "northeast", "northwest", "southeast", "southwest",
    ]

    /// "southwesterly" → "southwest".
    private static func compassStem(_ word: String) -> String {
        word.hasSuffix("erly") ? String(word.dropLast(4)) : word
    }

    /// A compass point starting at `index` ("south west", "southwest", "SW",
    /// "southwesterly"), with how many tokens it took.
    private static func compassPoint(in tokens: [Token], at index: Int) -> (Double, Int)? {
        guard case .word(let first) = tokens[index] else { return nil }
        if first.count <= 3, let abbreviation = compassNames[first] { return (abbreviation, 1) }
        var name = ""
        var length = 0
        while index + length < tokens.count, case .word(let word) = tokens[index + length] {
            let part = compassStem(word)
            guard compassParts.contains(part) else { break }
            name += part
            length += 1
            if part != word { break }
        }
        guard length > 0, let bearing = compassNames[name] else { return nil }
        return (bearing, length)
    }
}
