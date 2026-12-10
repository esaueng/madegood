import Foundation

/// The round trip: the last check before a reading fills, trusting no earlier step.
///
/// When a phrase reads a sentence, every surface form the grammar accepts for exactly what
/// it read is generated (`surfaceForms`): each documented keyword and unit spelling, the
/// number in digits, in words (`VoyageLogUnits.spokenForms`) and digit by digit, and the
/// compass point's names and abbreviations. Only what docs/voyage-log.md lists is
/// generated. The sentence, as written in the transcript, must be one of them. The only
/// folding allowed on it first is A–Z to a–z, every apostrophe to "'", runs of spaces
/// (U+0020) to one, trimming spaces, and dropping the end mark (. ! ? ;) when the sentence
/// ends in exactly one (`canonical`). Its characters must all be in the allowlist before
/// that, so a tab, a line break or any other whitespace blocks.
///
/// So a lexer or parser step that read something the speaker didn't say (a lookalike
/// letter, a stray comma, joined dotted letters, a leading zero) can't fill a field: the
/// text that was said is not a form of the value that was read.
extension VoyageLogExtraction {
    static func roundTrips(_ text: String, _ said: Said) -> Bool {
        guard text.allSatisfy({ isAllowed($0) || apostrophes.contains($0) }) else { return false }
        return surfaceForms(said).contains(canonical(text))
    }

    /// The sentence with only the allowed folding: A–Z lowercased, apostrophes as "'",
    /// trimmed of spaces (U+0020 only), runs of spaces made one, and its end mark dropped
    /// when it ends in exactly one (. ! ? ;). "Wind from N.E.." keeps both points, so it is
    /// no form of a compass point.
    static func canonical(_ text: String) -> String {
        let folded = text.map(folded)
        guard let first = folded.firstIndex(where: { $0 != " " }), let last = folded.lastIndex(where: { $0 != " " })
        else { return "" }
        var sentence = ""
        for character in folded[first...last] where !(character == " " && sentence.last == " ") {
            sentence.append(character)
        }
        let ends = sentence.reversed().prefix { ".!?;".contains($0) }.count
        if ends == 1 { sentence.removeLast() }
        return sentence
    }

    /// Every sentence the grammar accepts for exactly what was said, folded as `canonical`
    /// folds (lowercase, single spaces, no end mark): the phrases of docs/voyage-log.md and
    /// nothing else.
    static func surfaceForms(_ said: Said) -> Set<String> {
        switch said {
        case .wind(let speed, let from):
            var heads: [String] = []
            switch speed {
            case .knots(let knots):
                // "wind [speed] <N> knots"
                let speeds = withUnits(numberForms(knots), VoyageLogUnits.knotWords)
                heads = ["wind", "wind speed"].flatMap { keyword in speeds.map { "\(keyword) \($0)" } }
            case .force(let force):
                // "wind force <N>", never "wind speed force <N>"
                heads = numberForms(force).map { "wind force \($0)" }
            case nil:
                heads = ["wind"]
            }
            guard let from else { return Set(heads) }
            let directions = directionForms(from, withThe: true)
            return Set(heads.flatMap { head in directions.map { "\(head) from \($0)" } })
        case .barometer(let reading, let inches):
            // "barometer <N> [hPa | millibars | inches]", "pressure <N> (hPa | millibars | inches)"
            let numbers = numberForms(reading, grouped: true)
            if inches {
                let units = VoyageLogUnits.inchWords.flatMap { [$0, "\($0) of mercury"] }
                let said = withUnits(numbers, units)
                return Set(["barometer", "pressure"].flatMap { keyword in said.map { "\(keyword) \($0)" } })
            }
            let withUnit = withUnits(numbers, VoyageLogUnits.hectopascalWords)
            let bare = (900...1100).contains(reading) ? numbers : []
            return Set((withUnit + bare).map { "barometer \($0)" } + withUnit.map { "pressure \($0)" })
        case .course(let direction):
            // "course <N> [degrees] true", "heading <N> [degrees] true"
            let directions = directionForms(direction)
            return Set(["course", "heading"].flatMap { keyword in directions.map { "\(keyword) \($0)" } })
        case .boatSpeed(let knots):
            // "[boat] speed <N> knots"
            let speeds = withUnits(numberForms(knots), VoyageLogUnits.knotWords)
            return Set(["speed", "boat speed"].flatMap { keyword in speeds.map { "\(keyword) \($0)" } })
        case .reefs(let count):
            // "<N> reefs", "reef <N>"
            return Set(numberForms(count).flatMap { ["\($0) reefs", "reef \($0)"] })
        case .engine(let on):
            // "engine (on | off | running | stopped)", "motor …"
            let states = on ? ["on", "running"] : ["off", "stopped"]
            return Set(["engine", "motor"].flatMap { keyword in states.map { "\(keyword) \($0)" } })
        case .sea(let state):
            // "sea [state] <Douglas name>", "<Douglas name> sea" ("very rough seas")
            guard let name = douglasNames.first(where: { $0.value == state })?.key ?? veryNames[state] else {
                return []
            }
            return ["sea \(name)", "sea state \(name)", "\(name) sea", "\(name) seas"]
        }
    }

