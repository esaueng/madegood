import Foundation
import Testing

@testable import WaterKit

/// NMEA 0183 and Signal K parsing (#129). The logs in Resources are synthetic: written in
/// the styles of an instrument bus through a multiplexer, a Wi-Fi gateway with tag blocks,
/// and a Signal K server, at the fixtures' fake origin (10°N 30°W) on 2000-01-01.
@Suite struct InstrumentParsingTests {
    private static let knot = 1852.0 / 3600.0

    private func sentence(_ line: String) throws -> NMEASentence {
        try NMEASentence.parse(line).get()
    }

    private func readings(_ body: String) -> [InstrumentReading] {
        let line = "$" + body + "*" + NMEASentence.hex(NMEASentence.checksum(body))
        guard case .success(let sentence) = NMEASentence.parse(line) else { return [] }
        return NMEADecoder.readings(from: sentence)
    }

    private func close(_ a: [InstrumentReading], _ b: [InstrumentReading], tolerance: Double = 1e-9) -> Bool {
        a.count == b.count && zip(a, b).allSatisfy { InstrumentParsingTests.close($0, $1, tolerance: tolerance) }
    }

    static func close(_ a: InstrumentReading, _ b: InstrumentReading, tolerance: Double = 1e-9) -> Bool {
        func near(_ x: Double, _ y: Double) -> Bool { abs(x - y) <= tolerance }
        switch (a, b) {
        case (.apparentWindAngle(let x), .apparentWindAngle(let y)),
            (.apparentWindSpeed(let x), .apparentWindSpeed(let y)),
            (.trueWindAngle(let x), .trueWindAngle(let y)), (.trueWindSpeed(let x), .trueWindSpeed(let y)),
            (.windDirection(let x), .windDirection(let y)), (.windSpeedOverGround(let x), .windSpeedOverGround(let y)),
            (.speedThroughWater(let x), .speedThroughWater(let y)), (.headingTrue(let x), .headingTrue(let y)),
            (.headingMagnetic(let x), .headingMagnetic(let y)), (.magneticVariation(let x), .magneticVariation(let y)),
            (.speedOverGround(let x), .speedOverGround(let y)),
            (.courseOverGroundTrue(let x), .courseOverGroundTrue(let y)),
            (.courseOverGroundMagnetic(let x), .courseOverGroundMagnetic(let y)), (.time(let x), .time(let y)),
            (.waterTemperature(let x), .waterTemperature(let y)), (.airTemperature(let x), .airTemperature(let y)),
            (.airPressure(let x), .airPressure(let y)):
            return near(x, y)
        case (.depth(let x, let r), .depth(let y, let s)): return r == s && near(x, y)
        case (.position(let la, let lo), .position(let lb, let lp)): return near(la, lb) && near(lo, lp)
        case (.engineRevolutions(let e, let x), .engineRevolutions(let f, let y)): return e == f && near(x, y)
        default: return false
        }
    }

    // MARK: Framing

    @Test func aSentenceIsFramedAndChecked() throws {
        let parsed = try sentence("$IIMWV,045.0,R,12.5,N,A*0A\r\n")
        #expect(parsed.talker == "II")
        #expect(parsed.type == "MWV")
        #expect(parsed.fields == ["045.0", "R", "12.5", "N", "A"])
        #expect(parsed.hasChecksum)
        #expect(parsed.line == "$IIMWV,045.0,R,12.5,N,A*0A")
        // Lower-case hex is fine; a wrong checksum is not.
        #expect((try? sentence("$IIMWV,045.0,R,12.5,N,A*0a")) != nil)
        #expect(NMEASentence.parse("$IIMWV,045.0,R,12.5,N,A*0B") == .failure(.badChecksum))
        #expect(NMEASentence.parse("$IIMWV,045.0,R,12.5,N,A*0") == .failure(.badChecksum))
        // No checksum at all is accepted, and said.
        #expect(try sentence("$IIMTW,24.6,C").hasChecksum == false)
    }

