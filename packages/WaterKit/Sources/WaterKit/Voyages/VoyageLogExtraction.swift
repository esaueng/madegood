import Foundation

/// Fills log entry fields from a spoken transcript with a small closed grammar: one fixed
/// phrase per field, read by the app. No language model picks words or numbers.
///
/// Each phrase must be a whole clause, word for word: a clause runs between sentence ends,
/// commas and other marks. The phrases (docs/voyage-log.md has the full list):
///
/// - wind: "wind [speed] <N> knots" or "wind force <N>", optionally followed by "from
///   <direction>"; or "wind from <direction>". A direction is a compass point
///   ("southwest", "south west", "SW", "N.E.") or "<N> [degrees] true".
/// - barometer: "barometer <N> [hPa | millibars | inches [of mercury]]" (a bare reading
///   from 900 to 1100 is hPa) or "pressure <N> (hPa | millibars | inches [of mercury])".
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
/// - **Nothing else said about it.** None of the field's words (its keyword, units and
///   references: "wind", "knots", "barometer", "hPa", "pascals", "course", "true",
///   "magnetic", "reef", "engine", "sea", …), a compass point (for the wind direction) or a
///   bare number from 900 to 1100 (for the barometer) appears anywhere else in the
///   transcript. Words joined by a dash or slash count separately ("wind-speed").
/// - **A plain sentence.** The phrase's sentence has no marker at all (a range, an
///   alternative, a hedge, a bound, a gust, a change, a negation, a question, "~", "+"),
///   and, for a reading that is a number or a direction, no other number. A sentence ends
///   at a run of . ! ? … ; or line breaks (a question when the run has a "?"), but not at
///   the point in "29.92", ".5" or an abbreviation ("approx.", "N.E."). A transcript with
///   no punctuation is one sentence.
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
            for clause in clauses(sentence.tokens) {
                let words = Array(sentence.tokens[clause])
                for phrase in phrases {
                    if let readings = phrase(words) {
                        matches.append(Match(sentence: number, range: clause, readings: readings))
                    }
                }
            }
        }
        var mentioned = Set<VoyageLogField>()
        for (number, sentence) in sentences.enumerated() {
            let covered = matches.filter { $0.sentence == number }.map(\.range)
            for index in sentence.tokens.indices where !covered.contains(where: { $0.contains(index) }) {
                mentioned.formUnion(mentions(sentence.tokens[index]))
            }
        }

        var fields = VoyageLogFields()
        var filled = Set<VoyageLogField>()
        for field in VoyageLogField.allCases {
            let said = matches.filter { $0.readings.contains { $0.field == field } }
            guard said.count == 1, !mentioned.contains(field), let match = said.first,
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

    // MARK: Tokens, sentences and clauses

    enum Token: Equatable {
        case word(String)
        case number(Double)
        /// Punctuation inside a sentence: a comma, a dash, a slash, "~". It ends a clause.
        case mark(Character)
        /// The point after an abbreviation ("approx.", "N.E."): not the end of a sentence,
        /// but the end of a clause.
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
        /// Its end had a "?".
        var isQuestion = false
    }

    /// Words whose point doesn't end a sentence: "approx. 15 knots".
    static let abbreviations: Set<String> = [
        "approx", "appx", "apx", "abt", "est", "ca", "etc", "vs", "no", "nr", "st", "deg", "degs", "max", "min", "avg",
        "hr", "hrs", "mr", "mrs", "ms", "dr", "capt", "cpt", "lt",
    ]

    /// Marks that join words or numbers: "south-southwest", "wind-speed", "5-10", "1/2".
    static let joiningMarks: Set<Character> = ["-", "\u{2212}", "\u{2013}", "\u{2014}", "\u{2010}", "/"]

    /// A transcript's sentences as lowercased words, numbers and marks. Words joined by a
    /// dash or slash are separate words ("wind-speed" is "wind speed"); a dash or slash
    /// next to a number is a mark ("5-10", "-5", "15-knots").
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
        /// A character that ends a sentence, unless it is a point before digits (".5").
        func isEnd(_ index: Int) -> Bool {
            guard characters.indices.contains(index) else { return false }
            let character = characters[index]
            if character == "." { return !isDigit(index + 1) }
            return "!?\u{2026};".contains(character) || character.isNewline
        }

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
                    } else {
                        break
                    }
                    next += 1
                }
                raw.append(.word(word))
                if isPoint(next), abbreviations.contains(word) {
                    raw.append(.abbreviationEnd)
                    next += 1
                } else if characters.indices.contains(next), joiningMarks.contains(characters[next]),
                    isLetter(next + 1)
                {
                    next += 1  // "south-southwest", "wind-speed": two words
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
            } else if character == "." && isDigit(index + 1) {
                raw.append(.word("point"))  // ".5"
                index += 1
            } else if isEnd(index) {
                // One run of ends, spaces between them included: "!?", "...?", ". …".
                var question = false
                var next = index
                while next < characters.count {
                    if isEnd(next) {
                        question = question || characters[next] == "?"
                        next += 1
                    } else if characters[next].isWhitespace {
                        var after = next
                        while after < characters.count, characters[after].isWhitespace, !isEnd(after) { after += 1 }
                        guard isEnd(after) else { break }
                        next = after
                    } else {
                        break
                    }
                }
                end(question: question)
                index = next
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
        if !raw.isEmpty || sentences.isEmpty { end(question: false) }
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

    /// The clauses of a sentence: the runs between marks. An abbreviation's point ends a
    /// clause only at the end of the sentence or before a mark ("wind from N.E."); inside
    /// a clause it stays, so no phrase reads it ("wind from N.E. ahead", "wind approx.
    /// 15 kn").
    static func clauses(_ tokens: [Token]) -> [Range<Int>] {
        var clauses: [Range<Int>] = []
        var start = 0
        for (index, token) in tokens.enumerated() {
            let endsClause: Bool
            switch token {
            case .mark: endsClause = true
            case .abbreviationEnd:
                if index + 1 == tokens.count {
                    endsClause = true
                } else if case .mark = tokens[index + 1] {
                    endsClause = true
                } else {
                    endsClause = false
                }
            case .word, .number: endsClause = false
            }
            if endsClause {
                if index > start { clauses.append(start..<index) }
                start = index + 1
            }
        }
        if tokens.count > start { clauses.append(start..<tokens.count) }
        return clauses
    }

    // MARK: Phrases

    struct Match {
        var sentence: Int
        /// The phrase's clause in its sentence.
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

    /// Reads a whole clause as a phrase: nil unless every word of it fits.
    typealias Phrase = @Sendable (_ clause: [Token]) -> [Reading]?

    static let phrases: [Phrase] = [wind, barometer, course, boatSpeed, reefs, engine, seaState]

    /// "wind [speed] <N> knots [from <direction>]", "wind force <N> [from <direction>]",
    /// "wind from <direction>".
    static func wind(_ clause: [Token]) -> [Reading]? {
        guard word(clause, 0) == "wind" else { return nil }
        var next = 1
        var readings: [Reading] = []
        if word(clause, next) == "speed" { next += 1 }
        if let knots = number(clause, next), let unit = word(clause, next + 1),
            VoyageLogUnits.knotWords.contains(unit)
        {
            let speed = SpeedUnit.knots.toSI(knots)
            readings.append(
                Reading(field: .windSpeed, value: speed <= VoyageLogUnits.windSpeedLimit ? .number(speed) : nil))
            next += 2
        } else if word(clause, next) == "force", let force = number(clause, next + 1) {
            let valid = force == force.rounded() && (0...12).contains(force)
            readings.append(Reading(field: .windSpeed, value: valid ? .beaufort(Int(force)) : nil))
            next += 2
        } else if next != 1 {
            return nil
        }
        if word(clause, next) == "from" {
            guard let bearing = direction(Array(clause[(next + 1)...])) else { return nil }
            readings.append(Reading(field: .windDirection, value: bearing.map(Value.number)))
            next = clause.count
        }
        return !readings.isEmpty && next == clause.count ? readings : nil
    }

    /// The whole of `words` as a direction: a compass point, or "<N> [degrees] true", with
    /// an optional "the". Nil when they aren't one; `.some(nil)` for a magnetic bearing.
    static func direction(_ words: [Token]) -> Double?? {
        var next = 0
        if word(words, next) == "the" { next += 1 }
        if let bearing = number(words, next) {
            next += 1
            if let unit = word(words, next), VoyageLogUnits.degreeWords.contains(unit) { next += 1 }
            guard let reference = word(words, next), next + 1 == words.count else { return nil }
            if reference == "true" {
                return .some((0...360).contains(bearing) ? bearing.truncatingRemainder(dividingBy: 360) : nil)
            }
            return VoyageLogUnits.magneticWords.contains(reference) ? .some(nil) : nil
        }
        let names = words[next...].compactMap(\.word)
        guard names.count == words.count - next, !names.isEmpty,
            let (bearing, length) = VoyageLogUnits.compassPoint(names, at: 0), length == names.count
        else { return nil }
        return .some(bearing)
    }

    /// "barometer <N> [hPa | millibars | inches [of mercury]]", "pressure <N> (hPa |
    /// millibars | inches [of mercury])". Any other word after the number, an unknown
    /// unit included, means no phrase.
    static func barometer(_ clause: [Token]) -> [Reading]? {
        guard let keyword = word(clause, 0), ["barometer", "baro", "pressure"].contains(keyword),
            let reading = number(clause, 1)
        else { return nil }
        let pascals: Double
        let unit = Array(clause[2...])
        if unit.isEmpty {
            guard keyword != "pressure", (900...1100).contains(reading) else { return nil }
            pascals = reading * 100
        } else if unit.count == 1, let name = unit[0].word, VoyageLogUnits.hectopascalWords.contains(name) {
            pascals = reading * 100
        } else if let name = unit[0].word, VoyageLogUnits.inchWords.contains(name),
            unit.count == 1 || unit.dropFirst().map(\.word) == ["of", "mercury"]
        {
            pascals = reading * VoyageLogUnits.pascalsPerInchOfMercury
        } else {
            return nil
        }
        let valid = VoyageLogUnits.barometerRange.contains(pascals)
        return [Reading(field: .barometer, value: valid ? .number(pascals) : nil)]
    }

    /// "course <N> [degrees] true", "heading <N> [degrees] true"; magnetic is said but
    /// not read.
    static func course(_ clause: [Token]) -> [Reading]? {
        guard let keyword = word(clause, 0), keyword == "course" || keyword == "heading",
            number(clause, 1) != nil, let bearing = direction(Array(clause[1...]))
        else { return nil }
        return [Reading(field: .course, value: bearing.map(Value.number))]
    }

    /// "[boat] speed <N> knots".
    static func boatSpeed(_ clause: [Token]) -> [Reading]? {
        let start = word(clause, 0) == "boat" ? 1 : 0
        guard word(clause, start) == "speed", let knots = number(clause, start + 1),
            let unit = word(clause, start + 2), VoyageLogUnits.knotWords.contains(unit), clause.count == start + 3
        else { return nil }
        let speed = SpeedUnit.knots.toSI(knots)
        return [Reading(field: .speed, value: speed <= VoyageLogUnits.boatSpeedLimit ? .number(speed) : nil)]
    }

    /// "<N> reefs", "reef <N>".
    static func reefs(_ clause: [Token]) -> [Reading]? {
        guard clause.count == 2 else { return nil }
        let count: Double
        if let said = number(clause, 0), let unit = word(clause, 1), VoyageLogUnits.reefWords.contains(unit) {
            count = said
        } else if word(clause, 0) == "reef", let said = number(clause, 1) {
            count = said
        } else {
            return nil
        }
        let valid = count == count.rounded() && (0...4).contains(count)
        return [Reading(field: .reefs, value: valid ? .number(count) : nil)]
    }

    /// "engine on | off | running | stopped", or "motor …".
    static func engine(_ clause: [Token]) -> [Reading]? {
        guard clause.count == 2, let keyword = word(clause, 0), keyword == "engine" || keyword == "motor" else {
            return nil
        }
        switch word(clause, 1) {
        case "on", "running": return [Reading(field: .engine, value: .on(true))]
        case "off", "stopped": return [Reading(field: .engine, value: .on(false))]
        default: return nil
        }
    }

    /// "sea [state] <Douglas name>", "<Douglas name> sea".
    static func seaState(_ clause: [Token]) -> [Reading]? {
        if let keyword = word(clause, 0), keyword == "sea" || keyword == "seas" {
            let start = word(clause, 1) == "state" ? 2 : 1
            guard let (state, length) = douglas(clause, start), start + length == clause.count else { return nil }
            return [Reading(field: .seaState, value: .sea(state))]
        }
        guard let (state, length) = douglas(clause, 0), let keyword = word(clause, length),
            keyword == "sea" || keyword == "seas", clause.count == length + 1
        else { return nil }
        return [Reading(field: .seaState, value: .sea(state))]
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

    private static func word(_ tokens: [Token], _ index: Int) -> String? {
        tokens.indices.contains(index) ? tokens[index].word : nil
    }

    private static func number(_ tokens: [Token], _ index: Int) -> Double? {
        tokens.indices.contains(index) ? tokens[index].number : nil
    }

    // MARK: The rules

    /// The fields a word or number outside every phrase says something about: one of a
    /// field's words (keywords, units, references), a compass point, or a bare
    /// barometer-like number (900 to 1100).
    static func mentions(_ token: Token) -> Set<VoyageLogField> {
        switch token {
        case .mark, .abbreviationEnd: return []
        case .word(let word):
            var fields = fieldWords[word] ?? []
            if VoyageLogUnits.isCompassWord(word) { fields.insert(.windDirection) }
            return fields
        case .number(let value): return (900...1100).contains(value) ? [.barometer] : []
        }
    }

    /// Each field's words: said anywhere outside its one phrase, they leave it empty.
    static let fieldWords: [String: Set<VoyageLogField>] = {
        var words: [String: Set<VoyageLogField>] = [:]
        func add(_ fields: Set<VoyageLogField>, _ list: some Sequence<String>) {
            for word in list { words[word, default: []].formUnion(fields) }
        }
        add([.windSpeed, .windDirection], ["wind", "winds"])
        add([.windSpeed], ["breeze", "breezes", "force", "beaufort", "bft"])
        add([.windSpeed, .speed], VoyageLogUnits.knotWords)
        add([.course, .windDirection], VoyageLogUnits.degreeWords.union(VoyageLogUnits.magneticWords))
        add([.course, .windDirection], ["true", "bearing"])
        add([.barometer], VoyageLogUnits.hectopascalWords.union(VoyageLogUnits.inchWords))
        add(
            [.barometer],
            [
                "barometer", "baro", "pressure", "mercury", "pascal", "pascals", "pa", "kpa", "kilopascal",
                "kilopascals", "bar", "bars", "psi", "torr", "mmhg",
            ])
        add([.course], ["course", "heading"])
        add([.speed], ["speed", "sog", "stw"])
        add([.reefs], ["reef", "reefs", "reefed", "reefing", "unreefed"])
        add([.engine], ["engine", "engines", "motor", "motoring", "motored", "motorsailing"])
        add([.seaState], ["sea", "seas", "swell", "swells", "waves", "very"])
        add([.seaState], douglasNames.keys)
        return words
    }()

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
                // "5-10", "1/2", "-5", "15-knots"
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
