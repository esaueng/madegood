import Foundation

/// Fills log entry fields from a spoken transcript with a small closed grammar: one fixed
/// phrase per field, read by the app. No language model picks words or numbers.
///
/// The phrases (docs/voyage-log.md has the full list):
///
/// - wind: "wind [speed] <N> knots" or "wind force <N>", optionally followed by "from
///   <direction>"; or "wind from <direction>". A direction is a compass point
///   ("southwest", "south west", "SW", "N.E.") or "<N> [degrees] true".
/// - barometer: "barometer <N> [hPa | millibars | inches]" (a bare reading from 900 to
///   1100 is hPa) or "pressure <N> (hPa | millibars | inches)".
/// - course: "course <N> [degrees] true" or "heading <N> [degrees] true". "magnetic" is
///   recognized and left empty: there is no declination model.
/// - boat speed: "[boat] speed <N> knots".
/// - reefs: "<N> reefs" or "reef <N>".
/// - engine: "engine on | off | running | stopped" (or "motor …").
/// - sea state: "sea [state] <Douglas name>" or "<Douglas name> sea".
///
/// `<N>` is digits, with an optional decimal point ("7.5", "1,013"), or a whole number in
/// words, read to its last word: "twenty five" is 25, never 5.
///
/// A field fills only when all of these hold, and stays empty otherwise:
///
/// - **One phrase.** Its phrase is said exactly once in the transcript, counting every
///   spelling ("15 knots", "15kn", "fifteen knots").
/// - **Nothing else said about it.** Its keyword ("wind", "barometer", "course", "speed",
///   "reef", "engine", "sea"), its unit with a number ("20 knots", "1013 hPa", "220
///   true", "2 reefs", "force 5") or, for the wind direction, a compass point, appears
///   nowhere else in the transcript.
/// - **A plain sentence.** The phrase's sentence has no marker at all (a range, an
///   alternative, a hedge, a bound, a gust, a change, a negation, a question, "~", "+"),
///   and, for a reading that is a number or a direction, no other number. Sentences end at
///   . ; ! ? and line breaks, but not at the point in "29.92", ".5" or an abbreviation
///   ("approx.", "N.E."). A transcript with no punctuation is one sentence.
///
/// The entry's note is always the whole transcript, word for word, so nothing said is
/// lost, and every filled field is marked unconfirmed for review.
public enum VoyageLogExtraction {
    /// Fields for review, each one filled by the grammar marked unconfirmed, and the
    /// transcript as the note.
    public static func draft(transcript: String, time: TimeInterval, position: VoyagePosition? = nil) -> VoyageLogEntry
    {
        let (fields, filled) = readings(in: transcript)
        return VoyageLogEntry(
            time: time, position: position, text: transcript.trimmingCharacters(in: .whitespacesAndNewlines),
            transcript: transcript, fields: fields, unconfirmed: filled)
    }

    /// A spoken entry with no readings (listening ended early, so the last words may be
    /// cut off): the transcript is the note and is saved with the entry.
    public static func transcriptOnly(
        _ transcript: String, time: TimeInterval, position: VoyagePosition? = nil
    ) -> VoyageLogEntry {
        VoyageLogEntry(
            time: time, position: position, text: transcript.trimmingCharacters(in: .whitespacesAndNewlines),
            transcript: transcript)
    }

    /// The fields the grammar reads from a transcript, and which ones it filled.
    static func readings(in transcript: String) -> (fields: VoyageLogFields, filled: Set<VoyageLogField>) {
        let sentences = sentences(transcript)
        var matches: [Match] = []
        for (number, sentence) in sentences.enumerated() {
            for start in sentence.tokens.indices {
                for phrase in phrases {
                    if var match = phrase(sentence.tokens, start) {
                        match.sentence = number
                        matches.append(match)
                    }
                }
            }
        }
        var strays = Set<VoyageLogField>()
        for (number, sentence) in sentences.enumerated() {
            let covered = matches.filter { $0.sentence == number }.map(\.range)
            for index in sentence.tokens.indices where !covered.contains(where: { $0.contains(index) }) {
                strays.formUnion(strayFields(sentence.tokens, at: index))
            }
        }

        var fields = VoyageLogFields()
        var filled = Set<VoyageLogField>()
        for field in VoyageLogField.allCases {
            let said = matches.filter { $0.readings.contains { $0.field == field } }
            guard said.count == 1, !strays.contains(field), let match = said.first,
                let value = match.readings.first(where: { $0.field == field })?.value,
                isPlain(sentences[match.sentence], around: match.range, numeric: field.isNumeric)
            else { continue }
            switch (field, value) {
            case (.windSpeed, .number(let speed)): fields.windSpeed = speed
            case (.windSpeed, .beaufort(let force)):
                fields.windSpeed = VoyageLogUnits.beaufortMidpoint(force)
                fields.windBeaufort = force
            case (.windDirection, .number(let bearing)): fields.windDirection = bearing
            case (.barometer, .number(let pascals)): fields.barometer = pascals
            case (.course, .number(let bearing)): fields.course = bearing
            case (.speed, .number(let speed)): fields.speed = speed
            case (.reefs, .number(let reefs)): fields.reefs = Int(reefs)
            case (.engine, .on(let on)): fields.engineOn = on
            case (.seaState, .sea(let state)): fields.seaState = state
            default: continue
            }
            filled.insert(field)
        }
        return (fields, filled)
    }

