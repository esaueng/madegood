/// Reads instrument values out of NMEA 0183 sentences (#129), converted to SI
/// (`InstrumentReading`). The sentences docs/instruments.md lists; any other sentence,
/// any AIS (`!`) or proprietary one, and any sentence its instrument marks invalid
/// (status `V`, GPS fix quality 0, mode `N`) gives nothing. A field that is empty or not a
/// number is left out; the rest of the sentence still counts.
///
/// The decoder reports what each sentence says and derives nothing: a magnetic heading
/// is not turned into a true one here, nor apparent wind into true (Phase 6 task 3).
public enum NMEADecoder {
    /// The sentence types read.
    public static let supportedTypes: Set<String> = [
        "MWV", "VWR", "VWT", "MWD", "MDA", "DPT", "DBT", "DBS", "DBK", "VHW", "HDG", "HDM", "HDT", "THS",
        "RMC", "GLL", "GGA", "VTG", "ZDA", "MTW", "RPM", "XDR",
    ]

    /// The samples in `sentence`, with its talker as their source and its tag block's
    /// time, if any.
    public static func samples(from sentence: NMEASentence) -> [InstrumentSample] {
        readings(from: sentence).map { InstrumentSample($0, source: sentence.talker, time: sentence.tagTime) }
    }

    /// The readings in `sentence`; never a value that isn't finite (a huge field after a
    /// unit conversion).
    public static func readings(from sentence: NMEASentence) -> [InstrumentReading] {
        decode(sentence).filter(\.isFinite)
    }

    private static func decode(_ sentence: NMEASentence) -> [InstrumentReading] {
        guard sentence.start == "$", sentence.talker != "P" else { return [] }
        let f = Fields(sentence.fields)
        switch sentence.type {
        case "MWV": return mwv(f)
        case "VWR": return relativeWind(f, apparent: true)
        case "VWT": return relativeWind(f, apparent: false)
        case "MWD": return mwd(f)
        case "MDA": return mda(f)
        case "DPT": return dpt(f)
        case "DBT": return depthInUnits(f, below: .transducer)
        case "DBS": return depthInUnits(f, below: .surface)
        case "DBK": return depthInUnits(f, below: .keel)
        case "VHW": return vhw(f)
        case "HDG": return hdg(f)
        case "HDM": return f.direction(0).map { [.headingMagnetic($0)] } ?? []
        case "HDT": return f.direction(0).map { [.headingTrue($0)] } ?? []
        case "THS": return f[1] == "V" ? [] : f.direction(0).map { [.headingTrue($0)] } ?? []
        case "RMC": return rmc(f)
        case "GLL": return gll(f)
        case "GGA": return gga(f)
        case "VTG": return vtg(f)
        case "ZDA": return zda(f)
        case "MTW": return f[1] == "C" || f[1].isEmpty ? f.number(0).map { [.waterTemperature($0)] } ?? [] : []
        case "RPM": return rpm(f)
        case "XDR": return xdr(f)
        default: return []
        }
    }

    // MARK: Wind

    /// `$--MWV,angle,R|T,speed,unit,A|V`: angle clockwise from the bow, 0..<360.
    private static func mwv(_ f: Fields) -> [InstrumentReading] {
        guard f[4] == "A" else { return [] }
        let angle = f.number(0).map(InstrumentUnits.relative)
        let speed = f.speed(2, unit: 3)
        switch f[1] {
        case "R":
            return [angle.map(InstrumentReading.apparentWindAngle), speed.map(InstrumentReading.apparentWindSpeed)]
                .compactMap { $0 }
        case "T":
            return [angle.map(InstrumentReading.trueWindAngle), speed.map(InstrumentReading.trueWindSpeed)].compactMap {
                $0
            }
        default: return []
        }
    }

