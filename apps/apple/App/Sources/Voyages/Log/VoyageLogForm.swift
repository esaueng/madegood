#if MADEGOOD_VOYAGES
    import Foundation
    import WaterKit

    /// The editable text of a log entry. Values show in the units the user picks and are
    /// stored in SI. Changing a field confirms it. A field the user does not change keeps
    /// its stored value exactly: only changed fields are read back from their text.
    struct VoyageLogForm: Equatable {
        enum WindUnit: String, CaseIterable, Identifiable {
            case knots, metersPerSecond, kilometersPerHour, milesPerHour, beaufort

            var id: Self { self }

            init(_ unit: SpeedUnit) {
                switch unit {
                case .knots: self = .knots
                case .metresPerSecond: self = .metersPerSecond
                case .kilometresPerHour: self = .kilometersPerHour
                case .milesPerHour: self = .milesPerHour
                }
            }

            var speedUnit: SpeedUnit? {
                switch self {
                case .knots: .knots
                case .metersPerSecond: .metresPerSecond
                case .kilometersPerHour: .kilometresPerHour
                case .milesPerHour: .milesPerHour
                case .beaufort: nil
                }
            }

            var symbol: String { speedUnit?.symbol ?? "Bft" }
        }

        let id: UUID
        let position: VoyagePosition?
        let transcript: String?
        private let locale: Locale
        private(set) var unconfirmed: Set<VoyageLogField>
        /// The stored values, kept for the fields the user leaves alone.
        private let original: VoyageLogEntry
        private var edited = Set<VoyageLogField>()
        private var timeEdited = false

        var time: Date { didSet { timeEdited = true } }
        var text: String { didSet { edit(.note) } }
        var windSpeed: String { didSet { edit(.windSpeed) } }
        var windUnit: WindUnit { didSet { edit(.windSpeed) } }
        var windDirection: String { didSet { edit(.windDirection) } }
        var barometer: String { didSet { edit(.barometer) } }
        var sails: String { didSet { edit(.sails) } }
        var reefs: Int? { didSet { edit(.reefs) } }
        var engineOn: Bool? { didSet { edit(.engine) } }
        var course: String { didSet { edit(.course) } }
        var speed: String { didSet { edit(.speed) } }
        var speedUnit: SpeedUnit { didSet { edit(.speed) } }
        var seaState: VoyageSeaState? { didSet { edit(.seaState) } }

        init(_ entry: VoyageLogEntry, speedUnit: SpeedUnit, locale: Locale = .current) {
            let fields = entry.fields
            original = entry
            id = entry.id
            position = entry.position
            transcript = entry.transcript
            self.locale = locale
            unconfirmed = entry.unconfirmed
            time = Date(timeIntervalSince1970: entry.time)
            text = entry.text
            if let force = fields.windBeaufort {
                windUnit = .beaufort
                windSpeed = String(force)
            } else {
                windUnit = WindUnit(speedUnit)
                windSpeed = Self.format(fields.windSpeed.map(speedUnit.fromSI), digits: 1, locale: locale)
            }
            windDirection = Self.format(fields.windDirection, digits: 0, locale: locale)
            barometer = Self.format(fields.barometer.map { $0 / 100 }, digits: 1, locale: locale)
            sails = fields.sails ?? ""
            reefs = fields.reefs
            engineOn = fields.engineOn
            course = Self.format(fields.course, digits: 0, locale: locale)
            self.speedUnit = speedUnit
            speed = Self.format(fields.speed.map(speedUnit.fromSI), digits: 1, locale: locale)
            seaState = fields.seaState
        }

        private mutating func edit(_ field: VoyageLogField) {
            edited.insert(field)
            unconfirmed.remove(field)
        }

        mutating func confirm(_ field: VoyageLogField) {
            unconfirmed.remove(field)
        }

        mutating func confirmAll() {
            unconfirmed.removeAll()
        }

        func isUnconfirmed(_ field: VoyageLogField) -> Bool { unconfirmed.contains(field) }

        /// Clears a field the model filled wrongly.
        mutating func clear(_ field: VoyageLogField) {
            switch field {
            case .windSpeed: windSpeed = ""
            case .windDirection: windDirection = ""
            case .barometer: barometer = ""
            case .sails: sails = ""
            case .reefs: reefs = nil
            case .engine: engineOn = nil
            case .course: course = ""
            case .speed: speed = ""
            case .seaState: seaState = nil
            case .note: text = ""
            }
        }

        /// The entry to save, or the problem with what was typed. Every reading the model
        /// filled must be confirmed, edited or cleared first.
        func entry() -> Result<VoyageLogEntry, FormError> {
            var fields = original.fields
            if edited.contains(.windSpeed) {
                fields.windSpeed = nil
                fields.windBeaufort = nil
                switch number(windSpeed) {
                case .failure: return .failure(.windSpeed)
                case .success(nil): break
                case .success(let value?):
                    if let unit = windUnit.speedUnit {
                        let metersPerSecond = unit.toSI(value)
                        guard (0...80).contains(metersPerSecond) else { return .failure(.windSpeed) }
                        fields.windSpeed = metersPerSecond
                    } else {
                        guard value == value.rounded(), (0...12).contains(value) else { return .failure(.windSpeed) }
                        fields.windBeaufort = Int(value)
                        fields.windSpeed = VoyageLogUnits.beaufortMidpoint(Int(value))
                    }
                }
            }
            if edited.contains(.windDirection) {
                switch direction(windDirection) {
                case .failure: return .failure(.windDirection)
                case .success(let value): fields.windDirection = value
                }
            }
            if edited.contains(.barometer) {
                switch number(barometer) {
                case .failure: return .failure(.barometer)
                case .success(nil): fields.barometer = nil
                case .success(let hectopascals?):
                    guard (850...1100).contains(hectopascals) else { return .failure(.barometer) }
                    fields.barometer = hectopascals * 100
                }
            }
            if edited.contains(.sails) {
                let sailPlan = sails.trimmingCharacters(in: .whitespacesAndNewlines)
                fields.sails = sailPlan.isEmpty ? nil : sailPlan
            }
            if edited.contains(.reefs) { fields.reefs = reefs }
            if edited.contains(.engine) { fields.engineOn = engineOn }
            if edited.contains(.course) {
                switch direction(course) {
                case .failure: return .failure(.course)
                case .success(let value): fields.course = value
                }
            }
            if edited.contains(.speed) {
                switch number(speed) {
                case .failure: return .failure(.speed)
                case .success(nil): fields.speed = nil
                case .success(let value?):
                    let metersPerSecond = speedUnit.toSI(value)
                    guard (0...50).contains(metersPerSecond) else { return .failure(.speed) }
                    fields.speed = metersPerSecond
                }
            }
            if edited.contains(.seaState) { fields.seaState = seaState }
            let note = edited.contains(.note) ? text.trimmingCharacters(in: .whitespacesAndNewlines) : original.text
            // Marks only count on fields that still hold a value.
            let marked = unconfirmed.filter { $0 == .note ? !note.isEmpty : fields.has($0) }
            guard marked.isEmpty else { return .failure(.unconfirmed) }
            let entry = VoyageLogEntry(
                id: id, time: timeEdited ? time.timeIntervalSince1970 : original.time, position: position, text: note,
                transcript: transcript, fields: fields, unconfirmed: [])
            return entry.isEmpty ? .failure(.empty) : .success(entry)
        }

        enum FormError: Error, Equatable {
            case empty, unconfirmed, windSpeed, windDirection, barometer, course, speed

            var message: String {
                switch self {
                case .empty: "Add a note or a reading."
                case .unconfirmed:
                    "Check the readings marked Unconfirmed first: confirm, edit or clear each one, or confirm them all."
                case .windSpeed: "Enter a wind speed up to about 155 kn, or a Beaufort force from 0 to 12."
                case .windDirection: "Enter the wind direction in degrees true, from 0 to 359."
                case .barometer: "Enter the barometer in hPa, from 850 to 1100."
                case .course: "Enter the course in degrees true, from 0 to 359."
                case .speed: "Enter a boat speed up to about 97 kn."
                }
            }
        }

        private func number(_ text: String) -> Result<Double?, FormError> {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return .success(nil) }
            if let value = try? Double(trimmed, format: .number.locale(locale)), value.isFinite {
                return .success(value)
            }
            if let value = Double(trimmed.replacingOccurrences(of: ",", with: ".")), value.isFinite {
                return .success(value)
            }
            return .failure(.empty)
        }

        private func direction(_ text: String) -> Result<Double?, FormError> {
            switch number(text) {
            case .failure: return .failure(.empty)
            case .success(nil): return .success(nil)
            case .success(let degrees?):
                guard (0...360).contains(degrees) else { return .failure(.empty) }
                return .success(degrees == 360 ? 0 : degrees)
            }
        }

        static func format(_ value: Double?, digits: Int, locale: Locale) -> String {
            guard let value else { return "" }
            return value.formatted(.number.locale(locale).grouping(.never).precision(.fractionLength(0...digits)))
        }
    }
#endif