    // MARK: Tokens and sentences

    enum Token: Equatable {
        case word(String)
        case number(Double)
        /// Punctuation inside a sentence: a comma, a dash, a slash, "~". A phrase never
        /// spans one.
        case mark(Character)
        /// The point after an abbreviation ("approx.", "N.E."): not the end of a sentence,
        /// but a phrase never spans it.
        case abbreviationEnd

        var word: String? {
            if case .word(let word) = self { word } else { nil }
        }

        var number: Double? {
            if case .number(let number) = self { number } else { nil }
        }
    }

    struct Sentence: Equatable {
        var tokens: [Token]
        /// Ended with "?".
        var isQuestion = false
    }

    /// Words whose point doesn't end a sentence: "approx. 15 knots".
    static let abbreviations: Set<String> = [
        "approx", "appx", "apx", "abt", "est", "ca", "etc", "vs", "no", "nr", "st", "deg", "degs", "max", "min", "avg",
        "hr", "hrs", "mr", "mrs", "ms", "dr", "capt", "cpt", "lt",
    ]

    /// A transcript's sentences as lowercased words, numbers and marks.
    static func sentences(_ text: String) -> [Sentence] {
        let characters = Array(text.lowercased())
        var sentences: [Sentence] = []
        var raw: [Token] = []
        func end(question: Bool) {
            sentences.append(Sentence(tokens: readNumbers(raw), isQuestion: question))
            raw = []
        }
        func isDigit(_ index: Int) -> Bool {
            characters.indices.contains(index) && characters[index].isASCII && characters[index].isNumber
        }
        func isLetter(_ index: Int) -> Bool { characters.indices.contains(index) && characters[index].isLetter }
        func isPoint(_ index: Int) -> Bool { characters.indices.contains(index) && characters[index] == "." }

        var index = 0
        while index < characters.count {
            let character = characters[index]
            if character.isLetter {
                if !isLetter(index + 1), isPoint(index + 1) {
                    // Single letters with points: "n.e.", "s.s.w.", "e.g."
                    var letters = ""
                    var next = index
                    var endsWithPoint = false
                    while isLetter(next), !isLetter(next + 1) {
                        letters.append(characters[next])
                        guard isPoint(next + 1) else {
                            next += 1
                            endsWithPoint = false
                            break
                        }
                        next += 2
                        endsWithPoint = true
                    }
                    raw.append(.word(letters))
                    if endsWithPoint { raw.append(.abbreviationEnd) }
                    index = next
                    continue
                }
                var word = ""
                var next = index
                while next < characters.count {
                    let current = characters[next]
                    if current.isLetter {
                        word.append(current)
                    } else if current == "'" || current == "\u{2019}", isLetter(next - 1), isLetter(next + 1) {
                        word.append("'")
                    } else if current == "-" || current == "\u{2010}", isLetter(next - 1), isLetter(next + 1) {
                        // "south-southwest" is one word.
                    } else {
                        break
                    }
                    next += 1
                }
                raw.append(.word(word))
                if isPoint(next), abbreviations.contains(word) {
                    raw.append(.abbreviationEnd)
                    next += 1
                }
                index = next
            } else if isDigit(index) {
                var digits = ""
                var next = index
                while next < characters.count {
                    if isDigit(next) {
                        digits.append(characters[next])
                    } else if isPoint(next), isDigit(next - 1), isDigit(next + 1), !digits.contains(".") {
                        digits.append(".")
                    } else if characters[next] == ",", isDigit(next - 1), !digits.contains("."), isDigit(next + 1),
                        isDigit(next + 2), isDigit(next + 3), !isDigit(next + 4)
                    {
                        // "1,013"
                    } else {
                        break
                    }
                    next += 1
                }
                raw.append(.number(Double(digits)!))
                index = next
            } else if character == "." {
                // A point before digits (".5") is said "point"; any other ends a sentence.
                if isDigit(index + 1) { raw.append(.word("point")) } else { end(question: false) }
                index += 1
            } else if character == "?" {
                end(question: true)
                index += 1
            } else if character == ";" || character == "!" || character.isNewline {
                end(question: false)
                index += 1
            } else if character.isWhitespace {
                index += 1
            } else if character == "\u{00B0}" || character == "\u{00BA}" {
                raw.append(.word("degrees"))
                index += 1
            } else {
                raw.append(.mark(character))
                index += 1
            }
        }
        end(question: false)
        return sentences
    }