    /// `$--VWR,angle,L|R,knots,N,m/s,M,km/h,K` (apparent) and VWT (true): 0...180 off the
    /// bow, to port or starboard.
    private static func relativeWind(_ f: Fields, apparent: Bool) -> [InstrumentReading] {
        var angle: Double?
        if let value = f.number(0), value >= 0, value <= 180 {
            switch f[1] {
            case "R": angle = InstrumentUnits.relative(value)
            case "L": angle = InstrumentUnits.relative(-value)
            default: break
            }
        }
        let speed = f.firstSpeed([(2, 3), (4, 5), (6, 7)])
        if apparent {
            return [angle.map(InstrumentReading.apparentWindAngle), speed.map(InstrumentReading.apparentWindSpeed)]
                .compactMap { $0 }
        }
        return [angle.map(InstrumentReading.trueWindAngle), speed.map(InstrumentReading.trueWindSpeed)].compactMap {
            $0
        }
    }

    /// `$--MWD,dirTrue,T,dirMag,M,knots,N,m/s,M`. Only the true direction is read: a
    /// magnetic one would need the variation.
    private static func mwd(_ f: Fields) -> [InstrumentReading] {
        let direction = f[1] == "T" ? f.direction(0) : nil
        let speed = f.firstSpeed([(6, 7), (4, 5)])
        return [direction.map(InstrumentReading.windDirection), speed.map(InstrumentReading.windSpeedOverGround)]
            .compactMap { $0 }
    }

    /// `$--MDA,inHg,I,bar,B,airC,C,waterC,C,rh,abs,dewC,C,dirTrue,T,dirMag,M,knots,N,m/s,M`.
    private static func mda(_ f: Fields) -> [InstrumentReading] {
        var readings: [InstrumentReading] = []
        if f[3] == "B", let bar = f.number(2), bar > 0 {
            readings.append(.airPressure(bar * InstrumentUnits.bar))
        } else if f[1] == "I", let inches = f.number(0), inches > 0 {
            readings.append(.airPressure(inches * InstrumentUnits.inchOfMercury))
        }
        if f[5] == "C", let air = f.number(4) { readings.append(.airTemperature(air)) }
        if f[7] == "C", let water = f.number(6) { readings.append(.waterTemperature(water)) }
        if f[13] == "T", let direction = f.direction(12) { readings.append(.windDirection(direction)) }
        if let speed = f.firstSpeed([(18, 19), (16, 17)]) { readings.append(.windSpeedOverGround(speed)) }
        return readings
    }

    // MARK: Depth

    /// `$--DPT,depth,offset[,range]`: depth below the transducer, m; a positive offset is
    /// the transducer's depth below the surface, a negative one its height above the keel.
    private static func dpt(_ f: Fields) -> [InstrumentReading] {
        guard let depth = f.number(0), depth >= 0 else { return [] }
        var readings: [InstrumentReading] = [.depth(depth, below: .transducer)]
        if let offset = f.number(1), offset != 0 {
            readings.append(.depth(depth + offset, below: offset > 0 ? .surface : .keel))
        }
        return readings
    }

    /// `$--DBT,feet,f,metres,M,fathoms,F` (and DBS, DBK): the metres if given.
    private static func depthInUnits(_ f: Fields, below reference: InstrumentReading.DepthReference)
        -> [InstrumentReading]
    {
        let depth: Double?
        if f[3] == "M", let metres = f.number(2) {
            depth = metres
        } else if f[1] == "f", let feet = f.number(0) {
            depth = feet * InstrumentUnits.foot
        } else if f[5] == "F", let fathoms = f.number(4) {
            depth = fathoms * InstrumentUnits.fathom
        } else {
            depth = nil
        }
        guard let depth, reference == .keel || depth >= 0 else { return [] }
        return [.depth(depth, below: reference)]
    }

    // MARK: Heading and speed through the water

