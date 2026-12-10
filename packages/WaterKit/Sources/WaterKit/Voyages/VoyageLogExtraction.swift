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
    /// Anything else worth keeping, in the model's words.
    public var note: String?

    public init(
        windSpeed: String? = nil, windDirection: String? = nil, barometer: String? = nil, sails: String? = nil,
        reefs: String? = nil, engine: String? = nil, course: String? = nil, speed: String? = nil,
        seaState: String? = nil, note: String? = nil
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
        self.note = note
    }
}

/// Turns a transcript and the spans a model found in it into log entry fields for review.
public enum VoyageLogExtraction {
    /// Fields for review. Every field filled from a span is unconfirmed. A span that is
    /// not in the transcript is dropped. A span whose value or unit is ambiguous leaves
    /// its field empty and is added to the note, word for word. A number span the model
    /// clipped out of a range, a fraction, a bound or an approximation ("10 knots" from
    /// "5-10 knots", "2 knots" from "1/2 knots", "20 knots" from "20 knots maximum") is
    /// not read either: the clause it was said in goes to the note.
    public static func draft(
        transcript: String, spans: VoyageLogSpans, time: TimeInterval, position: VoyagePosition? = nil
    ) -> VoyageLogEntry {
        var fields = VoyageLogFields()
        var unconfirmed = Set<VoyageLogField>()
        var unread: [String] = []
        let spoken = words(transcript)

        /// The span when the transcript says it, as whole words, and whether its number is
        /// qualified (`isQualified`) anywhere it is said.
        func said(_ span: String?, numbers: Numbers) -> (span: String, words: [String], qualified: Bool)? {
            guard let span = span?.trimmingCharacters(in: .whitespacesAndNewlines), !span.isEmpty else { return nil }
            let needle = words(span)
            guard !needle.isEmpty, needle.count <= spoken.count else { return nil }
            var found = false
            var qualified = false
            for start in 0...(spoken.count - needle.count) where Array(spoken[start..<(start + needle.count)]) == needle
            {
                found = true
                if numbers != .none, isQualified(start..<(start + needle.count), in: spoken, numbers: numbers) {
                    qualified = true
                }
            }
            return found ? (span, needle, qualified) : nil
        }

        /// Reads a field. Every number goes through the same guard: a span whose number is
        /// part of a range, a fraction, a bound or an estimate, inside it or next to it, is
        /// not read, and neither is one whose words don't give a clear value. Its field stays
        /// empty and the words go to the note (for a qualified number, the whole clause it was
        /// said in).
        func read<Value>(
            _ field: VoyageLogField, _ span: String?, numbers: Numbers = .value, _ parse: (String) -> Value?,
            _ set: (Value) -> Void
        ) {
            guard let (span, needle, clipped) = said(span, numbers: numbers) else { return }
            if !clipped, let value = parse(span) {
                set(value)
                unconfirmed.insert(field)
                return
            }
            let words = clipped ? qualifyingClause(in: transcript, containing: needle) ?? span : span
            if !unread.contains(words) { unread.append(words) }
        }

        read(.windSpeed, spans.windSpeed, VoyageLogUnits.windSpeed) {
            fields.windSpeed = $0.speed
            fields.windBeaufort = $0.beaufort
        }
        read(.windDirection, spans.windDirection, VoyageLogUnits.direction) { fields.windDirection = $0 }
        read(.barometer, spans.barometer, VoyageLogUnits.barometer) { fields.barometer = $0 }
        read(.course, spans.course, VoyageLogUnits.direction) { fields.course = $0 }
        read(.speed, spans.speed, VoyageLogUnits.speed) { fields.speed = $0 }
        read(.engine, spans.engine, numbers: .none, VoyageLogUnits.engine) { fields.engineOn = $0 }
        read(.seaState, spans.seaState, numbers: .none, VoyageLogUnits.seaState) { fields.seaState = $0 }
        // A sail plan is text, but the reef count can come from it, said or implied ("full
        // main" is 0, "no reef" is 0). A sail plan that gives one goes through the same guard
        // as any number, so "three reefs in the main" from "two to three reefs in the main",
        // or "full main" from "full main or first reef", fills neither.
        let sailsMentionReefs = spans.sails.map(VoyageLogUnits.mentionsReefCount) ?? false
        read(.sails, spans.sails, numbers: sailsMentionReefs ? .value : .ifAny, { $0 }) { fields.sails = $0 }
        // The reef count comes from its own words, or from the sail plan's.
        if said(spans.reefs, numbers: .none) != nil {
            read(.reefs, spans.reefs, VoyageLogUnits.reefs) { fields.reefs = $0 }
        } else if let sails = fields.sails, let reefs = VoyageLogUnits.reefs(sails) {
            fields.reefs = reefs
            unconfirmed.insert(.reefs)
        }

        var note = spans.note?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        for unreadWords in unread where !contains(words(note), words(unreadWords)) {
            note = note.isEmpty ? unreadWords : "\(note); \(unreadWords)"
        }
        if !note.isEmpty { unconfirmed.insert(.note) }
        return VoyageLogEntry(
            time: time, position: position, text: note, transcript: transcript, fields: fields,
            unconfirmed: unconfirmed)
    }

