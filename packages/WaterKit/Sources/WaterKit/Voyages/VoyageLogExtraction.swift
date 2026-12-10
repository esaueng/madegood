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
    /// its field empty and is added to the note, word for word.
    public static func draft(
        transcript: String, spans: VoyageLogSpans, time: TimeInterval, position: VoyagePosition? = nil
    ) -> VoyageLogEntry {
        var fields = VoyageLogFields()
        var unconfirmed = Set<VoyageLogField>()
        var unread: [String] = []
        let spoken = normalized(transcript)

        /// The span when the transcript says it, as whole words, with the word just before
        /// it wherever it is said.
        func said(_ span: String?) -> (span: String, before: [String])? {
            guard let span = span?.trimmingCharacters(in: .whitespacesAndNewlines), !span.isEmpty else { return nil }
            let words = normalized(span)
            guard !words.isEmpty else { return nil }
            let padded = " \(spoken) "
            let needle = " \(words) "
            var found = false
            var before = Set<String>()
            var start = padded.startIndex
            while let range = padded.range(of: needle, range: start..<padded.endIndex) {
                found = true
                if let word = padded[..<range.lowerBound].split(separator: " ").last { before.insert(String(word)) }
                start = padded.index(after: range.lowerBound)
            }
            return found ? (span, before.sorted()) : nil
        }

        /// Reads a field. For a number, a span that leaves out a word changing it ("minus",
        /// "gusting", "to" in a range) is not read: its field stays empty and the words,
        /// with that word, go to the note.
        func read<Value>(
            _ field: VoyageLogField, _ span: String?, number: Bool = true, bounds: Bool = false,
            _ parse: (String) -> Value?, _ set: (Value) -> Void
        ) {
            guard let (span, before) = said(span) else { return }
            let qualifier =
                number
                ? before.first { VoyageLogUnits.changesTheNumber(word: $0, bounds: bounds) || rangeWords.contains($0) }
                : nil
            if qualifier == nil, let value = parse(span) {
                set(value)
                unconfirmed.insert(field)
                return
            }
            let words = qualifier.map { "\($0) \(span)" } ?? span
            if !unread.contains(words) { unread.append(words) }
        }

        read(.windSpeed, spans.windSpeed, bounds: true, VoyageLogUnits.windSpeed) {
            fields.windSpeed = $0.speed
            fields.windBeaufort = $0.beaufort
        }
        read(.windDirection, spans.windDirection, VoyageLogUnits.direction) { fields.windDirection = $0 }
        read(.barometer, spans.barometer, VoyageLogUnits.barometer) { fields.barometer = $0 }
        read(.course, spans.course, VoyageLogUnits.direction) { fields.course = $0 }
        read(.speed, spans.speed, bounds: true, VoyageLogUnits.speed) { fields.speed = $0 }
        read(.engine, spans.engine, number: false, VoyageLogUnits.engine) { fields.engineOn = $0 }
        read(.seaState, spans.seaState, number: false, VoyageLogUnits.seaState) { fields.seaState = $0 }
        if let (sails, _) = said(spans.sails) {
            fields.sails = sails
            unconfirmed.insert(.sails)
        }
        // The reef count comes from its own words, or from the sail plan's.
        if let (reefs, _) = said(spans.reefs) {
            read(.reefs, reefs, VoyageLogUnits.reefs) { fields.reefs = $0 }
        } else if let sails = fields.sails, let reefs = VoyageLogUnits.reefs(sails) {
            fields.reefs = reefs
            unconfirmed.insert(.reefs)
        }

        var note = spans.note?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        for words in unread where !" \(normalized(note)) ".contains(" \(normalized(words)) ") {
            note = note.isEmpty ? words : "\(note); \(words)"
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

    /// Lowercased letters and digits separated by single spaces, for matching words.
    /// Words that put a number in a range when they come just before it.
    static let rangeWords: Set<String> = ["to", "through", "or"]

    /// Lowercased words, with a sign or leading decimal point spelled out ("minus",
    /// "point") so a span cannot match a number without it.
    static func normalized(_ text: String) -> String {
        let pieces = VoyageLogUnits.markingSigns(text.lowercased()).split { !($0.isLetter || $0.isNumber || $0 == ".") }
        return pieces.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ".")) }
            .filter { !$0.isEmpty }.joined(separator: " ")
    }
}
