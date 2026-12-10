import Foundation

/// Fills log entry fields from a spoken transcript with a small closed grammar: one fixed
/// phrase per field, read by the app. No language model picks words or numbers.
///
/// The phrases (docs/voyage-log.md has the full list):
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
/// - **The sentence is the phrase alone.** Its sentence holds nothing but the phrase and
///   its end: no other word, number or mark (a comma, a dash, a slash, a bracket, a quote,
///   an ellipsis), and it is not a question.
/// - **One phrase.** Its phrase is said exactly once in the transcript, counting every
///   spelling ("15 knots", "15kn", "fifteen knots").
/// - **Nothing else said about it.** None of the field's words (its keyword, units and
///   references: "wind", "knots", "barometer", "hPa", "pascals", "course", "true",
///   "magnetic", "reef", "engine", "sea", …), a compass point (for the wind direction) or a
///   bare number from 900 to 1100 (for the barometer) appears in any other sentence.
///
/// A sentence ends at a run of . ! ? ; or line breaks (a question when the run has a
/// "?"), but not at the point in "29.92", ".5" or an abbreviation ("approx.", "N.E.").
/// Only ASCII letters, digits and spaces, apostrophes, those ends, the comma and "°" are
/// read. Every other character is a blocking mark: a dash, a slash, an ellipsis ("…", or
/// two or more points, spaces between them or not: "..", ". . .", "N.E.."), a leader
/// ("‥"), a full-width or ideographic point, a bullet, "~", any other punctuation or
/// symbol, and every compatibility character. It blocks the sentence it is in and the
/// sentence on each side of it when only ends and spaces separate them. A transcript with
/// no punctuation is one sentence. A word with an apostrophe also names the word before
/// it ("motor's" names the engine), and the phrases never take one.
///
/// A spoken number counts only in one of its value's own spoken forms
/// (`VoyageLogUnits.spokenForms`): "twenty zero" or "zero five" is no number, so its
/// sentence isn't a phrase.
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
            guard let words = phraseWords(sentence.tokens) else { continue }
            for phrase in phrases {
                if let readings = phrase(words) { matches.append(Match(sentence: number, readings: readings)) }
            }
        }
        var mentioned = Set<VoyageLogField>()
        for (number, sentence) in sentences.enumerated() where !matches.contains(where: { $0.sentence == number }) {
            for token in sentence.tokens { mentioned.formUnion(mentions(token)) }
        }

        var fields = VoyageLogFields()
        var filled = Set<VoyageLogField>()
        for field in VoyageLogField.allCases {
            let said = matches.filter { $0.readings.contains { $0.field == field } }
            guard said.count == 1, !mentioned.contains(field), let match = said.first,
                !sentences[match.sentence].isQuestion,
                let value = match.readings.first(where: { $0.field == field })?.value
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
        /// Punctuation inside a sentence: a comma, a dash, a slash, an ellipsis ("…"), "~".
        case mark(Character)
        /// The point after an abbreviation ("approx.", "N.E."): not the end of a sentence.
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

    /// A transcript's sentences as lowercased words, numbers and marks.
    ///
    /// Only the characters in `isAllowed` are read: ASCII letters, digits and spaces,
    /// apostrophes, the ends . ? ! ;, the comma and "°". Every other character (a dash, a
    /// slash, an ellipsis, a leader "‥", a full-width or ideographic point, a bullet, "~",
    /// any other punctuation or symbol, and every compatibility character) is a blocking
    /// mark: it blocks the sentence it is in, the one before when it follows an end, and
    /// the one after when an end follows it. Ellipses made of points are found before
    /// anything else (`markingEllipses`), so no abbreviation or end takes one of their
    /// points. A dash or slash between words still separates them ("wind-speed" is
    /// "wind", "-", "speed").
    static func sentences(_ text: String) -> [Sentence] {
        let characters = markingEllipses(text.lowercased().map { apostrophes.contains($0) ? "'" : $0 })
        var sentences: [Sentence] = []
        var raw: [Token] = []
        func end(question: Bool) {
            sentences.append(Sentence(tokens: readNumbers(raw), isQuestion: question))
            // A blocking mark right before an end ("...?", "~.") marks the next sentence too.
            if let last = raw.last, isBlocking(last) { raw = [last] } else { raw = [] }
        }
        func isDigit(_ index: Int) -> Bool {
            characters.indices.contains(index) && characters[index].isASCII && characters[index].isNumber
        }
        func isLetter(_ index: Int) -> Bool {
            characters.indices.contains(index) && characters[index].isASCII && characters[index].isLetter
        }
        func isSpace(_ index: Int) -> Bool {
            characters.indices.contains(index) && characters[index].isASCII && characters[index].isWhitespace
        }
        func isPoint(_ index: Int) -> Bool { characters.indices.contains(index) && characters[index] == "." }
        /// A character that ends a sentence, unless it is a point before digits (".5").
        func isEnd(_ index: Int) -> Bool {
            guard characters.indices.contains(index) else { return false }
            let character = characters[index]
            if character == "." { return !isDigit(index + 1) }
            return "!?;".contains(character) || (character.isASCII && character.isNewline)
        }

        var index = 0
        while index < characters.count {
            let character = characters[index]
            if !isAllowed(character) {
                // Right after an end ("Engine off. ... Sea calm"), it marks the sentence before too.
                if raw.isEmpty, let last = sentences.indices.last,
                    !(sentences[last].tokens.last.map(isBlocking) ?? false)
                {
                    sentences[last].tokens.append(.mark(character))
                }
                if !(raw.last.map(isBlocking) ?? false) { raw.append(.mark(character)) }
                index += 1
            } else if isLetter(index) {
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
                    if isLetter(next) {
                        word.append(current)
                    } else if current == "'", isLetter(next - 1), isLetter(next + 1) {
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
                // One run of ends, spaces between them included: "!?", "?!", ". .".
                var question = false
                var next = index
                while next < characters.count {
                    if isEnd(next) {
                        question = question || characters[next] == "?"
                        next += 1
                    } else if isSpace(next) {
                        var after = next
                        while isSpace(after), !isEnd(after) { after += 1 }
                        guard isEnd(after) else { break }
                        next = after
                    } else {
                        break
                    }
                }
                end(question: question)
                index = next
            } else if isSpace(index) {
                index += 1
            } else if character == "\u{00B0}" {
                raw.append(.word("degrees"))
                index += 1
            } else {
                raw.append(.mark(character))
                index += 1
            }
        }
        if raw.contains(where: { !isBlocking($0) }) || sentences.isEmpty { end(question: false) }
        return sentences
    }

    /// The characters a transcript may hold without blocking: ASCII letters, digits and
    /// spaces, the apostrophe (curly ones are read as "'" first), the ends . ? ! ;, the
    /// comma and "°". An allowlist, so a character nobody listed blocks: every ASCII
    /// character is its own compatibility form, so every compatibility character (a
    /// full-width point, a leader "‥") blocks too, rather than being folded into an
    /// allowed one.
    static func isAllowed(_ character: Character) -> Bool {
        (character.isASCII
            && (character.isLetter || character.isNumber || character.isWhitespace || ".,?!;'".contains(character)))
            || character == "\u{00B0}"
    }

    /// A mark that blocks its sentence and the ones beside it: any mark but the comma and
    /// an apostrophe outside a word, which block only the sentence they are in.
    static func isBlocking(_ token: Token) -> Bool {
        if case .mark(let character) = token { return character != "," && character != "'" }
        return false
    }

    /// Apostrophes, all read as "'": "motor’s" is "motor's".
    static let apostrophes: Set<Character> = ["'", "\u{2019}", "\u{2018}", "\u{02BC}"]

    /// The characters with every ellipsis made one "…": a run of two or more points, with
    /// or without spaces between them, and any "…" ("..", ". . .", "N.E.. ", "… ."). The
    /// run's first point may be an abbreviation's or an end's; it is the ellipsis's now.
    static func markingEllipses(_ characters: [Character]) -> [Character] {
        var marked: [Character] = []
        var index = 0
        while index < characters.count {
            let character = characters[index]
            guard character == "." || character == "\u{2026}" else {
                marked.append(character)
                index += 1
                continue
            }
            var points = 0
            var last = index
            var next = index
            while next < characters.count {
                let current = characters[next]
                if current == "." {
                    points += 1
                } else if current == "\u{2026}" {
                    points += 2
                } else if !(current.isASCII && current.isWhitespace) {
                    break
                }
                if current == "." || current == "\u{2026}" { last = next }
                next += 1
            }
            if points >= 2 {
                marked.append("\u{2026}")
                index = last + 1
            } else {
                marked.append(character)
                index += 1
            }
        }
        return marked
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

    /// A sentence's words and numbers, if it has nothing else: no mark, and an
    /// abbreviation's point only at its end ("wind from N.E."). Nil otherwise, so no
    /// phrase reads it.
    static func phraseWords(_ tokens: [Token]) -> [Token]? {
        let words = tokens.last == .abbreviationEnd ? Array(tokens.dropLast()) : tokens
        return words.allSatisfy { $0.word != nil || $0.number != nil } ? words : nil
    }

    // MARK: Phrases

    struct Match {
        var sentence: Int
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

    /// Reads a whole sentence as a phrase: nil unless every word of it fits.
    typealias Phrase = @Sendable (_ sentence: [Token]) -> [Reading]?

    static let phrases: [Phrase] = [wind, barometer, course, boatSpeed, reefs, engine, seaState]

    /// "wind [speed] <N> knots [from <direction>]", "wind force <N> [from <direction>]",
    /// "wind from <direction>".
    static func wind(_ sentence: [Token]) -> [Reading]? {
        guard word(sentence, 0) == "wind" else { return nil }
        var next = 1
        var readings: [Reading] = []
        if word(sentence, next) == "speed" { next += 1 }
        if let knots = number(sentence, next), let unit = word(sentence, next + 1),
            VoyageLogUnits.knotWords.contains(unit)
        {
            let speed = SpeedUnit.knots.toSI(knots)
            readings.append(
                Reading(field: .windSpeed, value: speed <= VoyageLogUnits.windSpeedLimit ? .number(speed) : nil))
            next += 2
        } else if word(sentence, next) == "force", let force = number(sentence, next + 1) {
            let valid = force == force.rounded() && (0...12).contains(force)
            readings.append(Reading(field: .windSpeed, value: valid ? .beaufort(Int(force)) : nil))
            next += 2
        } else if next != 1 {
            return nil
        }
        if word(sentence, next) == "from" {
            guard let bearing = direction(Array(sentence[(next + 1)...])) else { return nil }
            readings.append(Reading(field: .windDirection, value: bearing.map(Value.number)))
            next = sentence.count
        }
        return !readings.isEmpty && next == sentence.count ? readings : nil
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
    static func barometer(_ sentence: [Token]) -> [Reading]? {
        guard let keyword = word(sentence, 0), ["barometer", "baro", "pressure"].contains(keyword),
            let reading = number(sentence, 1)
        else { return nil }
        let pascals: Double
        let unit = Array(sentence[2...])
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
    static func course(_ sentence: [Token]) -> [Reading]? {
        guard let keyword = word(sentence, 0), keyword == "course" || keyword == "heading",
            number(sentence, 1) != nil, let bearing = direction(Array(sentence[1...]))
        else { return nil }
        return [Reading(field: .course, value: bearing.map(Value.number))]
    }

    /// "[boat] speed <N> knots".
    static func boatSpeed(_ sentence: [Token]) -> [Reading]? {
        let start = word(sentence, 0) == "boat" ? 1 : 0
        guard word(sentence, start) == "speed", let knots = number(sentence, start + 1),
            let unit = word(sentence, start + 2), VoyageLogUnits.knotWords.contains(unit), sentence.count == start + 3
        else { return nil }
        let speed = SpeedUnit.knots.toSI(knots)
        return [Reading(field: .speed, value: speed <= VoyageLogUnits.boatSpeedLimit ? .number(speed) : nil)]
    }

    /// "<N> reefs", "reef <N>".
    static func reefs(_ sentence: [Token]) -> [Reading]? {
        guard sentence.count == 2 else { return nil }
        let count: Double
        if let said = number(sentence, 0), let unit = word(sentence, 1), VoyageLogUnits.reefWords.contains(unit) {
            count = said
        } else if word(sentence, 0) == "reef", let said = number(sentence, 1) {
            count = said
        } else {
            return nil
        }
        let valid = count == count.rounded() && (0...4).contains(count)
        return [Reading(field: .reefs, value: valid ? .number(count) : nil)]
    }

    /// "engine on | off | running | stopped", or "motor …".
    static func engine(_ sentence: [Token]) -> [Reading]? {
        guard sentence.count == 2, let keyword = word(sentence, 0), keyword == "engine" || keyword == "motor" else {
            return nil
        }
        switch word(sentence, 1) {
        case "on", "running": return [Reading(field: .engine, value: .on(true))]
        case "off", "stopped": return [Reading(field: .engine, value: .on(false))]
        default: return nil
        }
    }

    /// "sea [state] <Douglas name>", "<Douglas name> sea".
    static func seaState(_ sentence: [Token]) -> [Reading]? {
        if let keyword = word(sentence, 0), keyword == "sea" || keyword == "seas" {
            let start = word(sentence, 1) == "state" ? 2 : 1
            guard let (state, length) = douglas(sentence, start), start + length == sentence.count else { return nil }
            return [Reading(field: .seaState, value: .sea(state))]
        }
        guard let (state, length) = douglas(sentence, 0), let keyword = word(sentence, length),
            keyword == "sea" || keyword == "seas", sentence.count == length + 1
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
    /// barometer-like number (900 to 1100). A word with an apostrophe counts as the word
    /// before it as well ("motor's", "wind's", "sea'll").
    static func mentions(_ token: Token) -> Set<VoyageLogField> {
        switch token {
        case .mark, .abbreviationEnd: return []
        case .word(let word):
            // A contraction or possessive names its word too: "motor's", "wind'll".
            var fields = Set<VoyageLogField>()
            for name in [word, String(word.prefix { $0 != "'" })] {
                fields.formUnion(fieldWords[name] ?? [])
                if VoyageLogUnits.isCompassWord(name) { fields.insert(.windDirection) }
            }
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
}