    /// A spoken entry saved without a model: the transcript and nothing else.
    public static func transcriptOnly(
        _ transcript: String, time: TimeInterval, position: VoyagePosition? = nil
    ) -> VoyageLogEntry {
        VoyageLogEntry(time: time, position: position, transcript: transcript)
    }

    // MARK: Numbers

    /// Which spans of a field go through the number guard.
    enum Numbers {
        /// The field is not a number (engine, sea state).
        case none
        /// The field's value is a number, said or implied (speeds, directions, the
        /// barometer, reefs, a sail plan that gives a reef count).
        case value
        /// Text that may carry a number: guarded when it has a number word.
        case ifAny
    }

    /// Whether the number of a span said at `range` of `spoken`, said or implied ("full
    /// main"), is part of a range, an alternative, a fraction, a bound or an estimate, so it
    /// is not the reading itself. It looks at the words and marks on both sides of the span
    /// ("10 knots" from "5-10 knots", "20 knots" from "20 knots maximum", "full main" from
    /// "full main or first reef") and anywhere inside it ("~15 knots", "15 kts+", "20 knots
    /// or higher", "about 15 knots"). Every number a field reads goes through this.
    static func isQualified(_ range: Range<Int>, in spoken: [String], numbers: Numbers = .value) -> Bool {
        let inside = spoken[range]
        let numberIndices = range.filter { VoyageLogUnits.isNumberWord(spoken[$0]) }
        if numbers == .none || (numbers == .ifAny && numberIndices.isEmpty) { return false }
        if qualifies(before: spoken[..<range.lowerBound], after: spoken[range.upperBound...]) { return true }
        if inside.contains(where: qualifiersInside.contains) { return true }
        // A mark that bounds or estimates anywhere in the span: "15 kts+", "~ 15 knots".
        if inside.contains(where: { markWords.contains($0) && !joiningMarks.contains($0) }) { return true }
        // "twenty five" is one number, and "1,013" is said as "1" and "013".
        return numberIndices.contains { index in
            spoken[index].hasSuffix("ish") || isMarked(index, in: spoken)
        }
    }

    /// Whether a mark next to the number at `index` changes it: "~15", "≈15", "<20", "20+",
    /// "±2", or a dash or slash joining it to another number ("5-10", "1/2") or to "ish"
    /// ("15-ish"). A dash between a word and a number ("F-5") or before a word ("a
    /// 15-knot breeze") is not one.
    static func isMarked(_ index: Int, in spoken: [String]) -> Bool {
        if index > 0 {
            let previous = spoken[index - 1]
            if joiningMarks.contains(previous) {
                if index > 1, VoyageLogUnits.isNumberWord(spoken[index - 2]) { return true }
            } else if markWords.contains(previous) {
                return true
            }
        }
        if index + 1 < spoken.count {
            let next = spoken[index + 1]
            if joiningMarks.contains(next) {
                let after = index + 2 < spoken.count ? spoken[index + 2] : ""
                if VoyageLogUnits.isNumberWord(after) || after == "ish" { return true }
            } else if markWords.contains(next) {
                return true
            }
        }
        return false
    }

    // MARK: Words

    /// Marks that join or bound numbers: "5-10", "5–10", "1/2", "~15", "<20".
    static let markWords: Set<String> = [
        "-", "\u{2212}", "\u{2013}", "\u{2014}", "/", "~", "\u{2248}", "<", ">", "\u{00B1}", "+",
    ]

    /// Marks that join two numbers into a range or a fraction, but also join words
    /// ("north-northeast", "F-5").
    static let joiningMarks: Set<String> = ["-", "\u{2212}", "\u{2013}", "\u{2014}", "/"]