    /// `$--VHW,headingTrue,T,headingMag,M,knots,N,km/h,K`.
    private static func vhw(_ f: Fields) -> [InstrumentReading] {
        var readings: [InstrumentReading] = []
        if f[1] == "T", let heading = f.direction(0) { readings.append(.headingTrue(heading)) }
        if f[3] == "M", let heading = f.direction(2) { readings.append(.headingMagnetic(heading)) }
        if let speed = f.firstSpeed([(4, 5), (6, 7)]), speed >= 0 { readings.append(.speedThroughWater(speed)) }
        return readings
    }

    /// `$--HDG,sensor,deviation,E|W,variation,E|W`: the sensor heading plus deviation is
    /// the magnetic heading.
    private static func hdg(_ f: Fields) -> [InstrumentReading] {
        guard let sensor = f.number(0) else { return [] }
        var readings: [InstrumentReading] = [
            .headingMagnetic(InstrumentUnits.direction(sensor + (f.signed(1, 2) ?? 0)))
        ]
        if let variation = f.signed(3, 4) { readings.append(.magneticVariation(variation)) }
        return readings
    }

    // MARK: Position, course and time

    /// `$--RMC,time,A|V,lat,N|S,lon,E|W,knots,courseTrue,ddmmyy,variation,E|W[,mode[,status]]`.
    private static func rmc(_ f: Fields) -> [InstrumentReading] {
        guard f[1] == "A", f[11] != "N" else { return [] }
        var readings: [InstrumentReading] = []
        if let position = f.position(2) { readings.append(position) }
        if let knots = f.number(6), knots >= 0 { readings.append(.speedOverGround(knots * InstrumentUnits.knot)) }
        if let course = f.direction(7) { readings.append(.courseOverGroundTrue(course)) }
        if let seconds = f.timeOfDay(0), let day = f.date(8) { readings.append(.time(day + seconds)) }
        if let variation = f.signed(9, 10) { readings.append(.magneticVariation(variation)) }
        return readings
    }

    /// `$--GLL,lat,N|S,lon,E|W,time,A|V[,mode]`.
    private static func gll(_ f: Fields) -> [InstrumentReading] {
        guard f[5] == "A", f[6] != "N" else { return [] }
        return f.position(0).map { [$0] } ?? []
    }

    /// `$--GGA,time,lat,N|S,lon,E|W,quality,...`: quality 0 is no fix. Altitude isn't read.
    private static func gga(_ f: Fields) -> [InstrumentReading] {
        guard let quality = Int(f[5]), quality > 0 else { return [] }
        return f.position(1).map { [$0] } ?? []
    }

    /// `$--VTG,courseTrue,T,courseMag,M,knots,N,km/h,K[,mode]`.
    private static func vtg(_ f: Fields) -> [InstrumentReading] {
        guard f[8] != "N" else { return [] }
        var readings: [InstrumentReading] = []
        if f[1] == "T", let course = f.direction(0) { readings.append(.courseOverGroundTrue(course)) }
        if f[3] == "M", let course = f.direction(2) { readings.append(.courseOverGroundMagnetic(course)) }
        if let speed = f.firstSpeed([(4, 5), (6, 7)]), speed >= 0 { readings.append(.speedOverGround(speed)) }
        return readings
    }

    /// `$--ZDA,hhmmss.ss,dd,mm,yyyy,zoneHours,zoneMinutes`: UTC.
    private static func zda(_ f: Fields) -> [InstrumentReading] {
        guard let seconds = f.timeOfDay(0), let day = Fields.digits(f[1]), let month = Fields.digits(f[2]),
            let year = Fields.digits(f[3]),
            let start = CivilDate.seconds(year: year, month: month, day: day)
        else { return [] }
        return [.time(start + seconds)]
    }

    // MARK: Engine and transducers

    /// `$--RPM,E|S,number,rpm,pitch,A|V`: only engines (`E`), not shafts.
    private static func rpm(_ f: Fields) -> [InstrumentReading] {
        guard f[0] == "E", f[4] != "V", let rpm = f.number(2), rpm >= 0 else { return [] }
        return [.engineRevolutions(engine: f[1].isEmpty ? "0" : f[1], rpm / 60)]
    }