    @Test func malformedLinesAreRefused() {
        #expect(NMEASentence.parse("   ") == .failure(.empty))
        #expect(NMEASentence.parse("IIMWV,045.0,R") == .failure(.noStart))
        #expect(NMEASentence.parse("$IIMWV,04\u{7}5.0") == .failure(.badCharacter))
        #expect(NMEASentence.parse("$IIMWV,é") == .failure(.badCharacter))
        #expect(NMEASentence.parse("$" + String(repeating: "A", count: 300)) == .failure(.tooLong))
        #expect(NMEASentence.parse("$II,1,2") == .failure(.badAddress))
        #expect(NMEASentence.parse("$I I MW,1") == .failure(.badAddress))
        #expect(NMEASentence.parse("\\c:1*31$IIMTW,24.6,C") == .failure(.badTagBlock))
        #expect(NMEASentence.parse("\\c:1\\$IIMTW,24.6,C") == .failure(.badTagBlock), "a tag block needs a checksum")
    }

    @Test func tagBlocksAndOtherAddresses() throws {
        let tagged = try sentence("\\s:gw0,c:946728000*2A\\$WIMWV,315.0,R,18.0,N,A*1D")
        #expect(tagged.tags == ["s": "gw0", "c": "946728000"])
        #expect(tagged.tagTime == 946_728_000)
        #expect(tagged.line == "\\c:946728000,s:gw0*2A\\$WIMWV,315.0,R,18.0,N,A*1D")
        let millis = NMEASentence(talker: "WI", type: "MWV", fields: [], tags: ["c": "946728002000"])
        #expect(millis.tagTime == 946_728_002)

        let ais = try sentence(
            "!AIVDM,1,1,,A,13aEOK?P00PD2wVMdLDRhgvL289?,0*2A".replacingOccurrences(of: "*2A", with: ""))
        #expect(ais.start == "!")
        #expect(ais.talker == "AI")
        #expect(NMEADecoder.readings(from: ais).isEmpty)
        let proprietary = try sentence("$PCDIN,01F201,000C7E1B,02,000000FFFF407F0005")
        #expect(proprietary.talker == "P")
        #expect(proprietary.type == "CDIN")
        #expect(NMEADecoder.readings(from: proprietary).isEmpty)
    }

    @Test func theLineReaderFollowsChunksAndDatagrams() {
        var reader = NMEALineReader()
        #expect(reader.append(Array("$IIMTW,24".utf8)).isEmpty)
        #expect(reader.append(Array(".5,C\r".utf8)) == ["$IIMTW,24.5,C"])
        // The LF of that CR LF arrives in the next chunk: no empty line.
        #expect(reader.append(Array("\n$IIHDT,1.0,T\n\n$IIHDT,2.0,T".utf8)) == ["$IIHDT,1.0,T"])
        #expect(reader.finish() == "$IIHDT,2.0,T")
        #expect(reader.finish() == nil)

        // A line past the limit is dropped up to its end; the next one still comes.
        let garbage = [UInt8](repeating: 0x41, count: NMEALineReader.maxLineBytes + 10)
        #expect(reader.append(garbage).isEmpty)
        #expect(reader.append(Array("BBB\n$IIHDT,3.0,T\n".utf8)) == ["$IIHDT,3.0,T"])
    }

    // MARK: Sentences