    /// Words inside a number span that make its number part of a range, a bound or an
    /// estimate: "about 15 knots", "20 knots or higher", "at least 1012", "up to 20 knots".
    /// "point" is left out ("seven point five"): a leading decimal point is caught by the
    /// unit parser.
    static let qualifiersInside: Set<String> = qualifiersBefore.union(qualifiersAfter).union([
        "ish", "higher", "lower", "more", "less", "fewer", "between", "so",
    ]).subtracting(["point", "up"])

    /// Words just before a number that make it part of a range, a bound or an estimate.
    static let qualifiersBefore: Set<String> = [
        "to", "through", "or", "than", "least", "most", "up", "over", "under", "above", "below", "max", "maximum",
        "min", "minimum", "about", "around", "approximately", "approx", "roughly", "nearly", "almost", "circa",
        "gusting", "gusts", "gust", "gusty", "peak", "peaks", "peaking", "exceeding", "minus", "negative", "plus",
        "point", "half", "quarter", "maybe", "perhaps", "possibly", "probably",
    ]

    /// Words just after a number span that make it part of a range, a bound or an estimate.
    static let qualifiersAfter: Set<String> = [
        "to", "through", "or", "max", "maximum", "min", "minimum", "plus", "ish", "approx", "approximately",
        "roughly", "maybe", "perhaps", "possibly", "probably",
    ]

    /// Whether the words around a number span change it.
    static func qualifies(before: ArraySlice<String>, after: ArraySlice<String>) -> Bool {
        if let previous = before.last, markWords.contains(previous) || qualifiersBefore.contains(previous) {
            return true
        }
        // "between 10 and 15 knots", "gusts of 20 knots"
        if !before.suffix(3).filter(["between", "gust", "gusts", "gusting", "peak", "peaks"].contains).isEmpty {
            return true
        }
        if let next = after.first, markWords.contains(next) || qualifiersAfter.contains(next) { return true }
        // "20 knots at least", "15 knots at most"
        return Array(after.prefix(2)) == ["at", "least"] || Array(after.prefix(2)) == ["at", "most"]
    }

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

    private static func contains(_ haystack: [String], _ needle: [String]) -> Bool {
        guard !needle.isEmpty, needle.count <= haystack.count else { return needle.isEmpty }
        return (0...(haystack.count - needle.count)).contains { Array(haystack[$0..<($0 + needle.count)]) == needle }
    }

    /// The clause of the transcript (between commas, semicolons or sentence ends, not the
    /// comma or point inside a number) that contains `needle`, as said. When the words that
    /// qualify its number are in a neighboring clause ("full main, maybe one reef"), the
    /// neighbors come too, so the note keeps them.
    static func qualifyingClause(in transcript: String, containing needle: [String]) -> String? {
        let parts = clauseRanges(transcript)
        guard let index = parts.firstIndex(where: { contains(words(String(transcript[$0])), needle) }) else {
            return nil
        }
        let last = parts.count - 1
        func text(_ window: ClosedRange<Int>) -> String {
            String(transcript[parts[window.lowerBound].lowerBound..<parts[window.upperBound].upperBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let widest = max(index - 1, 0)...min(index + 1, last)
        for window in [index...index, index...min(index + 1, last), widest] {
            let spoken = words(text(window))
            let qualified = (0...max(spoken.count - needle.count, 0)).contains { start in
                start + needle.count <= spoken.count && Array(spoken[start..<(start + needle.count)]) == needle
                    && isQualified(start..<(start + needle.count), in: spoken)
            }
            if qualified { return text(window) }
        }
        return text(widest)
    }

    /// The ranges of the transcript's clauses, without their separators.
    private static func clauseRanges(_ transcript: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        var start = transcript.startIndex
        var index = transcript.startIndex
        while index < transcript.endIndex {
            let character = transcript[index]
            let next = transcript.index(after: index)
            let previous = index > transcript.startIndex ? transcript[transcript.index(before: index)] : nil
            let following = next < transcript.endIndex ? transcript[next] : nil
            let insideNumber =
                (character == "," || character == ".") && previous?.isNumber == true && following?.isNumber == true
            let leadingPoint = character == "." && following?.isNumber == true
            if [",", ";", ".", "!", "?", "\n"].contains(character), !insideNumber, !leadingPoint {
                ranges.append(start..<index)
                start = next
            }
            index = next
        }
        ranges.append(start..<transcript.endIndex)
        return ranges
    }
}
