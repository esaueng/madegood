#if MADEGOOD_VOYAGES
    import Foundation
    import WaterKit

    /// The editable text of a log entry. Values show in the units the user picks and are
    /// stored in SI. A field counts as changed when its text differs from what was first
    /// shown, or once it has been emptied: a changed field is confirmed and read back from
    /// its text, and an unchanged one keeps its stored value exactly.
    ///
    /// So editing a reading read from speech and putting the shown text back leaves it
    /// unconfirmed, with its exact stored value. Emptying it (Clear, or deleting the text)
    /// drops the spoken value for good: whatever is typed there afterwards is the user's
    /// own value, read from the text.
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
        /// The stored values, kept for the fields the user leaves alone.
        private let original: VoyageLogEntry
        /// A one-tap or automatic entry's event, kept on edit.
        var kind: VoyageLogKind? { original.kind }
        /// What the form first showed, to tell a changed field from one put back as it was.
        private var shownFirst = Shown()
        /// Fields the user tapped Confirm on.
        private var confirmed = Set<VoyageLogField>()
        /// Fields the user emptied: their stored values are gone for good.
        private var emptied = Set<VoyageLogField>()

        var time: Date
        var text: String { didSet { noteEmptied(.note, text.isBlank) } }
        var windSpeed: String { didSet { noteEmptied(.windSpeed, windSpeed.isBlank) } }
        var windUnit: WindUnit
        var windDirection: String { didSet { noteEmptied(.windDirection, windDirection.isBlank) } }
        var barometer: String { didSet { noteEmptied(.barometer, barometer.isBlank) } }
        var sails: String { didSet { noteEmptied(.sails, sails.isBlank) } }
        var reefs: Int? { didSet { noteEmptied(.reefs, reefs == nil) } }
        var engineOn: Bool? { didSet { noteEmptied(.engine, engineOn == nil) } }
        var course: String { didSet { noteEmptied(.course, course.isBlank) } }
        var speed: String { didSet { noteEmptied(.speed, speed.isBlank) } }
        var speedUnit: SpeedUnit
        var seaState: VoyageSeaState? { didSet { noteEmptied(.seaState, seaState == nil) } }

        private mutating func noteEmptied(_ field: VoyageLogField, _ isEmpty: Bool) {
            if isEmpty { emptied.insert(field) }
        }

        private struct Shown: Equatable {
            var time = Date(timeIntervalSince1970: 0)
            var text = ""
            var windSpeed = ""
            var windUnit = WindUnit.knots
            var windDirection = ""
            var barometer = ""
            var sails = ""
            var reefs: Int?
            var engineOn: Bool?
            var course = ""
            var speed = ""
            var speedUnit = SpeedUnit.knots
            var seaState: VoyageSeaState?
        }

        private var shown: Shown {
            func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
            return Shown(
                time: time, text: trimmed(text), windSpeed: trimmed(windSpeed), windUnit: windUnit,
                windDirection: trimmed(windDirection), barometer: trimmed(barometer), sails: trimmed(sails),
                reefs: reefs, engineOn: engineOn, course: trimmed(course), speed: trimmed(speed), speedUnit: speedUnit,
                seaState: seaState)
        }

        /// Readings read from speech that the user has neither confirmed nor changed.
        var unconfirmed: Set<VoyageLogField> {
            original.unconfirmed.subtracting(confirmed).filter { !isChanged($0) }
        }

        /// Whether the field was emptied, or its text or unit differs from what the form
        /// first showed.
        func isChanged(_ field: VoyageLogField) -> Bool {
            if emptied.contains(field) { return true }
            let now = shown
            let first = shownFirst
            return switch field {
            case .note: now.text != first.text
            case .windSpeed: now.windSpeed != first.windSpeed || now.windUnit != first.windUnit
            case .windDirection: now.windDirection != first.windDirection
            case .barometer: now.barometer != first.barometer
            case .sails: now.sails != first.sails
            case .reefs: now.reefs != first.reefs
            case .engine: now.engineOn != first.engineOn
            case .course: now.course != first.course
            case .speed: now.speed != first.speed || now.speedUnit != first.speedUnit
            case .seaState: now.seaState != first.seaState
            }
        }

        init(_ entry: VoyageLogEntry, speedUnit: SpeedUnit, locale: Locale = .current) {
            let fields = entry.fields
            original = entry
            id = entry.id
            position = entry.position
            transcript = entry.transcript
            self.locale = locale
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
            shownFirst = shown
        }

        /// Confirms a reading that still holds the spoken value.
        mutating func confirm(_ field: VoyageLogField) {
            if unconfirmed.contains(field) { confirmed.insert(field) }
        }

        /// Confirms only the readings that hold the spoken values now, not one cleared or
        /// changed that might later be put back.
        mutating func confirmAll() {
            confirmed.formUnion(unconfirmed)
        }

        func isUnconfirmed(_ field: VoyageLogField) -> Bool { unconfirmed.contains(field) }

        /// Clears a field read wrongly from speech.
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

        /// The entry to save, or the problem with what was typed. Every reading read from
        /// speech must be confirmed, edited or cleared first.
        func entry() -> Result<VoyageLogEntry, FormError> {
            var fields = original.fields
            if isChanged(.windSpeed) {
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
            if isChanged(.windDirection) {
                switch direction(windDirection) {
                case .failure: return .failure(.windDirection)
                case .success(let value): fields.windDirection = value
                }
            }
            if isChanged(.barometer) {
                switch number(barometer) {
                case .failure: return .failure(.barometer)
                case .success(nil): fields.barometer = nil
                case .success(let hectopascals?):
                    guard (850...1100).contains(hectopascals) else { return .failure(.barometer) }
                    fields.barometer = hectopascals * 100
                }
            }
            if isChanged(.sails) {
                let sailPlan = sails.trimmingCharacters(in: .whitespacesAndNewlines)
                fields.sails = sailPlan.isEmpty ? nil : sailPlan
            }
            if isChanged(.reefs) { fields.reefs = reefs }
            if isChanged(.engine) { fields.engineOn = engineOn }
            if isChanged(.course) {
                switch direction(course) {
                case .failure: return .failure(.course)
                case .success(let value): fields.course = value
                }
            }
            if isChanged(.speed) {
                switch number(speed) {
                case .failure: return .failure(.speed)
                case .success(nil): fields.speed = nil
                case .success(let value?):
                    let metersPerSecond = speedUnit.toSI(value)
                    guard (0...50).contains(metersPerSecond) else { return .failure(.speed) }
                    fields.speed = metersPerSecond
                }
            }
            if isChanged(.seaState) { fields.seaState = seaState }
            let note = isChanged(.note) ? text.trimmingCharacters(in: .whitespacesAndNewlines) : original.text
            // Marks only count on fields that still hold a value.
            let marked = unconfirmed.filter { $0 == .note ? !note.isEmpty : fields.has($0) }
            guard marked.isEmpty else { return .failure(.unconfirmed) }
            let entry = VoyageLogEntry(
                id: id, time: time != shownFirst.time ? time.timeIntervalSince1970 : original.time, position: position,
                text: note,
                transcript: transcript, fields: fields, unconfirmed: [],
                kind: VoyageQuickLog.kind(original.kind, editedTo: fields))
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

    extension String {
        fileprivate var isBlank: Bool { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }
#endif