    /// Reads numbers said in words, each to its last word: "twenty five" is one number.
    private static func readNumbers(_ raw: [Token]) -> [Token] {
        var tokens: [Token] = []
        var index = 0
        while index < raw.count {
            guard raw[index].word != nil else {
                tokens.append(raw[index])
                index += 1
                continue
            }
            var run: [String] = []
            while index + run.count < raw.count, let word = raw[index + run.count].word { run.append(word) }
            var position = 0
            while position < run.count {
                if let (value, length) = VoyageLogUnits.spelledNumber(run, at: position) {
                    tokens.append(.number(value))
                    position += length
                } else {
                    tokens.append(.word(run[position]))
                    position += 1
                }
            }
            index += run.count
        }
        return tokens
    }

    // MARK: Phrases

    struct Match {
        var sentence = 0
        /// The phrase's tokens in its sentence.
        var range: Range<Int>
        var readings: [Reading]
    }

    struct Reading {
        var field: VoyageLogField
        /// Nil when the phrase is said but gives no usable value: a magnetic course, a
        /// reading out of range.
        var value: Value?
    }

    enum Value: Equatable {
        case number(Double)
        case beaufort(Int)
        case on(Bool)
        case sea(VoyageSeaState)
    }

    typealias Phrase = @Sendable (_ tokens: [Token], _ start: Int) -> Match?

    static let phrases: [Phrase] = [wind, barometer, course, boatSpeed, reefs, engine, seaState]

    /// "wind [speed] <N> knots [from <direction>]", "wind force <N> [from <direction>]",
    /// "wind from <direction>".
    static func wind(_ tokens: [Token], _ start: Int) -> Match? {
        guard word(tokens, start) == "wind" else { return nil }
        var next = start + 1
        var readings: [Reading] = []
        if word(tokens, next) == "speed" { next += 1 }
        if let knots = number(tokens, next), let unit = word(tokens, next + 1), VoyageLogUnits.knotWords.contains(unit)
        {
            let speed = SpeedUnit.knots.toSI(knots)
            readings.append(
                Reading(field: .windSpeed, value: speed <= VoyageLogUnits.windSpeedLimit ? .number(speed) : nil))
            next += 2
        } else if word(tokens, next) == "force", let force = number(tokens, next + 1) {
            let valid = force == force.rounded() && (0...12).contains(force)
            readings.append(Reading(field: .windSpeed, value: valid ? .beaufort(Int(force)) : nil))
            next += 2
        } else if next != start + 1 {
            return nil
        }
        if word(tokens, next) == "from" {
            guard let (bearing, end) = direction(tokens, next + 1) else { return nil }
            readings.append(Reading(field: .windDirection, value: bearing.map(Value.number)))
            next = end
        }
        guard !readings.isEmpty, ends(tokens, next) else { return nil }
        return Match(range: start..<next, readings: readings)
    }

    /// A compass point, or "<N> [degrees] true", from `start`, with an optional "the".
    /// The bearing is nil for a magnetic one.
    static func direction(_ tokens: [Token], _ start: Int) -> (bearing: Double?, end: Int)? {
        var next = start
        if word(tokens, next) == "the" { next += 1 }
        if let bearing = number(tokens, next) {
            next += 1
            if let unit = word(tokens, next), VoyageLogUnits.degreeWords.contains(unit) { next += 1 }
            guard let reference = word(tokens, next) else { return nil }
            if reference == "true" {
                return ((0...360).contains(bearing) ? bearing.truncatingRemainder(dividingBy: 360) : nil, next + 1)
            }
            return VoyageLogUnits.magneticWords.contains(reference) ? (nil, next + 1) : nil
        }
        var words: [String] = []
        while let word = word(tokens, next + words.count) { words.append(word) }
        guard !words.isEmpty, let (bearing, length) = VoyageLogUnits.compassPoint(words, at: 0) else { return nil }
        return (bearing, next + length)
    }

