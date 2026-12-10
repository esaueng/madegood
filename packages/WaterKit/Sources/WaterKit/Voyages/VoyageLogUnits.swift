import Foundation

/// The words and units of spoken log readings: numbers said in words, compass points,
/// speed and pressure units, and the Beaufort scale. `VoyageLogExtraction` reads its
/// fixed phrases with these.
public enum VoyageLogUnits {
    // MARK: Beaufort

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
    /// Pascals.
    static let barometerRange = 85_000.0...110_000.0
    static let pascalsPerInchOfMercury = 3386.389

    // MARK: Units

    // The units a phrase takes: exactly the closed lists in docs/voyage-log.md, which a test
    // checks. Other spellings ("kns", "inhg", "deg") fill nothing; the mention scan still
    // counts them (`unitMentions`).
    static let knotWords: Set<String> = ["knots", "knot", "kn", "kt", "kts"]
    static let hectopascalWords: Set<String> = ["hpa", "hectopascals", "mb", "mbar", "millibars"]
    static let inchWords: Set<String> = ["inches"]
    static let degreeWords: Set<String> = ["degrees"]
    static let magneticWords: Set<String> = ["magnetic"]
    static let reefWords: Set<String> = ["reefs"]
    /// Spellings no phrase takes that still name a field when said in another sentence.
    static let unitMentions: [String: Set<VoyageLogField>] = [
        "kns": [.windSpeed, .speed], "hectopascal": [.barometer], "mbars": [.barometer], "millibar": [.barometer],
        "inch": [.barometer], "inhg": [.barometer], "degree": [.course, .windDirection],
        "deg": [.course, .windDirection], "degs": [.course, .windDirection], "mag": [.course, .windDirection],
        "compass": [.course, .windDirection],
    ]

    // MARK: Numbers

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

