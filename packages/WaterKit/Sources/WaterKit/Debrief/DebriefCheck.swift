/// What the model writes: sentences with `{fact_id}` placeholders where numbers go, and
/// an optional title. Nothing here is shown until `DebriefCheck` accepts it.
public struct DebriefDraft: Sendable, Hashable, Codable {
    public var observations: [String]
    public var title: String?

    public init(observations: [String], title: String?) {
        self.observations = observations
        self.title = title
    }
}

/// A checked debrief, with every number filled in by the app.
public struct Debrief: Sendable, Hashable {
    public var observations: [String]
    /// A suggested session name, or nil when the model gave none or it failed the check.
    public var suggestedTitle: String?

    public init(observations: [String], suggestedTitle: String?) {
        self.observations = observations
        self.suggestedTitle = suggestedTitle
    }
}

/// The instructions and prompt for the model, and the check on what comes back
/// (docs/session-debrief.md, "The number check").
///
/// The model never writes a number. It writes `{fact_id}` placeholders, and the app puts
/// each fact's value in, formatted in the user's units. A draft is shown only when every
/// sentence passes: placeholders are well formed and name facts in the input; no digits,
/// number words, ordinals or units are left outside placeholders; and no coaching,
/// safety, medical or navigation wording appears. Any failure drops the whole debrief, so
/// the screen shows nothing rather than a wrong or invented figure. A title that fails is
/// dropped on its own: it is optional.
public enum DebriefCheck {
    public static let minimumObservations = 2
    public static let maximumObservations = 4
    /// Characters, before placeholders are filled in.
    public static let maximumObservationLength = 240
    public static let maximumTitleWords = 6
    public static let maximumTitleLength = 48

    public enum Failure: Error, Equatable, Sendable {
        case observationCount(Int)
        case empty
        case tooLong
        case malformedPlaceholder
        case unknownFact(String)
        /// A digit or number word outside a placeholder: a number the app did not supply.
        case number(String)
        /// A unit outside a placeholder; units come with the app's values.
        case unit(String)
        /// Coaching, safety, medical or navigation wording.
        case outOfScope(String)
        /// A comparison the numbers don't support: "{a} is higher than {b}" with a ≤ b, a
        /// comparison with nothing to compare, or "equal" values that differ.
        case comparison(String)
    }

    // MARK: Prompt

    /// The session instructions: what to write and what never to write.
    public static let instructions = """
        You write a short debrief of one water sports session from numbers a sports app \
        has already measured. Write in plain American English.

        Rules:
        - Write two to four observations, each one short sentence, about what the numbers \
        show: comparisons, consistency, changes between laps or halves.
        - Never write a number, digit, number word (such as two, third or twice) or unit \
        yourself. Where a value goes, write its placeholder exactly as listed, in braces, \
        for example {distance}. The app fills in the value with its unit.
        - Compare two values only when the listed values show it, and write both \
        placeholders: "{lap_1_average_speed} was faster than {lap_2_average_speed}". Never \
        call values equal or evenly split unless they read the same.
        - Use only the placeholders listed. Do not invent facts that are not listed.
        - Describe; do not advise. No coaching tips, no safety advice, no health or \
        medical statements, nothing about where to go or how to navigate.
        - Do not mention places, dates, times of day, weather forecasts or people.
        - The title is two to five words without numbers, or empty.
        """

    /// The prompt: the sport, the notes, and each fact with its placeholder and its value
    /// as the user sees it, so the model can compare values without writing them.
    public static func prompt(for input: DebriefInput, format: (DebriefInput.Fact) -> String) -> String {
        var lines = ["Session facts:"]
        lines += input.notes.map { "- \($0)" }
        for fact in input.facts {
            lines.append("- {\(fact.id)}: \(fact.label) = \(format(fact))")
        }
        lines.append("")
        lines.append("Write the debrief using only the placeholders above for values.")
        return lines.joined(separator: "\n")
    }

    // MARK: Check

    /// The checked debrief with values filled in, or the first reason it was rejected.
    public static func check(
        _ draft: DebriefDraft, input: DebriefInput, format: (DebriefInput.Fact) -> String
    ) -> Result<Debrief, Failure> {
        let observations = draft.observations.map(trimmed).filter { !$0.isEmpty }
        guard (minimumObservations...maximumObservations).contains(observations.count) else {
            return .failure(.observationCount(observations.count))
        }
        var rendered: [String] = []
        for observation in observations {
            switch fill(observation, input: input, format: format) {
            case .success(let text): rendered.append(text)
            case .failure(let failure): return .failure(failure)
            }
        }
        return .success(Debrief(observations: rendered, suggestedTitle: checkedTitle(draft.title)))
    }

