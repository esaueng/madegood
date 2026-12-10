import Foundation

/// What a language model found in a spoken log entry: for each field, the words of the
/// transcript that give it, unconverted ("15 knots", "southwest"). The model only points
/// at words. `VoyageLogExtraction` reads the values and units from those words itself,
/// so a model cannot invent a number or pick a unit.
public struct VoyageLogSpans: Equatable, Sendable {
    public var windSpeed: String?
    public var windDirection: String?
    public var barometer: String?
    public var sails: String?
    public var reefs: String?
    public var engine: String?
    public var course: String?
    public var speed: String?
    public var seaState: String?

    public init(
        windSpeed: String? = nil, windDirection: String? = nil, barometer: String? = nil, sails: String? = nil,
        reefs: String? = nil, engine: String? = nil, course: String? = nil, speed: String? = nil,
        seaState: String? = nil
    ) {
        self.windSpeed = windSpeed
        self.windDirection = windDirection
        self.barometer = barometer
        self.sails = sails
        self.reefs = reefs
        self.engine = engine
        self.course = course
        self.speed = speed
        self.seaState = seaState
    }
}

/// Turns a transcript and the spans a model found in it into log entry fields for review.
///
/// Three rules keep a reading from ever being more exact than what was said:
///
/// - **Nothing spoken is lost.** The entry's note starts as the whole transcript, word for
///   word, whatever the fields read, and the transcript is saved with the entry too.
/// - **A hedge reaches the whole sentence.** A number, said or implied ("southwest", "full
///   main", "a reef"), fills its field only if nothing in the sentence it was said in
///   makes it a range, an alternative, an estimate, a bound or a guess: "5-10 knots",
///   "15 or 20", "about", "~", "15 kts+", "at least", "gusting", "maybe". Sentences end at
///   . ; ! ? and line breaks, not commas, so "Maybe a bit more, 15 knots" leaves the wind
///   empty and "Wind 15 knots; maybe we'll tack later" reads it. Rejecting too much in a
///   sentence is the safe failure: an empty field to type into.
/// - **A span is read where it was said.** It must occur exactly once in the transcript;
///   a span said twice, or not at all, leaves its field empty.
public enum VoyageLogExtraction {
    /// Fields for review, each filled from a span marked unconfirmed, and the transcript as
    /// the note.
    public static func draft(
        transcript: String, spans: VoyageLogSpans, time: TimeInterval, position: VoyagePosition? = nil
    ) -> VoyageLogEntry {
        let said = Transcript(transcript)
        var fields = VoyageLogFields()
        var unconfirmed = Set<VoyageLogField>()

        /// Reads a field from its span, if the span is said exactly once, its sentence
        /// doesn't qualify its number (for a field that is a number), and its words give a
        /// clear value.
        func read<Value>(
            _ field: VoyageLogField, _ span: String?, isNumber: (String) -> Bool = { _ in true },
            _ parse: (String) -> Value?, _ set: (Value) -> Void
        ) {
            guard let span = span?.trimmingCharacters(in: .whitespacesAndNewlines), !span.isEmpty,
                let place = said.place(of: span)
            else { return }
            if isNumber(span), said.isQualified(place) { return }
            guard let value = parse(span) else { return }
            set(value)
            unconfirmed.insert(field)
        }

        let notNumber: (String) -> Bool = { _ in false }
        read(.windSpeed, spans.windSpeed, VoyageLogUnits.windSpeed) {
            fields.windSpeed = $0.speed
            fields.windBeaufort = $0.beaufort
        }
        read(.windDirection, spans.windDirection, VoyageLogUnits.direction) { fields.windDirection = $0 }
        read(.barometer, spans.barometer, VoyageLogUnits.barometer) { fields.barometer = $0 }
        read(.course, spans.course, VoyageLogUnits.direction) { fields.course = $0 }
        read(.speed, spans.speed, VoyageLogUnits.speed) { fields.speed = $0 }
        read(.engine, spans.engine, isNumber: notNumber, VoyageLogUnits.engine) { fields.engineOn = $0 }
        read(.seaState, spans.seaState, isNumber: notNumber, VoyageLogUnits.seaState) { fields.seaState = $0 }
        // A sail plan is text, but it can give a reef count, said or implied ("two reefs",
        // "a reef", "full main"): then it is guarded like any number.
        read(.sails, spans.sails, isNumber: VoyageLogUnits.mentionsReefCount, { $0 }) { fields.sails = $0 }
        // The reef count comes from its own words, or from the sail plan's.
        if let reefs = spans.reefs, said.isSaid(reefs) {
            read(.reefs, reefs, VoyageLogUnits.reefs) { fields.reefs = $0 }
        } else if let sails = fields.sails, let reefs = VoyageLogUnits.reefs(sails) {
            fields.reefs = reefs
            unconfirmed.insert(.reefs)
        }

        return VoyageLogEntry(
            time: time, position: position, text: transcript.trimmingCharacters(in: .whitespacesAndNewlines),
            transcript: transcript, fields: fields, unconfirmed: unconfirmed)
    }