    /// "barometer <N> [hPa | millibars | inches]", "pressure <N> (hPa | millibars | inches)".
    static func barometer(_ tokens: [Token], _ start: Int) -> Match? {
        guard let keyword = word(tokens, start), ["barometer", "baro", "pressure"].contains(keyword),
            let reading = number(tokens, start + 1)
        else { return nil }
        var next = start + 2
        let pascals: Double
        let unit = word(tokens, next) ?? ""
        if VoyageLogUnits.hectopascalWords.contains(unit) {
            pascals = reading * 100
            next += 1
        } else if VoyageLogUnits.inchWords.contains(unit) {
            pascals = reading * VoyageLogUnits.pascalsPerInchOfMercury
            next += 1
            if word(tokens, next) == "of", word(tokens, next + 1) == "mercury" { next += 2 }
        } else if keyword != "pressure", (900...1100).contains(reading) {
            pascals = reading * 100
        } else {
            return nil
        }
        guard ends(tokens, next) else { return nil }
        let valid = VoyageLogUnits.barometerRange.contains(pascals)
        return Match(
            range: start..<next, readings: [Reading(field: .barometer, value: valid ? .number(pascals) : nil)])
    }

    /// "course <N> [degrees] true", "heading <N> [degrees] true"; magnetic is said but
    /// not read.
    static func course(_ tokens: [Token], _ start: Int) -> Match? {
        guard let keyword = word(tokens, start), keyword == "course" || keyword == "heading",
            number(tokens, start + 1) != nil, let (bearing, end) = direction(tokens, start + 1), ends(tokens, end)
        else { return nil }
        return Match(range: start..<end, readings: [Reading(field: .course, value: bearing.map(Value.number))])
    }

    /// "[boat] speed <N> knots", not "wind speed".
    static func boatSpeed(_ tokens: [Token], _ start: Int) -> Match? {
        guard word(tokens, start) == "speed", start == 0 || word(tokens, start - 1) != "wind",
            let knots = number(tokens, start + 1), let unit = word(tokens, start + 2),
            VoyageLogUnits.knotWords.contains(unit), ends(tokens, start + 3)
        else { return nil }
        let speed = SpeedUnit.knots.toSI(knots)
        let first = start > 0 && word(tokens, start - 1) == "boat" ? start - 1 : start
        return Match(
            range: first..<(start + 3),
            readings: [Reading(field: .speed, value: speed <= VoyageLogUnits.boatSpeedLimit ? .number(speed) : nil)])
    }

    /// "<N> reefs", "reef <N>".
    static func reefs(_ tokens: [Token], _ start: Int) -> Match? {
        let count: Double
        if let said = number(tokens, start), let unit = word(tokens, start + 1), VoyageLogUnits.reefWords.contains(unit)
        {
            count = said
        } else if word(tokens, start) == "reef", let said = number(tokens, start + 1) {
            count = said
        } else {
            return nil
        }
        guard ends(tokens, start + 2) else { return nil }
        let valid = count == count.rounded() && (0...4).contains(count)
        return Match(
            range: start..<(start + 2), readings: [Reading(field: .reefs, value: valid ? .number(count) : nil)])
    }

    /// "engine on | off | running | stopped", or "motor …".
    static func engine(_ tokens: [Token], _ start: Int) -> Match? {
        guard let keyword = word(tokens, start), keyword == "engine" || keyword == "motor",
            let state = word(tokens, start + 1), ends(tokens, start + 2)
        else { return nil }
        let on: Bool
        switch state {
        case "on", "running": on = true
        case "off", "stopped": on = false
        default: return nil
        }
        return Match(range: start..<(start + 2), readings: [Reading(field: .engine, value: .on(on))])
    }

