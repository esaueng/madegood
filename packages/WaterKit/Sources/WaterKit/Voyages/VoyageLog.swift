import Foundation

/// One entry in a voyage's log (docs/formats.md, "Voyage library"). Time is Unix seconds
/// and every measurement is SI: m/s, pascals, degrees true.
public struct VoyageLogEntry: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public var time: TimeInterval
    /// The last saved position of the active leg when the entry was made, if any.
    public var position: VoyagePosition?
    /// The free-text note.
    public var text: String
    /// The raw on-device transcript of a spoken entry, never edited. Nil for typed entries.
    public var transcript: String?
    public var fields: VoyageLogFields
    /// Fields read from a spoken entry that the user has not confirmed yet.
    public var unconfirmed: Set<VoyageLogField>
    /// What a one-tap or automatic entry records (index version 3). Nil for typed and
    /// spoken entries.
    public var kind: VoyageLogKind?

    public init(
        id: UUID = UUID(), time: TimeInterval, position: VoyagePosition? = nil, text: String = "",
        transcript: String? = nil, fields: VoyageLogFields = VoyageLogFields(),
        unconfirmed: Set<VoyageLogField> = [], kind: VoyageLogKind? = nil
    ) {
        self.id = id
        self.time = time
        self.position = position
        self.text = text
        self.transcript = transcript
        self.fields = fields
        self.unconfirmed = unconfirmed
        self.kind = kind
    }

    private enum CodingKeys: String, CodingKey {
        case id, time, position, text, transcript, fields, unconfirmed, kind
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        time = try container.decode(TimeInterval.self, forKey: .time)
        position = try container.decodeIfPresent(VoyagePosition.self, forKey: .position)
        text = try container.decodeIfPresent(String.self, forKey: .text) ?? ""
        transcript = try container.decodeIfPresent(String.self, forKey: .transcript)
        fields = try container.decodeIfPresent(VoyageLogFields.self, forKey: .fields) ?? VoyageLogFields()
        unconfirmed = Set(try container.decodeIfPresent([VoyageLogField].self, forKey: .unconfirmed) ?? [])
        kind = try container.decodeIfPresent(VoyageLogKind.self, forKey: .kind)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(time, forKey: .time)
        try container.encodeIfPresent(position, forKey: .position)
        try container.encode(text, forKey: .text)
        try container.encodeIfPresent(transcript, forKey: .transcript)
        try container.encode(fields, forKey: .fields)
        // Sorted, so the same entry always encodes to the same bytes.
        if !unconfirmed.isEmpty {
            try container.encode(unconfirmed.sorted { $0.rawValue < $1.rawValue }, forKey: .unconfirmed)
        }
        try container.encodeIfPresent(kind, forKey: .kind)
    }

    /// Whether the entry holds anything worth saving. A one-tap or automatic entry always
    /// does: its kind is the event.
    public var isEmpty: Bool {
        kind == nil
            && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (transcript ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && fields == VoyageLogFields()
    }
}

/// What a one-tap or automatic log entry records.
public enum VoyageLogKind: String, Codable, CaseIterable, Hashable, Sendable {
    case engineOn, engineOff
    /// A reef taken in, or shaken out.
    case reef, shakeOutReef
    case sailChange
    case waypointPassed
    case watchChange
    /// The automatic hourly entry while a leg records.
    case hourly

    public var title: String {
        switch self {
        case .engineOn: "Engine on"
        case .engineOff: "Engine off"
        case .reef: "Reefed"
        case .shakeOutReef: "Shook out a reef"
        case .sailChange: "Sail change"
        case .waypointPassed: "Waypoint passed"
        case .watchChange: "Watch change"
        case .hourly: "Hourly"
        }
    }
}

/// The structured, optional part of a log entry. Every value is SI.
public struct VoyageLogFields: Codable, Equatable, Hashable, Sendable {
    /// True wind speed in m/s. With `windBeaufort`, the approximate midpoint of that force.
    public var windSpeed: Double?
    /// The Beaufort force the wind speed was given as. `windSpeed` is then converted and approximate.
    public var windBeaufort: Int?
    /// Where the wind blows from, in degrees true, 0..<360.
    public var windDirection: Double?
    /// Barometric pressure in pascals (1 hPa = 100 Pa).
    public var barometer: Double?
    /// Sails set, as words: "main and jib", "storm jib".
    public var sails: String?
    /// Reefs in the main: 0 is a full main.
    public var reefs: Int?
    /// Whether the engine is running.
    public var engineOn: Bool?
    /// Course in degrees true, 0..<360.
    public var course: Double?
    /// Boat speed in m/s.
    public var speed: Double?
    public var seaState: VoyageSeaState?

    public init(
        windSpeed: Double? = nil, windBeaufort: Int? = nil, windDirection: Double? = nil, barometer: Double? = nil,
        sails: String? = nil, reefs: Int? = nil, engineOn: Bool? = nil, course: Double? = nil, speed: Double? = nil,
        seaState: VoyageSeaState? = nil
    ) {
        self.windSpeed = windSpeed
        self.windBeaufort = windBeaufort
        self.windDirection = windDirection
        self.barometer = barometer
        self.sails = sails
        self.reefs = reefs
        self.engineOn = engineOn
        self.course = course
        self.speed = speed
        self.seaState = seaState
    }

    /// Whether the field holds a value.
    public func has(_ field: VoyageLogField) -> Bool {
        switch field {
        case .windSpeed: windSpeed != nil
        case .windDirection: windDirection != nil
        case .barometer: barometer != nil
        case .sails: sails != nil
        case .reefs: reefs != nil
        case .engine: engineOn != nil
        case .course: course != nil
        case .speed: speed != nil
        case .seaState: seaState != nil
        case .note: false
        }
    }

    /// Clears one field.
    public mutating func clear(_ field: VoyageLogField) {
        switch field {
        case .windSpeed:
            windSpeed = nil
            windBeaufort = nil
        case .windDirection: windDirection = nil
        case .barometer: barometer = nil
        case .sails: sails = nil
        case .reefs: reefs = nil
        case .engine: engineOn = nil
        case .course: course = nil
        case .speed: speed = nil
        case .seaState: seaState = nil
        case .note: break
        }
    }
}

/// A field of a log entry, for marking which ones were read from a spoken entry.
public enum VoyageLogField: String, Codable, CaseIterable, Hashable, Sendable {
    case windSpeed, windDirection, barometer, sails, reefs, engine, course, speed, seaState
    /// The free-text note. Nothing marks it now (a spoken entry's note is its transcript);
    /// readers still accept the mark.
    case note
}

/// Sea state on the Douglas scale, with its two calm codes (0 and 1) merged.
public enum VoyageSeaState: String, Codable, CaseIterable, Hashable, Sendable {
    case calm, smooth, slight, moderate, rough, veryRough, high, veryHigh, phenomenal

    /// The Douglas code: 1 for calm (0 glassy or 1 rippled), up to 9.
    public var douglas: Int {
        switch self {
        case .calm: 1
        case .smooth: 2
        case .slight: 3
        case .moderate: 4
        case .rough: 5
        case .veryRough: 6
        case .high: 7
        case .veryHigh: 8
        case .phenomenal: 9
        }
    }

    public var name: String {
        switch self {
        case .calm: "Calm"
        case .smooth: "Smooth"
        case .slight: "Slight"
        case .moderate: "Moderate"
        case .rough: "Rough"
        case .veryRough: "Very rough"
        case .high: "High"
        case .veryHigh: "Very high"
        case .phenomenal: "Phenomenal"
        }
    }
}