    @Test func windSentences() {
        #expect(
            close(readings("IIMWV,045.0,R,12.5,N,A"), [.apparentWindAngle(45), .apparentWindSpeed(12.5 * Self.knot)]))
        #expect(close(readings("WIMWV,315.0,R,18.0,M,A"), [.apparentWindAngle(-45), .apparentWindSpeed(18)]))
        #expect(close(readings("WIMWV,180.0,T,36,K,A"), [.trueWindAngle(180), .trueWindSpeed(10)]))
        #expect(readings("IIMWV,045.0,R,12.5,N,V").isEmpty, "status V: invalid")
        #expect(close(readings("IIMWV,045.0,R,,N,A"), [.apparentWindAngle(45)]), "a missing speed only")
        #expect(readings("IIMWV,045.0,X,12.5,N,A").isEmpty)
        #expect(close(readings("IIVWR,030.0,L,,N,5.0,M,,K"), [.apparentWindAngle(-30), .apparentWindSpeed(5)]))
        #expect(close(readings("IIVWT,180.0,L,10.0,N,,M,,K"), [.trueWindAngle(180), .trueWindSpeed(10 * Self.knot)]))
        #expect(
            close(readings("IIVWR,190.0,R,10.0,N,,M,,K"), [.apparentWindSpeed(10 * Self.knot)]), "past 180: no angle")
        #expect(
            close(readings("WIMWD,370.0,T,,M,10.0,N,,M"), [.windDirection(10), .windSpeedOverGround(10 * Self.knot)]))
        #expect(close(readings("WIMWD,,T,355.0,M,,N,4.0,M"), [.windSpeedOverGround(4)]), "magnetic only: no direction")
    }

    @Test func depthSentences() {
        #expect(close(readings("SDDPT,12.3,0.5,"), [.depth(12.3, below: .transducer), .depth(12.8, below: .surface)]))
        #expect(close(readings("SDDPT,8.0,-1.2,100"), [.depth(8, below: .transducer), .depth(6.8, below: .keel)]))
        #expect(close(readings("SDDPT,8.0,,"), [.depth(8, below: .transducer)]))
        #expect(readings("SDDPT,-1.0,0.5").isEmpty)
        #expect(close(readings("SDDBT,40.4,f,12.3,M,6.7,F"), [.depth(12.3, below: .transducer)]), "metres first")
        #expect(close(readings("SDDBT,10.0,f,,M,,F"), [.depth(3.048, below: .transducer)]))
        #expect(close(readings("SDDBT,,f,,M,2.0,F"), [.depth(3.6576, below: .transducer)]))
        #expect(close(readings("SDDBS,,f,9.0,M,,F"), [.depth(9, below: .surface)]))
        #expect(
            close(readings("SDDBK,,f,-0.4,M,,F"), [.depth(-0.4, below: .keel)]),
            "aground: below the keel can go negative")
        #expect(readings("SDDBT,,f,,M,,F").isEmpty)
    }

    @Test func headingAndWaterSpeedSentences() {
        #expect(
            close(
                readings("IIVHW,190.0,T,195.0,M,6.2,N,11.5,K"),
                [.headingTrue(190), .headingMagnetic(195), .speedThroughWater(6.2 * Self.knot)]))
        #expect(close(readings("IIVHW,,T,,M,,N,18.0,K"), [.speedThroughWater(5)]))
        #expect(close(readings("IIHDG,194.0,1.0,E,15.5,W"), [.headingMagnetic(195), .magneticVariation(-15.5)]))
        #expect(close(readings("IIHDG,359.5,1.0,E,,"), [.headingMagnetic(0.5)]))
        #expect(close(readings("IIHDG,0.5,1.0,W,3.0,E"), [.headingMagnetic(359.5), .magneticVariation(3)]))
        #expect(close(readings("HCHDM,195.0,M"), [.headingMagnetic(195)]))
        #expect(close(readings("HCHDT,182.5,T"), [.headingTrue(182.5)]))
        #expect(close(readings("HCTHS,182.4,A"), [.headingTrue(182.4)]))
        #expect(readings("HCTHS,182.4,V").isEmpty)
    }

    @Test func positionCourseAndTimeSentences() {
        let rmc = readings("GPRMC,123519.50,A,4807.038,N,01131.000,W,022.4,084.4,230394,003.1,W,A")
        #expect(
            close(
                rmc,
                [
                    .position(latitude: 48 + 7.038 / 60, longitude: -(11 + 31.0 / 60)),
                    .speedOverGround(22.4 * Self.knot),
                    .courseOverGroundTrue(84.4), .time(764_426_119.5), .magneticVariation(-3.1),
                ]))
        #expect(readings("GPRMC,123519,V,4807.038,N,01131.000,E,022.4,084.4,230394,,").isEmpty)
        #expect(readings("GPRMC,123519,A,4807.038,N,01131.000,E,022.4,084.4,230394,,,N").isEmpty, "mode N: no fix")
        // Two-digit years run 1980...2079.
        #expect(close(readings("GPRMC,000000,A,,,,,,,010180,,"), [.time(315_532_800)]))
        #expect(close(readings("GPRMC,000000,A,,,,,,,311279,,"), [.time(3_471_206_400)]))
        #expect(readings("GPRMC,000000,A,,,,,,,300200,,").isEmpty, "30 February")

        #expect(close(readings("GPGLL,1000.0000,S,03000.0000,E,120000,A,A"), [.position(latitude: -10, longitude: 30)]))
        #expect(readings("GPGLL,1000.0000,S,03000.0000,E,120000,V,A").isEmpty)
        #expect(
            close(
                readings("GPGGA,120000,1000.0000,N,03000.0000,W,2,09,0.9,2.0,M,,,"),
                [.position(latitude: 10, longitude: -30)]))
        #expect(readings("GPGGA,120000,1000.0000,N,03000.0000,W,0,00,,,M,,,").isEmpty, "quality 0: no fix")
        #expect(readings("GPGGA,120000,1060.0000,N,03000.0000,W,1,09,,,M,,,").isEmpty, "60 minutes")
        #expect(readings("GPGGA,120000,9100.0000,N,03000.0000,W,1,09,,,M,,,").isEmpty, "past the pole")
        #expect(readings("GPGGA,120000,100.0000,N,03000.0000,W,1,09,,,M,,,").isEmpty, "degrees need two digits")

        #expect(
            close(
                readings("GPVTG,180.0,T,195.5,M,6.5,N,12.0,K,A"),
                [.courseOverGroundTrue(180), .courseOverGroundMagnetic(195.5), .speedOverGround(6.5 * Self.knot)]))
        #expect(readings("GPVTG,,T,,M,,N,,K,N").isEmpty)
        #expect(close(readings("GPZDA,120005.00,01,01,2000,00,00"), [.time(946_728_005)]))
        #expect(readings("GPZDA,120005.00,32,01,2000,00,00").isEmpty)
    }

    @Test func temperaturePressureAndEngineSentences() {
        #expect(close(readings("YXMTW,24.5,C"), [.waterTemperature(24.5)]))
        #expect(readings("YXMTW,76.1,F").isEmpty)
        #expect(close(readings("ERRPM,E,2,1850,,A"), [.engineRevolutions(engine: "2", 1850.0 / 60)]))
        #expect(readings("ERRPM,S,1,600,,A").isEmpty, "a shaft is not an engine")
        #expect(readings("ERRPM,E,1,1850,,V").isEmpty)
        #expect(
            close(
                readings("YXXDR,P,1.0132,B,Barometer,C,22.5,C,AirTemp,T,1800,R,ENGINE#0,U,12.6,V,Battery"),
                [.airPressure(101_320), .airTemperature(22.5), .engineRevolutions(engine: "0", 30)], tolerance: 1e-6))
        #expect(
            close(
                readings("YXXDR,C,25.1,C,ENV_WATER_T,P,101300,P,ENV_ATMOS_P,C,21.0,C,ENV_OUTAIR_T"),
                [.waterTemperature(25.1), .airPressure(101_300), .airTemperature(21)]))
        #expect(close(readings("YXXDR,T,900,R,Engine 2"), [.engineRevolutions(engine: "2", 15)]))
        #expect(readings("YXXDR,P,2.1,B,OilPressure,C,80,C,Coolant").isEmpty, "names not read")
        #expect(
            close(
                readings("WIMDA,29.92,I,1.0132,B,22.5,C,25.0,C,,,,C,270.0,T,,M,14.0,N,7.2,M"),
                [
                    .airPressure(101_320), .airTemperature(22.5), .waterTemperature(25), .windDirection(270),
                    .windSpeedOverGround(7.2),
                ],
                tolerance: 1e-6))
        #expect(close(readings("WIMDA,30.00,I,,B,,C,,C,,,,C,,T,,M,,N,,M"), [.airPressure(101_591.67)], tolerance: 0.01))
    }

    /// Review of #403: malformed or extreme fields give nothing, never a crash or a value
    /// that isn't finite.
    @Test func malformedAndExtremeFieldsGiveNothing() {
        #expect(readings("GPZDA,120000,01,01,-9223372036854775808,00,00").isEmpty, "would overflow")
        #expect(readings("GPZDA,120000,01,01,99999999999999999999,00,00").isEmpty)
        #expect(readings("GPZDA,120000,01,01,10000,00,00").isEmpty)
        #expect(readings("GPZDA,-10000,01,01,2000,00,00").isEmpty, "a signed hour")
        #expect(readings("GPZDA,12-100,01,01,2000,00,00").isEmpty)
        #expect(readings("GPZDA,1200-1,01,01,2000,00,00").isEmpty)
        #expect(readings("GPZDA,123519e-1,01,01,2000,00,00").isEmpty, "an exponent")
        #expect(!readings("GPZDA,123519.,01,01,2000,00,00").isEmpty)
        #expect(readings("GPZDA,120000,+1,01,2000,00,00").isEmpty)
        #expect(readings("GPRMC,000000,A,,,,,,,-10180,,").isEmpty)
        #expect(readings("GPGLL,-100.0000,N,03000.0000,W,120000,A,A").isEmpty, "a signed latitude")
        #expect(readings("GPGLL,10-1.0000,N,03000.0000,W,120000,A,A").isEmpty)
        #expect(readings("YXXDR,P,1e308,B,Barometer").isEmpty, "infinite once in pascals")
        #expect(readings("IIVHW,,T,,M,1e308,N,,K").contains { if case .speedThroughWater = $0 { true } else { false } })
        #expect(SignalKDecoder.readings(path: "navigation.headingTrue", value: .number(1e308)).isEmpty)
        #expect(SignalKDecoder.readings(path: "environment.wind.angleApparent", value: .number(-1e308)).isEmpty)
        #expect(!SignalKDecoder.readings(path: "navigation.headingTrue", value: .number(7)).isEmpty)
    }

    // MARK: Logs

    private struct LogResult {
        var samples: [InstrumentSample] = []
        var refused: [NMEASentence.ParseError] = []
        var sentences = 0
    }

    private func decodeLog(_ name: String, chunk: Int) throws -> LogResult {
        let bytes = [UInt8](try Fixtures.data(name))
        var reader = NMEALineReader()
        var result = LogResult()
        var lines: [String] = []
        var index = 0
        while index < bytes.count {
            lines += reader.append(bytes[index..<min(index + chunk, bytes.count)])
            index += chunk
        }
        if let last = reader.finish() { lines.append(last) }
        for line in lines {
            switch NMEASentence.parse(line) {
            case .success(let sentence):
                result.sentences += 1
                result.samples += NMEADecoder.samples(from: sentence)
            case .failure(let error):
                result.refused.append(error)
            }
        }
        return result
    }

    @Test(arguments: [1, 7, 4096]) func anInstrumentBusLog(chunk: Int) throws {
        #expect(try Fixtures.data("nmea-instrument-bus.nmea").contains(0x0D), "CR LF kept (.gitattributes)")
        let log = try decodeLog("nmea-instrument-bus.nmea", chunk: chunk)
        #expect(log.sentences == 62)
        #expect(log.refused == [.badChecksum])
        #expect(log.samples.count == 122)
        #expect(Set(log.samples.map(\.source)) == ["II", "GP"])
        #expect(log.samples.allSatisfy { $0.time == nil })
        let positions = log.samples.compactMap { sample -> (Double, Double)? in
            if case .position(let lat, let lon) = sample.reading { return (lat, lon) }
            return nil
        }
        #expect(positions.count == 15)
        #expect(positions.allSatisfy { abs($0.0 - 10) < 0.001 && $0.1 == -30 })
        let times = log.samples.compactMap { sample -> Double? in
            if case .time(let t) = sample.reading { return t }
            return nil
        }
        #expect(times == [946_728_000, 946_728_001, 946_728_002, 946_728_003, 946_728_004, 946_728_005])
        #expect(log.samples.contains { Self.close($0.reading, .depth(12.8, below: .surface)) })
        #expect(log.samples.last?.reading == .waterTemperature(24.6), "the line without a checksum")
    }

    @Test(arguments: [3, 4096]) func aGatewayLogWithTagBlocks(chunk: Int) throws {
        let log = try decodeLog("nmea-gateway.nmea", chunk: chunk)
        #expect(log.sentences == 20)
        #expect(log.refused == [.badTagBlock])
        #expect(log.samples.count == 26)
        #expect(log.samples.first?.time == 946_728_000)
        #expect(log.samples.first?.source == "WI")
        let engines = log.samples.compactMap { sample -> String? in
            if case .engineRevolutions(let engine, _) = sample.reading { return engine }
            return nil
        }
        #expect(engines == ["1", "0"])
        #expect(!log.samples.contains { if case .position = $0.reading { true } else { false } }, "no fix in this log")
        let last = try #require(log.samples.last)
        #expect(last.time == 946_728_002)
        #expect(Self.close(last.reading, .apparentWindSpeed(5 * 1609.344 / 3600)))
    }

    @Test func aSignalKStream() throws {
        let lines = String(decoding: try Fixtures.data("stream.signalk.ndjson"), as: UTF8.self).split(separator: "\n")
        var decoder = SignalKDecoder()
        let messages = lines.map { decoder.decode(Data($0.utf8)) }
        #expect(messages.first == .hello)
        #expect(decoder.selfContext == "vessels.urn:mrn:signalk:uuid:00000000-0000-4000-8000-000000000000")

        guard case .delta(let first) = messages[1], case .delta(let second) = messages[2],
            case .delta(let other) = messages[3], case .delta(let noContext) = messages[4]
        else {
            Issue.record("expected deltas")
            return
        }
        #expect(other.isEmpty, "another vessel (AIS)")
        #expect(
            close(
                first.map(\.reading),
                [
                    .apparentWindAngle(-45), .apparentWindSpeed(9.26), .depth(12.3, below: .transducer),
                    .depth(11.1, below: .keel), .speedThroughWater(3.19), .headingMagnetic(194),
                    .magneticVariation(-15.5),
                    .waterTemperature(24.5), .airPressure(101_320), .engineRevolutions(engine: "port", 30.5),
                ], tolerance: 1e-6))
        #expect(first.allSatisfy { $0.source == "can0.115" && $0.time == 946_728_000.25 })
        #expect(
            close(
                second.map(\.reading),
                [
                    .position(latitude: 10, longitude: -30), .speedOverGround(3.34), .courseOverGroundTrue(180),
                    .time(946_728_001),
                ],
                tolerance: 1e-6))
        #expect(second.allSatisfy { $0.source == "nmea0183.GP" && $0.time == 946_728_001 }, "13:00:01+01:00")
        #expect(close(noContext.map(\.reading), [.trueWindAngle(90), .windDirection(270)], tolerance: 1e-6))
        #expect(noContext.allSatisfy { $0.source == "signalk" && $0.time == 946_728_003 })
    }

    @Test func signalKContextsAndOddMessages() {
        var decoder = SignalKDecoder()
        let delta =
            #"{"context":"vessels.urn:mrn:imo:mmsi:000000001","updates":[{"values":[{"path":"navigation.headingTrue","value":0}]}]}"#
        #expect(decoder.decode(Data(delta.utf8)) == .delta([]), "no hello yet: not known to be this boat")
        #expect(decoder.decode(Data(#"{"version":"1.0","self":"urn:mrn:imo:mmsi:000000001"}"#.utf8)) == .hello)
        #expect(decoder.decode(Data(delta.utf8)) == .delta([InstrumentSample(.headingTrue(0), source: "signalk")]))
        let nullContext = #"{"context":null,"updates":[{"values":[{"path":"navigation.speedOverGround","value":5}]}]}"#
        #expect(decoder.decode(Data(nullContext.utf8)) == .delta([]), "an explicit null context is not this boat")
        #expect(decoder.decode(Data("not json".utf8)) == .other)
        #expect(decoder.decode(Data("[1,2]".utf8)) == .other)
        #expect(decoder.decode(Data(#"{"requestId":"1","state":"COMPLETED"}"#.utf8)) == .other)
        #expect(
            SignalKDecoder.readings(
                path: "navigation.position", value: .object(["latitude": .number(91), "longitude": .number(0)])
            ).isEmpty)
        #expect(SignalKDecoder.readings(path: "propulsion.a.b.revolutions", value: .number(1)).isEmpty)
        #expect(SignalKDecoder.readings(path: "navigation.headingTrue", value: .string("1")).isEmpty)
    }

    @Test func signalKTimestamps() {
        #expect(SignalKTime.seconds("2000-01-01T12:00:00Z") == 946_728_000)
        #expect(SignalKTime.seconds("2000-01-01T12:00:00.5Z") == 946_728_000.5)
        #expect(SignalKTime.seconds("2000-01-01T07:00:00-05:00") == 946_728_000)
        #expect(SignalKTime.seconds("2000-02-30T12:00:00Z") == nil)
        #expect(SignalKTime.seconds("2000-01-01T12:00:00") == nil, "no zone")
        #expect(SignalKTime.seconds("2000-01-01T12:00:00.Z") == nil)
        #expect(SignalKTime.seconds("2000-01-01 12:00:00Z") == nil)
    }
}