    private static let veryNames: [VoyageSeaState: String] = [.veryRough: "very rough", .veryHigh: "very high"]

    /// A direction's forms: a compass point's names and abbreviations (with an optional
    /// "the" after "from"), or "<N> [degrees] true". A magnetic bearing is recognized, never
    /// filled.
    static func directionForms(_ direction: Said.Direction, withThe: Bool = false) -> [String] {
        switch direction {
        case .compass(let bearing):
            let forms = compassForms(bearing)
            return withThe ? forms + forms.map { "the \($0)" } : forms
        case .degrees(let bearing, let magnetic):
            let numbers = numberForms(bearing, padded: true)
            let degrees = numbers + withUnits(numbers, VoyageLogUnits.degreeWords)
            let references = magnetic ? Array(VoyageLogUnits.magneticWords) : ["true"]
            return degrees.flatMap { said in references.map { "\(said) \($0)" } }
        }
    }

    /// A compass point's forms: its abbreviation ("sw", "s.w.", "s.w") and its name whole
    /// or split into parts ("southwest", "south west").
    static func compassForms(_ bearing: Double) -> [String] {
        let index = Int(bearing / 22.5)
        guard Double(index) * 22.5 == bearing, VoyageLogUnits.compassPointNames.indices.contains(index) else {
            return []
        }
        let abbreviation = VoyageLogUnits.compassAbbreviationList[index]
        let dotted = abbreviation.map { "\($0)." }.joined()
        var forms = [abbreviation, dotted, String(dotted.dropLast())]
        let name = VoyageLogUnits.compassPointNames[index]
        for split in splits(name) + [[name]] { forms.append(split.joined(separator: " ")) }
        return forms
    }

    /// Every way to say a name as compass parts: "southsouthwest" is "south southwest" or
    /// "south south west".
    private static func splits(_ name: Substring) -> [[String]] {
        if name.isEmpty { return [[]] }
        var result: [[String]] = []
        for part in VoyageLogUnits.compassParts where name.hasPrefix(part) {
            for rest in splits(name.dropFirst(part.count)) { result.append([part] + rest) }
        }
        return result
    }

    private static func splits(_ name: String) -> [[String]] { splits(Substring(name)) }

    /// A number's forms: its digits (no leading zeros, but padded to three for a bearing;
    /// "1,013" with its thousands comma only for the barometer), in words, and digit by
    /// digit. A decimal is its shortest digits, and in words with one spoken decimal digit.
    static func numberForms(_ number: Double, padded: Bool = false, grouped: Bool = false) -> [String] {
        guard number >= 0, number < 1_000_000 else { return [] }
        guard number == number.rounded() else {
            let digits = "\(number)"
            var forms = [digits]
            let parts = digits.split(separator: ".")
            if parts.count == 2, parts[1].count == 1, let whole = Int(parts[0]), let tenth = Int(parts[1]) {
                for said in VoyageLogUnits.spokenForms(of: whole) {
                    forms += VoyageLogUnits.digitNames(tenth).map { "\(said) point \($0)" }
                }
            }
            return forms
        }
        let whole = Int(number)
        var digitForms = [String(whole)]
        if padded, whole < 100 {
            digitForms.append(String(repeating: "0", count: 3 - String(whole).count) + String(whole))
        }
        var forms = digitForms
        for digits in digitForms where digits.count >= 2 { forms += digitByDigit(digits) }
        forms += VoyageLogUnits.spokenForms(of: whole)
        if grouped, whole >= 1000 {
            let digits = String(whole)
            forms.append("\(digits.dropLast(3)),\(digits.suffix(3))")
        }
        return forms
    }

    /// "1012" as "one zero one two" and "one oh one two".
    private static func digitByDigit(_ digits: String) -> [String] {
        digits.reduce([""]) { said, digit in
            let names = VoyageLogUnits.digitNames(Int(String(digit))!)
            return said.flatMap { prefix in names.map { prefix.isEmpty ? $0 : "\(prefix) \($0)" } }
        }
    }

    /// Each number with each unit after it, spaced, or joined when the number is digits
    /// ("15 kts", "15kts").
    private static func withUnits(_ numbers: [String], _ units: some Collection<String>) -> [String] {
        numbers.flatMap { number in
            units.flatMap { unit in
                number.last?.isNumber == true ? ["\(number) \(unit)", "\(number)\(unit)"] : ["\(number) \(unit)"]
            }
        }
    }
}