    /// `$--XDR,type,value,unit,name[,...]`: groups of four. Read by type and by the names
    /// gateways use (docs/instruments.md): temperature `C`, pressure `P`, tachometer `T`.
    private static func xdr(_ f: Fields) -> [InstrumentReading] {
        var readings: [InstrumentReading] = []
        var index = 0
        while index + 3 < f.count {
            defer { index += 4 }
            guard let value = f.number(index + 1) else { continue }
            let unit = f[index + 2]
            let name = f[index + 3].uppercased()
            switch f[index] {
            case "C" where unit == "C":
                if XDRNames.matches(name, XDRNames.water) {
                    readings.append(.waterTemperature(value))
                } else if XDRNames.matches(name, XDRNames.air) {
                    readings.append(.airTemperature(value))
                }
            case "P" where XDRNames.matches(name, XDRNames.barometer) && value > 0:
                switch unit {
                case "B": readings.append(.airPressure(value * InstrumentUnits.bar))
                case "P": readings.append(.airPressure(value))
                default: break
                }
            case "T" where unit == "R" && value >= 0:
                guard let engine = XDRNames.engine(name) else { break }
                readings.append(.engineRevolutions(engine: engine, value / 60))
            default: break
            }
        }
        return readings
    }
}

/// The XDR transducer names read (upper case, matched as substrings).
enum XDRNames {
    static let water = ["WATER", "ENV_WATER_T", "SEA"]
    static let air = ["AIR", "ENV_OUTAIR_T", "OUTSIDE"]
    static let barometer = ["BARO", "ENV_ATMOS_P", "ATMOS"]

    static func matches(_ name: String, _ names: [String]) -> Bool {
        names.contains { name.contains($0) }
    }

    /// The engine ID in a tachometer's name: `ENGINE#0`, `ENGINE0`, `ENGINE 1`, `RPM0`...
    /// The digits after the name, `0` with none.
    static func engine(_ name: String) -> String? {
        guard name.contains("ENG") || name.contains("RPM") else { return nil }
        let digits = name.reversed().prefix { $0.isNumber }
        return digits.isEmpty ? "0" : String(digits.reversed())
    }
}

/// A sentence's data fields; a missing field reads as empty.
struct Fields {
    let values: [String]
    init(_ values: [String]) { self.values = values }
    var count: Int { values.count }

    subscript(_ index: Int) -> String { index < values.count ? values[index] : "" }

    func number(_ index: Int) -> Double? {
        guard let value = Double(self[index]), value.isFinite else { return nil }
        return value
    }

    func direction(_ index: Int) -> Double? {
        number(index).map(InstrumentUnits.direction)
    }

    /// A value with an E/W (or other) letter: east positive, west negative.
    func signed(_ index: Int, _ hemisphere: Int) -> Double? {
        guard let value = number(index) else { return nil }
        switch self[hemisphere] {
        case "E": return value
        case "W": return -value
        default: return nil
        }
    }

    /// A speed and its unit letter (N knots, M m/s, K km/h, S statute mph), in m/s.
    func speed(_ index: Int, unit: Int) -> Double? {
        guard let value = number(index), value >= 0 else { return nil }
        switch self[unit] {
        case "N": return value * InstrumentUnits.knot
        case "M": return value
        case "K": return value * InstrumentUnits.kilometrePerHour
        case "S": return value * InstrumentUnits.statuteMilePerHour
        default: return nil
        }
    }

    func firstSpeed(_ pairs: [(Int, Int)]) -> Double? {
        pairs.lazy.compactMap { speed($0.0, unit: $0.1) }.first
    }