    /// "sea [state] <Douglas name>", "<Douglas name> sea".
    static func seaState(_ tokens: [Token], _ start: Int) -> Match? {
        if let keyword = word(tokens, start), keyword == "sea" || keyword == "seas" {
            var next = start + 1
            if word(tokens, next) == "state" { next += 1 }
            guard let (state, length) = douglas(tokens, next), ends(tokens, next + length) else { return nil }
            return Match(
                range: start..<(next + length), readings: [Reading(field: .seaState, value: .sea(state))])
        }
        guard start == 0 || word(tokens, start - 1) != "very", let (state, length) = douglas(tokens, start),
            let keyword = word(tokens, start + length), keyword == "sea" || keyword == "seas",
            ends(tokens, start + length + 1)
        else { return nil }
        return Match(
            range: start..<(start + length + 1), readings: [Reading(field: .seaState, value: .sea(state))])
    }

    static let douglasNames: [String: VoyageSeaState] = [
        "calm": .calm, "smooth": .smooth, "slight": .slight, "moderate": .moderate, "rough": .rough, "high": .high,
        "phenomenal": .phenomenal,
    ]

    private static func douglas(_ tokens: [Token], _ start: Int) -> (VoyageSeaState, Int)? {
        guard let name = word(tokens, start) else { return nil }
        if name == "very" {
            switch word(tokens, start + 1) {
            case "rough": return (.veryRough, 2)
            case "high": return (.veryHigh, 2)
            default: return nil
            }
        }
        return douglasNames[name].map { ($0, 1) }
    }

    /// Whether a phrase can end before `index`: the sentence ends, or a mark or a word
    /// that can't carry the reading on follows. "15 knots" then "from", "south" then
    /// "west", "1012" then "hPa" or "point" carry it on.
    static func ends(_ tokens: [Token], _ index: Int) -> Bool {
        guard tokens.indices.contains(index) else { return true }
        switch tokens[index] {
        case .mark, .abbreviationEnd: return true
        case .number: return false
        case .word(let word): return !carriesOn.contains(word) && !VoyageLogUnits.isCompassWord(word)
        }
    }

    private static let carriesOn: Set<String> = VoyageLogUnits.knotWords.union(VoyageLogUnits.hectopascalWords)
        .union(VoyageLogUnits.inchWords).union(VoyageLogUnits.degreeWords).union(VoyageLogUnits.magneticWords)
        .union(VoyageLogUnits.reefWords).union(douglasNames.keys).union([
            "true", "t", "from", "by", "of", "point", "points", "ish", "plus", "per", "beaufort", "bft", "force",
            "very", "state",
        ])

    private static func word(_ tokens: [Token], _ index: Int) -> String? {
        tokens.indices.contains(index) ? tokens[index].word : nil
    }

    private static func number(_ tokens: [Token], _ index: Int) -> Double? {
        tokens.indices.contains(index) ? tokens[index].number : nil
    }

    // MARK: The rules

    /// The fields a token outside every phrase says something about: a keyword ("wind",
    /// "reef"), a number with a field's unit ("20 knots", "force 5", "1013 hPa", "220
    /// true", "2 reefs"), a bare barometer-like number (900 to 1100), or a compass point.
    static func strayFields(_ tokens: [Token], at index: Int) -> Set<VoyageLogField> {
        switch tokens[index] {
        case .mark, .abbreviationEnd: return []
        case .word(let word):
            if let fields = keywords[word] { return fields }
            return VoyageLogUnits.isCompassWord(word) ? [.windDirection] : []
        case .number(let value):
            var fields = Set<VoyageLogField>()
            let before = self.word(tokens, index - 1) ?? ""
            let after = self.word(tokens, index + 1) ?? ""
            if VoyageLogUnits.knotWords.contains(after) { fields.formUnion([.windSpeed, .speed]) }
            if ["force", "beaufort", "bft"].contains(before) || ["beaufort", "bft"].contains(after) {
                fields.insert(.windSpeed)
            }
            if VoyageLogUnits.hectopascalWords.contains(after) || VoyageLogUnits.inchWords.contains(after)
                || (900...1100).contains(value)
            {
                fields.insert(.barometer)
            }
            if VoyageLogUnits.degreeWords.contains(after) || VoyageLogUnits.magneticWords.contains(after)
                || after == "true"
            {
                fields.formUnion([.course, .windDirection])
            }
            if VoyageLogUnits.reefWords.contains(after) || before == "reef" { fields.insert(.reefs) }
            return fields
        }
    }

