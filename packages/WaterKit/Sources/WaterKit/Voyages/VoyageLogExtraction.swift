import Foundation

/// Fills log entry fields from a spoken transcript with a small closed grammar: one fixed
/// phrase per field, read by the app. No language model picks words or numbers.
///
/// The phrases (docs/voyage-log.md has the full list and the closed word lists, which a
/// test checks against `VoyageLogUnits`):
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
/// A sentence ends at a run of . ! ? ; (a question when the run has a "?"), but not at
/// the point in "29.92", ".5" or an abbreviation ("approx.", "N.E."). Only ASCII letters
/// and digits, the space (U+0020), apostrophes, those ends, the comma and "°" are read.
/// Every other character is a blocking mark: a tab, a line break or any other whitespace
/// or control character, a dash, a slash, an ellipsis ("…", or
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
/// Last, the round trip (`roundTrips`), which trusts none of the steps before it: the
/// sentence, as written in the transcript and folded only in A–Z case, apostrophes, spaces
/// and one end mark, must be one of the forms the grammar gives exactly the value read.
/// A phrase that fails it is no phrase, so its words count as said about the field.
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
                // The round trip: a reading counts only if the sentence, as said, is one of the
                // forms the grammar gives exactly what was read. It trusts no earlier step.
                if let parse = phrase(words), roundTrips(sentence.text, parse.said) {
                    matches.append(Match(sentence: number, readings: parse.readings))
                }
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
        /// The sentence as written in the transcript, its end included, for the round trip.
        var text = ""
    }

    /// Words whose point doesn't end a sentence: "approx. 15 knots".
    static let abbreviations: Set<String> = [
        "approx", "appx", "apx", "abt", "est", "ca", "etc", "vs", "no", "nr", "st", "deg", "degs", "max", "min", "avg",
        "hr", "hrs", "mr", "mrs", "ms", "dr", "capt", "cpt", "lt",
    ]

    /// A transcript's sentences as words, numbers and marks, lowercased in ASCII only.
    ///
    /// Only the characters in `isAllowed` are read: ASCII letters and digits, the space,
    /// apostrophes, the ends . ? ! ;, the comma and "°". Every other character (a tab, a
    /// line break, any other whitespace or control character, a dash, a
    /// slash, an ellipsis, a leader "‥", a full-width or ideographic point, a bullet, "~",
    /// any other punctuation or symbol, and every compatibility character) is a blocking
    /// mark: it blocks the sentence it is in, the one before when it follows an end, and
    /// the one after when an end follows it. Ellipses made of points are found before
    /// anything else (`markingEllipses`), so no abbreviation or end takes one of their
    /// points. A dash or slash between words still separates them ("wind-speed" is
    /// "wind", "-", "speed").
    static func sentences(_ text: String) -> [Sentence] {
        // Only A–Z are lowercased: any other character keeps its own form, so a lookalike
        // ("K", the Kelvin sign) stays outside the allowlist and blocks.
        let original = Array(text)
        let (characters, origins) = markingEllipses(original.map(folded))
        var sentences: [Sentence] = []
        var raw: [Token] = []
        var start = 0
        /// The transcript's own characters for a range of `characters`.
        func source(_ range: Range<Int>) -> String {
            let lower = range.lowerBound < origins.count ? origins[range.lowerBound] : original.count
            let upper = range.upperBound < origins.count ? origins[range.upperBound] : original.count
            return String(original[lower..<max(lower, upper)])
        }
        func end(question: Bool, at boundary: Int) {
            sentences.append(
                Sentence(tokens: readNumbers(raw), isQuestion: question, text: source(start..<boundary)))
            start = boundary
            // A blocking mark right before an end ("...?", "~.") marks the next sentence too.
            if let last = raw.last, isBlocking(last) { raw = [last] } else { raw = [] }
        }
        func isDigit(_ index: Int) -> Bool {
            characters.indices.contains(index) && characters[index].isASCII && characters[index].isNumber
        }
        func isLetter(_ index: Int) -> Bool {
            characters.indices.contains(index) && characters[index].isASCII && characters[index].isLetter
        }
        func isSpace(_ index: Int) -> Bool { characters.indices.contains(index) && characters[index] == " " }
        func isPoint(_ index: Int) -> Bool { characters.indices.contains(index) && characters[index] == "." }
        /// A character that ends a sentence, unless it is a point before digits (".5").
        func isEnd(_ index: Int) -> Bool {
            guard characters.indices.contains(index) else { return false }
            let character = characters[index]
            if character == "." { return !isDigit(index + 1) }
            return "!?;".contains(character)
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
                    if VoyageLogUnits.compassAbbreviations.contains(letters) {
                        raw.append(.word(letters))
                        if endsWithPoint { raw.append(.abbreviationEnd) }
                        index = next
                    } else if letters.count == 1 {
                        // "plan b.": one letter, and its point is an ordinary end.
                        raw.append(.word(letters))
                        index += 1
                    } else {
                        // Only compass points are joined: "t.r.u.e.", "k.n.o.t.s." and "e.g."
                        // are no words; they block their sentence.
                        raw.append(.word(letters))
                        raw.append(.mark("."))
                        index = next
                    }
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
                var grouped = false
                var next = index
                while next < characters.count {
                    if isDigit(next) {
                        digits.append(characters[next])
                    } else if isPoint(next), isDigit(next - 1), isDigit(next + 1), !digits.contains(".") {
                        digits.append(".")
                    } else if characters[next] == ",", (1...3).contains(digits.count), digits.first != "0",
                        !grouped, isDigit(next + 1), isDigit(next + 2), isDigit(next + 3), !isDigit(next + 4),
                        !(characters.indices.contains(next + 4) && characters[next + 4] == "," && isDigit(next + 5))
                    {
                        // "1,013": one thousands comma in its place, never "0,010" or "1,0,12".
                        grouped = true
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
                end(question: question, at: next)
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
        if raw.contains(where: { !isBlocking($0) }) || sentences.isEmpty { end(question: false, at: characters.count) }
        return sentences
    }

    /// The characters a transcript may hold without blocking: ASCII letters and digits, the
    /// space (U+0020 only: a tab or line break blocks), the apostrophe (curly ones are read as "'" first), the ends . ? ! ;, the
    /// comma and "°". An allowlist, so a character nobody listed blocks: every ASCII
    /// character is its own compatibility form, so every compatibility character (a
    /// full-width point, a leader "‥") blocks too, rather than being folded into an
    /// allowed one.
    static func isAllowed(_ character: Character) -> Bool {
        (character.isASCII && (character.isLetter || character.isNumber || " .,?!;'".contains(character)))
            || character == "\u{00B0}"
    }

    /// A mark that blocks its sentence and the ones beside it: any mark but the comma and
    /// an apostrophe outside a word, which block only the sentence they are in.
    static func isBlocking(_ token: Token) -> Bool {
        if case .mark(let character) = token { return character != "," && character != "'" }
        return false
    }

    /// The only folding before reading: A–Z to a–z, and every apostrophe to "'".
    static func folded(_ character: Character) -> Character {
        if apostrophes.contains(character) { return "'" }
        if character.isASCII, character.isUppercase { return Character(character.lowercased()) }
        return character
    }

    /// Apostrophes, all read as "'": "motor’s" is "motor's".
    static let apostrophes: Set<Character> = ["'", "\u{2019}", "\u{2018}", "\u{02BC}"]

    /// The characters with every ellipsis made one "…": a run of two or more points, with
    /// or without spaces between them, and any "…" ("..", ". . .", "N.E.. ", "… ."). The
    /// run's first point may be an abbreviation's or an end's; it is the ellipsis's now.
    /// Each character comes with its index in `characters`.
    static func markingEllipses(_ characters: [Character]) -> (characters: [Character], origins: [Int]) {
        var marked: [Character] = []
        var origins: [Int] = []
        var index = 0
        while index < characters.count {
            let character = characters[index]
            origins.append(index)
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
        return (marked, origins)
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

    /// What a phrase said, as said (knots, not m/s; the course as spoken, 360 included),
    /// for the round trip.
    enum Said: Equatable {
        enum Speed: Equatable {
            case knots(Double)
            case force(Double)
        }
        enum Direction: Equatable {
            case compass(Double)
            case degrees(Double, magnetic: Bool)
        }
        case wind(speed: Speed?, from: Direction?)
        case barometer(Double, inches: Bool)
        case course(Direction)
        case boatSpeed(Double)
        case reefs(Double)
        case engine(on: Bool)
        case sea(VoyageSeaState)
    }

    struct Parse {
        var readings: [Reading]
        var said: Said
    }

    /// Reads a whole sentence as a phrase: nil unless every word of it fits.
    typealias Phrase = @Sendable (_ sentence: [Token]) -> Parse?

    static let phrases: [Phrase] = [wind, barometer, course, boatSpeed, reefs, engine, seaState]

    /// "wind [speed] <N> knots [from <direction>]", "wind force <N> [from <direction>]",
    /// "wind from <direction>".
    static func wind(_ sentence: [Token]) -> Parse? {
        guard word(sentence, 0) == "wind" else { return nil }
        var next = 1
        var readings: [Reading] = []
        var speed: Said.Speed?
        if word(sentence, next) == "speed" { next += 1 }
        if let knots = number(sentence, next), let unit = word(sentence, next + 1),
            VoyageLogUnits.knotWords.contains(unit)
        {
            let value = SpeedUnit.knots.toSI(knots)
            readings.append(
                Reading(field: .windSpeed, value: value <= VoyageLogUnits.windSpeedLimit ? .number(value) : nil))
            speed = .knots(knots)
            next += 2
        } else if word(sentence, next) == "force", let force = number(sentence, next + 1) {
            let valid = force == force.rounded() && (0...12).contains(force)
            readings.append(Reading(field: .windSpeed, value: valid ? .beaufort(Int(force)) : nil))
            speed = .force(force)
            next += 2
        } else if next != 1 {
            return nil
        }
        var from: Said.Direction?
        if word(sentence, next) == "from" {
            guard let (bearing, said) = direction(Array(sentence[(next + 1)...])) else { return nil }
            readings.append(Reading(field: .windDirection, value: bearing.map(Value.number)))
            from = said
            next = sentence.count
        }
        guard !readings.isEmpty, next == sentence.count else { return nil }
        return Parse(readings: readings, said: .wind(speed: speed, from: from))
    }

    /// The whole of `words` as a direction: a compass point, or "<N> [degrees] true", with
    /// an optional "the". Nil when they aren't one; a nil bearing for a magnetic one.
    static func direction(_ words: [Token]) -> (bearing: Double?, said: Said.Direction)? {
        var next = 0
        if word(words, next) == "the" { next += 1 }
        if let bearing = number(words, next) {
            next += 1
            if let unit = word(words, next), VoyageLogUnits.degreeWords.contains(unit) { next += 1 }
            guard let reference = word(words, next), next + 1 == words.count else { return nil }
            if reference == "true" {
                let value = (0...360).contains(bearing) ? bearing.truncatingRemainder(dividingBy: 360) : nil
                return (value, .degrees(bearing, magnetic: false))
            }
            return VoyageLogUnits.magneticWords.contains(reference) ? (nil, .degrees(bearing, magnetic: true)) : nil
        }
        let names = words[next...].compactMap(\.word)
        guard names.count == words.count - next, !names.isEmpty,
            let (bearing, length) = VoyageLogUnits.compassPoint(names, at: 0), length == names.count
        else { return nil }
        return (bearing, .compass(bearing))
    }

    /// "barometer <N> [hPa | millibars | inches [of mercury]]", "pressure <N> (hPa |
    /// millibars | inches [of mercury])". Any other word after the number, an unknown
    /// unit included, means no phrase.
    static func barometer(_ sentence: [Token]) -> Parse? {
        guard let keyword = word(sentence, 0), ["barometer", "baro", "pressure"].contains(keyword),
            let reading = number(sentence, 1)
        else { return nil }
        let pascals: Double
        let inches: Bool
        let unit = Array(sentence[2...])
        if unit.isEmpty {
            guard keyword != "pressure", (900...1100).contains(reading) else { return nil }
            pascals = reading * 100
            inches = false
        } else if unit.count == 1, let name = unit[0].word, VoyageLogUnits.hectopascalWords.contains(name) {
            pascals = reading * 100
            inches = false
        } else if let name = unit[0].word, VoyageLogUnits.inchWords.contains(name),
            unit.count == 1 || unit.dropFirst().map(\.word) == ["of", "mercury"]
        {
            pascals = reading * VoyageLogUnits.pascalsPerInchOfMercury
            inches = true
        } else {
            return nil
        }
        let valid = VoyageLogUnits.barometerRange.contains(pascals)
        return Parse(
            readings: [Reading(field: .barometer, value: valid ? .number(pascals) : nil)],
            said: .barometer(reading, inches: inches))
    }

    /// "course <N> [degrees] true", "heading <N> [degrees] true"; magnetic is said but
    /// not read.
    static func course(_ sentence: [Token]) -> Parse? {
        guard let keyword = word(sentence, 0), keyword == "course" || keyword == "heading",
            number(sentence, 1) != nil, let (bearing, said) = direction(Array(sentence[1...]))
        else { return nil }
        return Parse(readings: [Reading(field: .course, value: bearing.map(Value.number))], said: .course(said))
    }

    /// "[boat] speed <N> knots".
    static func boatSpeed(_ sentence: [Token]) -> Parse? {
        let start = word(sentence, 0) == "boat" ? 1 : 0
        guard word(sentence, start) == "speed", let knots = number(sentence, start + 1),
            let unit = word(sentence, start + 2), VoyageLogUnits.knotWords.contains(unit), sentence.count == start + 3
        else { return nil }
        let speed = SpeedUnit.knots.toSI(knots)
        return Parse(
            readings: [Reading(field: .speed, value: speed <= VoyageLogUnits.boatSpeedLimit ? .number(speed) : nil)],
            said: .boatSpeed(knots))
    }

    /// "<N> reefs", "reef <N>".
    static func reefs(_ sentence: [Token]) -> Parse? {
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
        return Parse(readings: [Reading(field: .reefs, value: valid ? .number(count) : nil)], said: .reefs(count))
    }

    /// "engine on | off | running | stopped", or "motor …".
    static func engine(_ sentence: [Token]) -> Parse? {
        guard sentence.count == 2, let keyword = word(sentence, 0), keyword == "engine" || keyword == "motor" else {
            return nil
        }
        let on: Bool
        switch word(sentence, 1) {
        case "on", "running": on = true
        case "off", "stopped": on = false
        default: return nil
        }
        return Parse(readings: [Reading(field: .engine, value: .on(on))], said: .engine(on: on))
    }

    /// "sea [state] <Douglas name>", "<Douglas name> sea".
    static func seaState(_ sentence: [Token]) -> Parse? {
        if let keyword = word(sentence, 0), keyword == "sea" || keyword == "seas" {
            let start = word(sentence, 1) == "state" ? 2 : 1
            guard let (state, length) = douglas(sentence, start), start + length == sentence.count else { return nil }
            return Parse(readings: [Reading(field: .seaState, value: .sea(state))], said: .sea(state))
        }
        guard let (state, length) = douglas(sentence, 0), let keyword = word(sentence, length),
            keyword == "sea" || keyword == "seas", sentence.count == length + 1
        else { return nil }
        return Parse(readings: [Reading(field: .seaState, value: .sea(state))], said: .sea(state))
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
        for (word, fields) in VoyageLogUnits.unitMentions { words[word, default: []].formUnion(fields) }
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