    /// A spoken entry with no readings (no model, or listening ended early): the transcript
    /// is the note and is saved with the entry.
    public static func transcriptOnly(
        _ transcript: String, time: TimeInterval, position: VoyagePosition? = nil
    ) -> VoyageLogEntry {
        VoyageLogEntry(
            time: time, position: position, text: transcript.trimmingCharacters(in: .whitespacesAndNewlines),
            transcript: transcript)
    }

    // MARK: Sentences

    /// A transcript as words, in sentences.
    struct Transcript {
        let words: [String]
        /// The word ranges of the sentences, in order.
        let sentences: [Range<Int>]

        init(_ text: String) {
            var words: [String] = []
            var sentences: [Range<Int>] = []
            for range in VoyageLogExtraction.sentenceRanges(text) {
                let sentence = VoyageLogExtraction.words(String(text[range]))
                sentences.append(words.count..<(words.count + sentence.count))
                words += sentence
            }
            self.words = words
            self.sentences = sentences
        }

        /// Where `needle` is said, as whole words.
        func occurrences(of needle: [String]) -> [Range<Int>] {
            guard !needle.isEmpty, needle.count <= words.count else { return [] }
            return (0...(words.count - needle.count)).filter { Array(words[$0..<($0 + needle.count)]) == needle }
                .map { $0..<($0 + needle.count) }
        }

        func isSaid(_ span: String) -> Bool {
            !occurrences(of: VoyageLogExtraction.words(span)).isEmpty
        }

        /// Where the span was said, if it was said exactly once.
        func place(of span: String) -> Range<Int>? {
            let found = occurrences(of: VoyageLogExtraction.words(span))
            return found.count == 1 ? found[0] : nil
        }

        /// The sentence a span was said in (the sentences, if it runs across more than one).
        func sentence(around place: Range<Int>) -> Range<Int> {
            let touched = sentences.filter {
                $0.overlaps(place) || ($0.isEmpty && place.contains($0.lowerBound))
            }
            guard let first = touched.first, let last = touched.last else { return place }
            return first.lowerBound..<last.upperBound
        }

        /// Whether anything in the sentence the span was said in makes its number not the
        /// reading itself: a range, an alternative, an estimate, a bound, a guess, a sign or
        /// a fraction.
        func isQualified(_ place: Range<Int>) -> Bool {
            let sentence = sentence(around: place)
            let said = words[sentence]
            if said.contains(where: VoyageLogExtraction.markers.contains) { return true }
            if said.contains(where: { markWords.contains($0) && !joiningMarks.contains($0) }) { return true }
            // "5-10", "1/2", "15-ish", "15ish"
            if sentence.contains(where: { index in
                VoyageLogUnits.isNumberWord(words[index])
                    && (words[index].hasSuffix("ish")
                        || VoyageLogExtraction.isJoined(index, in: words, within: sentence))
            }) {
                return true
            }
            // A dash or slash just outside the span joins it to what was cut off: "full main"
            // from "one reef/full main", "southwest" from "south-southwest".
            if place.lowerBound > sentence.lowerBound, joiningMarks.contains(words[place.lowerBound - 1]) {
                return true
            }
            if place.upperBound < sentence.upperBound, joiningMarks.contains(words[place.upperBound]) { return true }
            // A leading decimal point just before the span: "point 5 knots" from ".5 knots".
            return place.lowerBound > sentence.lowerBound && words[place.lowerBound - 1] == "point"
        }
    }