    /// The title without quotes, or nil when it is empty, too long, or fails any check. A
    /// title has no placeholders: a name carries no numbers.
    public static func checkedTitle(_ title: String?) -> String? {
        guard var title = title.map(trimmed) else { return nil }
        let quotes: Set<Character> = ["\"", "'", "“", "”", "‘", "’"]
        while let first = title.first, quotes.contains(first) { title.removeFirst() }
        while let last = title.last, quotes.contains(last) { title.removeLast() }
        if title.last == "." { title.removeLast() }
        title = trimmed(title)
        guard !title.isEmpty, title.count <= maximumTitleLength,
            words(title).count <= maximumTitleWords, !title.contains("{"), !title.contains("}"),
            screen(title) == nil
        else { return nil }
        return title
    }

    /// One sentence with its placeholders replaced, after the checks.
    static func fill(
        _ sentence: String, input: DebriefInput, format: (DebriefInput.Fact) -> String
    ) -> Result<String, Failure> {
        guard sentence.count <= maximumObservationLength else { return .failure(.tooLong) }
        var output = ""
        var bare = ""
        var facts: [DebriefInput.Fact] = []
        var rest = Substring(sentence)
        while let open = rest.firstIndex(where: { $0 == "{" || $0 == "}" }) {
            guard rest[open] == "{", let close = rest[open...].firstIndex(of: "}") else {
                return .failure(.malformedPlaceholder)
            }
            // Lenient about case and spaces inside the braces; strict about everything else.
            let id = trimmed(String(rest[rest.index(after: open)..<close])).lowercased()
            guard !id.isEmpty, id.allSatisfy({ $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "_") }) else {
                return .failure(.malformedPlaceholder)
            }
            guard let fact = input.fact(id) else { return .failure(.unknownFact(id)) }
            facts.append(fact)
            output += String(rest[..<open]) + format(fact)
            bare += String(rest[..<open]) + " "
            rest = rest[rest.index(after: close)...]
        }
        output += String(rest)
        bare += String(rest)
        if let failure = screen(bare) { return .failure(failure) }
        if let failure = comparison(words(bare), facts: facts, format: format) { return .failure(failure) }
        // A sentence may start with a value written in lowercase, such as "lap 3".
        if let first = output.first, first.isLowercase {
            output = first.uppercased() + output.dropFirst()
        }
        return .success(output)
    }

    /// A comparison must be one the numbers show. A sentence with a comparing word needs two
    /// facts of the same kind, taken in the order they are written:
    /// - "evenly", "the same": the two values read the same;
    /// - a change ("rose", "dropped"): the first value is the earlier one, so "dropped"
    ///   needs the first larger;
    /// - a comparative ("higher", "faster") needs "than", and the first value larger ("faster"
    ///   for times: smaller).
    /// Anything else with a comparing word is rejected: there is nothing to check it against.
    static func comparison(
        _ tokens: [String], facts: [DebriefInput.Fact], format: (DebriefInput.Fact) -> String
    ) -> Failure? {
        let set = Set(tokens)
        let rise = set.intersection(riseWords)
        let fall = set.intersection(fallWords)
        let greater = set.intersection(greaterWords)
        let lesser = set.intersection(lesserWords)
        let equal = set.intersection(equalWords)
        let all = rise.union(fall).union(greater).union(lesser).union(equal)
        guard let word = all.sorted().first else { return nil }
        // The first two facts of one kind: what is being compared.
        var pair: (DebriefInput.Fact, DebriefInput.Fact)?
        search: for (index, first) in facts.enumerated() {
            for second in facts[(index + 1)...] where second.kind == first.kind && second.id != first.id {
                pair = (first, second)
                break search
            }
        }
        let directions = [rise.union(greater), fall.union(lesser), equal].filter { !$0.isEmpty }.count
        guard let (a, b) = pair, directions == 1 else { return .comparison(word) }
        let readTheSame = format(a) == format(b)
        if !equal.isEmpty { return readTheSame ? nil : .comparison(word) }
        if readTheSame { return .comparison(word) }
        let firstLarger = a.value > b.value
        if !rise.isEmpty || !fall.isEmpty {
            return firstLarger == !fall.isEmpty ? nil : .comparison(word)
        }
        guard set.contains("than") else { return .comparison(word) }
        // "Faster" and "slower" about times mean less and more time.
        let speedWords: Set<String> = ["faster", "quicker", "slower", "outpaced"]
        let inverted = a.kind == .duration && !set.isDisjoint(with: speedWords)
        return firstLarger == (!greater.isEmpty != inverted) ? nil : .comparison(word)
    }

    /// Text outside placeholders: no numbers, units or out-of-scope wording.
    static func screen(_ text: String) -> Failure? {
        if let digit = text.first(where: \.isNumber) { return .number(String(digit)) }
        for symbol in ["%", "°", "‰", "½", "¼", "¾", "#"] where text.contains(symbol) {
            return symbol == "%" || symbol == "°" ? .unit(symbol) : .number(symbol)
        }
        let tokens = words(text)
        for (index, word) in tokens.enumerated() {
            if numberWords.contains(word) { return .number(word) }
            if units.contains(word) { return .unit(word) }
            // "The second lap": an ordinal that picks out a lap, split or turn is a number
            // claim the app did not make. "First half" and "second half" are fine: the
            // halves are facts.
            if ordinals.contains(word), index + 1 < tokens.count, counted.contains(tokens[index + 1]) {
                return .number("\(word) \(tokens[index + 1])")
            }
            if outOfScopeWords.contains(word) || outOfScopePrefixes.contains(where: word.hasPrefix) {
                return .outOfScope(word)
            }
        }
        let joined = " " + tokens.joined(separator: " ") + " "
        if let phrase = outOfScopePhrases.first(where: { joined.contains(" \($0) ") }) {
            return .outOfScope(phrase)
        }
        return nil
    }

    /// Lowercased words: runs of letters, with an apostrophe inside a word kept, so
    /// "boat's" is one word and "km/h" is "km" and "h".
    static func words(_ text: String) -> [String] {
        var result: [String] = []
        var current = ""
        for character in text.lowercased() {
            if character.isLetter || (!current.isEmpty && ["'", "’"].contains(character)) {
                current.append(character == "’" ? "'" : character)
            } else {
                if !current.isEmpty { result.append(current.trimmingSuffix("'")) }
                current = ""
            }
        }
        if !current.isEmpty { result.append(current.trimmingSuffix("'")) }
        return result
    }

    private static func trimmed(_ text: String) -> String {
        String(text.drop(while: \.isWhitespace).reversed().drop(while: \.isWhitespace).reversed())
    }

    static let numberWords: Set<String> = [
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven",
        "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen", "twenty",
        "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety", "hundred", "hundreds", "thousand",
        "thousands", "million", "dozen", "dozens", "twice", "thrice", "double", "doubled", "triple", "tripled",
        "quadruple", "third", "thirds", "fourth", "fifth", "sixth", "seventh", "eighth", "ninth", "tenth",
        "quarter", "quarters", "percent", "percentage", "pct",
    ]

    static let greaterWords: Set<String> = [
        "higher", "faster", "more", "longer", "greater", "larger", "bigger", "beyond", "exceeded", "exceeds",
        "exceeding", "above", "quicker", "outpaced",
    ]
    static let lesserWords: Set<String> = [
        "lower", "slower", "less", "shorter", "smaller", "fewer", "below", "behind",
    ]
    static let riseWords: Set<String> = ["rose", "increased", "climbed", "grew", "picked"]
    static let fallWords: Set<String> = ["dropped", "fell", "decreased", "eased", "faded", "slowed", "declined"]
    static let equalWords: Set<String> = [
        "evenly", "even", "equal", "equally", "same", "matched", "matching", "identical", "unchanged",
    ]

    static let ordinals: Set<String> = ["first", "second", "last", "final", "next", "previous", "opening"]
    static let counted: Set<String> = [
        "lap", "laps", "split", "splits", "tack", "tacks", "gybe", "gybes", "jibe", "jibes", "run", "runs", "turn",
        "turns", "interval", "intervals", "stroke", "strokes", "minute", "minutes", "hour", "hours",
    ]

    static let units: Set<String> = [
        "m", "km", "kilometer", "kilometers", "kilometre", "kilometres", "meter", "meters", "metre", "metres", "mi",
        "mile", "miles", "nm", "nmi", "kn", "kt", "kts", "knot", "knots", "mph", "kph", "kmh", "h", "hr", "hrs",
        "hour", "hours", "min", "mins", "minute", "minutes", "s", "sec", "secs", "seconds", "spm", "bpm", "degree",
        "degrees", "ft", "feet", "foot", "yd", "yard", "yards",
    ]

    static let outOfScopeWords: Set<String> = [
        // Coaching and instructions.
        "should", "must", "try", "consider", "recommend", "recommended", "advice", "advise", "tip", "tips",
        "remember", "ensure",
        // Safety.
        "safe", "safely", "safety", "unsafe", "danger", "dangerous", "risk", "risky", "hazard", "hazardous",
        "warning", "caution", "emergency", "rescue", "lifejacket", "pfd", "capsize", "capsized",
        // Health and medical.
        "health", "healthy", "medical", "doctor", "heart", "injury", "injured", "pain", "fatigue", "fatigued",
        "tired", "exhausted", "exhaustion", "calorie", "calories", "hydrate", "hydration", "dehydrated",
        // Navigation, places and weather forecasts.
        "navigate", "navigation", "navigational", "waypoint", "chart", "charts", "steer", "forecast", "forecasts",
    ]

    static let outOfScopePrefixes = ["navigat", "injur", "medic", "exhaust"]

    static let outOfScopePhrases = [
        "next time", "make sure", "need to", "needs to", "focus on", "work on", "be sure", "you could", "you can",
        "life jacket", "heart rate",
    ]
}

extension String {
    fileprivate func trimmingSuffix(_ suffix: Character) -> String {
        var result = self
        while result.last == suffix { result.removeLast() }
        return result
    }
}