    private static let keywords: [String: Set<VoyageLogField>] = [
        "wind": [.windSpeed, .windDirection], "barometer": [.barometer], "baro": [.barometer],
        "pressure": [.barometer], "course": [.course], "heading": [.course], "speed": [.speed], "reef": [.reefs],
        "reefs": [.reefs], "reefed": [.reefs], "reefing": [.reefs], "engine": [.engine], "motor": [.engine],
        "motoring": [.engine], "motorsailing": [.engine], "sea": [.seaState], "seas": [.seaState],
    ]

    /// Whether the sentence around a phrase is plain: not a question, no marker anywhere,
    /// and, for a number or a direction, no number outside the phrase.
    static func isPlain(_ sentence: Sentence, around phrase: Range<Int>, numeric: Bool) -> Bool {
        if sentence.isQuestion { return false }
        let tokens = sentence.tokens
        for (index, token) in tokens.enumerated() {
            switch token {
            case .word(let word):
                if isMarker(word) { return false }
                if numeric, !phrase.contains(index), VoyageLogUnits.countWords.contains(word) { return false }
            case .number:
                if numeric, !phrase.contains(index) { return false }
            case .mark(let mark):
                if markerMarks.contains(mark) { return false }
                // "5-10", "1/2", "-5"
                if joiningMarks.contains(mark), number(tokens, index - 1) != nil || number(tokens, index + 1) != nil {
                    return false
                }
            case .abbreviationEnd: break
            }
        }
        return true
    }

    static let markerMarks: Set<Character> = [
        "~", "\u{2248}", "+", "\u{00B1}", "<", ">", "\u{2264}", "\u{2265}", "%", "\u{00BD}", "\u{00BC}", "\u{00BE}",
    ]
    static let joiningMarks: Set<Character> = ["-", "\u{2212}", "\u{2013}", "\u{2014}", "\u{2010}", "/"]

    static func isMarker(_ word: String) -> Bool {
        markers.contains(word) || word.hasSuffix("n't") || (word.hasSuffix("ish") && word.count > 3)
    }

    /// Words that, anywhere in a sentence, keep its readings from being read: they make a
    /// number a range, an alternative, an estimate, a bound, a gust, a change, a forecast
    /// or a negation, or hedge the sentence.
    static let markers: Set<String> = [
        // Ranges and alternatives
        "to", "through", "thru", "till", "until", "or", "between", "either",
        // Estimates and hedges
        "about", "around", "approximately", "approx", "appx", "apx", "abt", "roughly", "nearly", "almost", "circa",
        "ca", "ish", "so", "odd", "some", "like", "est", "estimated", "estimate", "guess", "think", "maybe",
        "perhaps", "possibly", "probably", "likely", "might", "may", "could", "would", "should", "if", "unless",
        "seems", "seemed", "unsure", "uncertain",
        // Bounds
        "than", "least", "most", "over", "under", "above", "below", "max", "maximum", "min", "minimum", "higher",
        "lower", "more", "less", "fewer", "exceeding", "top", "peak", "peaks", "peaking", "upwards", "plus",
        // Gusts and squalls
        "gust", "gusts", "gusting", "gusty", "squall", "squalls", "squally",
        // Changes
        "up", "down", "increase", "increased", "increasing", "decrease", "decreased", "decreasing", "drop", "dropped",
        "dropping", "fall", "fell", "fallen", "falling", "rise", "rose", "risen", "rising", "build", "built",
        "building", "ease", "eased", "easing", "freshen", "freshened", "freshening", "moderated", "moderating",
        "veer", "veered", "veering", "back", "backed", "backing", "shift", "shifted", "shifting", "picking", "dying",
        "died", "getting", "becoming", "became", "changing", "changed", "then", "later", "earlier", "before",
        "after", "was", "were", "had",
        // Not the reading now, or not this boat's
        "forecast", "forecasted", "expected", "expect", "predicted", "apparent", "relative", "average", "averaging",
        "avg", "mean",
        // Negations
        "not", "no", "never", "without", "nor",
        // Signs and fractions
        "minus", "negative", "point", "half", "halves", "quarter", "quarters", "third", "thirds",
        // Vague counts
        "couple", "few", "several", "dozen", "dozens",
    ]
}

extension VoyageLogField {
    /// Whether the field is a number or a direction, so any other number in its sentence
    /// leaves it empty.
    var isNumeric: Bool {
        switch self {
        case .windSpeed, .windDirection, .barometer, .reefs, .course, .speed: true
        case .sails, .engine, .seaState, .note: false
        }
    }
}