    /// `ddmm.mmmm,N|S,dddmm.mmmm,E|W` starting at `index`.
    func position(_ index: Int) -> InstrumentReading? {
        guard let latitude = Self.angle(self[index], degreeDigits: 2, limit: 90),
            let longitude = Self.angle(self[index + 2], degreeDigits: 3, limit: 180)
        else { return nil }
        let lat: Double
        let lon: Double
        switch self[index + 1] {
        case "N": lat = latitude
        case "S": lat = -latitude
        default: return nil
        }
        switch self[index + 3] {
        case "E": lon = longitude
        case "W": lon = -longitude
        default: return nil
        }
        return .position(latitude: lat, longitude: lon)
    }

    /// `ddmm.mmmm` (or `dddmm.mmmm`) in degrees.
    static func angle(_ text: String, degreeDigits: Int, limit: Double) -> Double? {
        let dot = text.firstIndex(of: ".") ?? text.endIndex
        guard text.distance(from: text.startIndex, to: dot) == degreeDigits + 2,
            let degrees = digits(text.prefix(degreeDigits)),
            digits(text[text.index(text.startIndex, offsetBy: degreeDigits)..<dot]) != nil,
            let minutes = Double(text.dropFirst(degreeDigits)), minutes >= 0, minutes < 60
        else { return nil }
        let value = Double(degrees) + minutes / 60
        return value <= limit ? value : nil
    }

    /// A field of ASCII digits only (no sign, no space), at most 9 of them.
    static func digits<S: StringProtocol>(_ text: S) -> Int? {
        guard !text.isEmpty, text.count <= 9, text.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return Int(text)
    }

    /// Nothing, or `.` and digits.
    static func isFraction<S: StringProtocol>(_ text: S) -> Bool {
        text.isEmpty || (text.first == "." && text.dropFirst().allSatisfy { $0.isASCII && $0.isNumber })
    }

    /// `hhmmss[.ss]` in seconds since midnight.
    func timeOfDay(_ index: Int) -> Double? {
        let text = self[index]
        guard text.count >= 6, let hours = Self.digits(text.prefix(2)),
            let minutes = Self.digits(text.dropFirst(2).prefix(2)),
            Self.digits(text.dropFirst(4).prefix(2)) != nil, Self.isFraction(text.dropFirst(6)),
            let seconds = Double(text.dropFirst(4)), hours < 24,
            minutes < 60, seconds < 61
        else { return nil }
        return Double(hours * 3600 + minutes * 60) + seconds
    }

    /// `ddmmyy` as the start of that UTC day, seconds since 1970. Two-digit years are
    /// 1980...2079.
    func date(_ index: Int) -> Double? {
        let text = self[index]
        guard text.count == 6, let day = Self.digits(text.prefix(2)),
            let month = Self.digits(text.dropFirst(2).prefix(2)),
            let year = Self.digits(text.suffix(2))
        else { return nil }
        return CivilDate.seconds(year: year < 80 ? 2000 + year : 1900 + year, month: month, day: day)
    }
}

/// Calendar dates without Foundation's calendars, so the result is the same everywhere.
enum CivilDate {
    /// The start of a UTC day, seconds since 1970, or nil for a date that doesn't exist.
    static func seconds(year: Int, month: Int, day: Int) -> Double? {
        guard (1...9999).contains(year), (1...12).contains(month), day >= 1, day <= daysIn(month: month, year: year)
        else { return nil }
        // Howard Hinnant's days_from_civil.
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yearOfEra = y - era * 400
        let shiftedMonth = month > 2 ? month - 3 : month + 9
        let dayOfYear = (153 * shiftedMonth + 2) / 5 + day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        let days = era * 146_097 + dayOfEra - 719_468
        return Double(days) * 86_400
    }

    static func daysIn(month: Int, year: Int) -> Int {
        switch month {
        case 2: return year % 4 == 0 && (year % 100 != 0 || year % 400 == 0) ? 29 : 28
        case 4, 6, 9, 11: return 30
        default: return 31
        }
    }
}