    /// The whole number spelled in words starting at `start`, and how many words it took.
    /// It always takes every word of the number: "twenty five" is 25, never 20 and 5;
    /// "one zero one two" (digit by digit) is 1012; "one hundred and twelve" is 112 ("and"
    /// only right after "hundred" or "thousand"); "seven point five" is 7.5. "oh" alone is
    /// not a number.
    ///
    /// The words must be one of the value's own spoken forms, an allowlist: `spokenForms`
    /// in words, or its digits one by one ("zero" or "oh" for 0), with leading zeros only
    /// to make three digits, as in a bearing ("zero four five"). Anything else the parser
    /// could read ("twenty zero", "zero five", "one hundred twenty zero") is no number.
    static func spelledNumber(_ words: [String], at start: Int) -> (value: Double, length: Int)? {
        // Digit by digit: "two seven zero" is 270.
        if digitWords[words[start]] != nil, start + 1 < words.count, digitWords[words[start + 1]] != nil {
            var digits = ""
            var index = start
            while index < words.count, let digit = digitWords[words[index]] {
                digits += String(digit)
                index += 1
            }
            guard !digits.hasPrefix("0") || digits.count == 3 else { return nil }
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
            } else if word == "and", index > start, ["hundred", "thousand"].contains(words[index - 1]),
                index + 1 < words.count,
                digitWords[words[index + 1]] != nil || teenWords[words[index + 1]] != nil
                    || tensWords[words[index + 1]] != nil
            {
                // "one hundred and twelve", "one thousand and twelve"; anywhere else "and"
                // ends the number ("twenty and five" is 20, "and", 5).
            } else {
                break
            }
            index += 1
            consumed = index - start
        }
        guard consumed > 0,
            spokenForms(of: total + group).contains(words[start..<start + consumed].joined(separator: " "))
        else { return nil }
        var value = Double(total + group)
        // "seven point five"
        if index + 1 < words.count, words[index] == "point", let tenths = digitWords[words[index + 1]] {
            value += Double(tenths) / 10
            consumed += 2
        }
        return (value, consumed)
    }

    /// The names of a digit said on its own: "zero" or "oh" for 0, "nine" or "niner" for 9.
    static func digitNames(_ digit: Int) -> [String] {
        digitWords.filter { $0.value == digit }.keys.sorted()
    }

    private static let belowTwenty = [
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve",
        "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen",
    ]
    private static let tensNames = [
        "", "", "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety",
    ]

    /// Every standard English spoken form of a whole number below a million, with and
    /// without "and" after "hundred" or "thousand": 112 is "one hundred twelve" or "one
    /// hundred and twelve"; 1012 is "one thousand twelve" or "one thousand and twelve".
    static func spokenForms(of number: Int) -> Set<String> {
        func belowHundred(_ number: Int) -> String {
            guard number >= 20 else { return belowTwenty[number] }
            return number % 10 == 0 ? tensNames[number / 10] : "\(tensNames[number / 10]) \(belowTwenty[number % 10])"
        }
        func belowThousand(_ number: Int) -> [String] {
            guard number >= 100 else { return [belowHundred(number)] }
            let hundreds = "\(belowTwenty[number / 100]) hundred"
            let rest = number % 100
            guard rest > 0 else { return [hundreds] }
            return ["\(hundreds) \(belowHundred(rest))", "\(hundreds) and \(belowHundred(rest))"]
        }
        guard number >= 0, number < 1_000_000 else { return [] }
        guard number >= 1000 else { return Set(belowThousand(number)) }
        let rest = number % 1000
        var forms = Set<String>()
        for thousands in belowThousand(number / 1000) {
            let head = "\(thousands) thousand"
            guard rest > 0 else {
                forms.insert(head)
                continue
            }
            for tail in belowThousand(rest) {
                forms.insert("\(head) \(tail)")
                if rest < 100 { forms.insert("\(head) and \(tail)") }
            }
        }
        return forms
    }

    // MARK: Compass points

    /// The 16 points, clockwise from north, every 22.5°.
    static let compassPointNames = [
        "north", "northnortheast", "northeast", "eastnortheast", "east", "eastsoutheast", "southeast",
        "southsoutheast", "south", "southsouthwest", "southwest", "westsouthwest", "west", "westnorthwest",
        "northwest", "northnorthwest",
    ]
    /// Their abbreviations, in the same order. Only these are joined from dotted letters
    /// ("n.e." is "ne").
    static let compassAbbreviationList = [
        "n", "nne", "ne", "ene", "e", "ese", "se", "sse", "s", "ssw", "sw", "wsw", "w", "wnw", "nw", "nnw",
    ]
    static let compassAbbreviations = Set(compassAbbreviationList)

    private static let compassNames: [String: Double] = {
        var table: [String: Double] = [:]
        for (index, name) in compassPointNames.enumerated() {
            table[name] = Double(index) * 22.5
            table[compassAbbreviationList[index]] = Double(index) * 22.5
        }
        return table
    }()

    static let compassParts: Set<String> = [
        "north", "south", "east", "west", "northeast", "northwest", "southeast", "southwest",
    ]

    /// "southwesterly" → "southwest".
    private static func compassStem(_ word: String) -> String {
        word.hasSuffix("erly") ? String(word.dropLast(4)) : word
    }

    /// Whether a word names or is part of a compass point: "southwest", "north",
    /// "westerly", "nne".
    static func isCompassWord(_ word: String) -> Bool {
        compassNames[compassStem(word)] != nil || compassParts.contains(compassStem(word))
    }

    /// The bearing (degrees true) of the compass point said from `start`, taking every
    /// word of it: "south west", "southwest", "south-southwest" (written joined),
    /// "southwesterly", "SW". Nil when the words name no point ("north south").
    static func compassPoint(_ words: [String], at start: Int) -> (bearing: Double, length: Int)? {
        let first = words[start]
        if first.count <= 3, let abbreviation = compassNames[first] { return (abbreviation, 1) }
        var name = ""
        var length = 0
        while start + length < words.count {
            let word = words[start + length]
            let part = compassStem(word)
            guard compassParts.contains(part) || (length == 0 && compassNames[part] != nil) else { break }
            name += part
            length += 1
            if part != word { break }
        }
        guard length > 0, let bearing = compassNames[name] else { return nil }
        return (bearing, length)
    }
}
