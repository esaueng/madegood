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

        func said(_ span: String?) -> String? {
            guard let span = span?.trimmingCharacters(in: .whitespacesAndNewlines), !span.isEmpty else { return nil }
            let words = normalized(span)
            guard !words.isEmpty, " \(spoken) ".contains(" \(words) ") else { return nil }
            return span
        }

        func read<Value>(_ field: VoyageLogField, _ span: String?, _ parse: (String) -> Value?, _ set: (Value) -> Void)
        {
            guard let span = said(span) else { return }
            if let value = parse(span) {
                set(value)
                unconfirmed.insert(field)
            } else if !unread.contains(span) {
                unread.append(span)
            }
        }

        read(.windSpeed, spans.windSpeed, VoyageLogUnits.windSpeed) {
            fields.windSpeed = $0.speed
            fields.windBeaufort = $0.beaufort
        }
        read(.windDirection, spans.windDirection, VoyageLogUnits.direction) { fields.windDirection = $0 }
        read(.barometer, spans.barometer, VoyageLogUnits.barometer) { fields.barometer = $0 }
        read(.course, spans.course, VoyageLogUnits.direction) { fields.course = $0 }
        read(.speed, spans.speed, VoyageLogUnits.speed) { fields.speed = $0 }
        read(.engine, spans.engine, VoyageLogUnits.engine) { fields.engineOn = $0 }
        read(.seaState, spans.seaState, VoyageLogUnits.seaState) { fields.seaState = $0 }
        if let sails = said(spans.sails) {
            fields.sails = sails
            unconfirmed.insert(.sails)
        }
        // The reef count comes from its own words, or from the sail plan's.
        if let reefs = said(spans.reefs) {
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
    static func normalized(_ text: String) -> String {
        let pieces = text.lowercased().split { !($0.isLetter || $0.isNumber || $0 == ".") }
        return pieces.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ".")) }
            .filter { !$0.isEmpty }.joined(separator: " ")
    }
}