    /// The ranges of a transcript's sentences, without their ends: . ; ! ? and line
    /// breaks, but not a point inside a number ("29.92") or before one (".5").
    static func sentenceRanges(_ text: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        var start = text.startIndex
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            let next = text.index(after: index)
            let following = next < text.endIndex ? text[next] : nil
            let numberPoint = character == "." && following?.isNumber == true
            if [".", ";", "!", "?", "\n"].contains(character), !numberPoint {
                ranges.append(start..<index)
                start = next
            }
            index = next
        }
        ranges.append(start..<text.endIndex)
        return ranges
    }

    /// Whether a dash or slash joins the number at `index` to another number or to "ish"
    /// in the same sentence: "5-10", "1/2", "15-ish". Not "F-5" or "a 15-knot breeze".
    static func isJoined(_ index: Int, in words: [String], within sentence: Range<Int>) -> Bool {
        if index - 2 >= sentence.lowerBound, joiningMarks.contains(words[index - 1]),
            VoyageLogUnits.isNumberWord(words[index - 2])
        {
            return true
        }
        if index + 2 < sentence.upperBound, joiningMarks.contains(words[index + 1]) {
            let after = words[index + 2]
            return VoyageLogUnits.isNumberWord(after) || after == "ish"
        }
        return false
    }

    // MARK: Words

    /// Marks that join or bound numbers: "5-10", "5–10", "1/2", "~15", "<20".
    static let markWords: Set<String> = [
        "-", "\u{2212}", "\u{2013}", "\u{2014}", "/", "~", "\u{2248}", "<", ">", "\u{00B1}", "+",
    ]

    /// Marks that join two numbers into a range or a fraction, but also join words
    /// ("north-northeast", "F-5"), so they count only between numbers.
    static let joiningMarks: Set<String> = ["-", "\u{2212}", "\u{2013}", "\u{2014}", "/"]

    /// Words that, anywhere in a sentence, make its numbers a range, an alternative, an
    /// estimate, a bound, a guess, a gust, a sign or a fraction.
    static let markers: Set<String> = [
        // Ranges and alternatives
        "to", "through", "or", "between",
        // Bounds
        "than", "least", "most", "over", "under", "above", "below", "max", "maximum", "min", "minimum", "higher",
        "lower", "more", "less", "fewer", "exceeding",
        // Estimates and guesses
        "about", "around", "approximately", "approx", "roughly", "nearly", "almost", "circa", "ish", "so", "maybe",
        "perhaps", "possibly", "probably",
        // Gusts and peaks
        "gusting", "gusts", "gust", "gusty", "peak", "peaks", "peaking",
        // Signs and fractions
        "minus", "negative", "plus", "half", "halves", "quarter", "quarters",
    ]

    /// Lowercased words, numbers and the marks that join numbers ("-", "/"), for matching.
    /// A sign or a leading decimal point is spelled out ("minus", "point") so a span can't
    /// match a number without it.
    static func words(_ text: String) -> [String] {
        var words: [String] = []
        var current = ""
        let characters = Array(VoyageLogUnits.markingSigns(text.lowercased()))
        func flush() {
            let word = current.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            if !word.isEmpty { words.append(word) }
            current = ""
        }
        for character in characters {
            if character.isLetter || character.isNumber || character == "." {
                current.append(character)
            } else {
                flush()
                if markWords.contains(String(character)) { words.append(String(character)) }
            }
        }
        flush()
        return words
    }
}
