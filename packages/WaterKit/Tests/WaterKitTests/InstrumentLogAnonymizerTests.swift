import Foundation
import Testing

@testable import WaterKit

/// Anonymizing instrument logs before they are published (#129). The input logs here are
/// made up, away from the fake origin, so there is something to move.
@Suite struct InstrumentLogAnonymizerTests {
    /// A line with its checksum (and tag block, if `tag` is given).
    private func line(_ body: String, start: String = "$", tag: String? = nil) -> String {
        var text = start + body + "*" + NMEASentence.hex(NMEASentence.checksum(body))
        if let tag { text = "\\" + tag + "*" + NMEASentence.hex(NMEASentence.checksum(tag)) + "\\" + text }
        return text
    }

    private func decode(_ lines: [String]) -> [(type: String, readings: [InstrumentReading], sentence: NMEASentence)] {
        lines.compactMap { try? NMEASentence.parse($0).get() }.map { ($0.type, NMEADecoder.readings(from: $0), $0) }
    }

    private var log: [String] {
        [
            line("GPRMC,120000.00,A,5000.0000,N,00500.0000,W,6.0,090.0,010626,2.0,W,A", tag: "s:boatwifi,c:1780315200"),
            line("GPGGA,120001.00,5000.0000,N,00459.9000,W,1,08,0.9,12.3,M,48.5,M,,0123"),
            line("GPGLL,5000.0000,N,00459.8000,W,120002.00,A,A"),
            line("HCHDG,092.0,1.0,E,2.0,W"),
            line("HCHDM,093.0,M"),
            line("IIVHW,091.0,T,093.0,M,5.8,N,10.7,K"),
            line("GPVTG,090.0,T,092.0,M,6.0,N,11.1,K,A"),
            line("WIMDA,29.92,I,1.0132,B,22.5,C,14.0,C,,,,C,270.0,T,272.0,M,14.0,N,7.2,M"),
            line("YXXDR,C,14.2,C,SEAWATER,P,1.012,B,MyBoatBaro,T,1500,R,ENGINE2"),
            line("YXXDR,P,2.1,B,OilPressure"),
            line("AIVDM,1,1,,A,13aEOK?P00PD2wVMdLDRhgvL289?,0", start: "!"),
            line("PGRME,15.0,M,45.0,M,25.0,M"),
            line("GPTXT,01,01,02,BOAT NAME"),
            line("GPRMB,A,0.66,L,003,004,4917.24,N,12309.57,W,001.3,052.5,000.5,V"),
            line("GPGSV,1,1,01,01,40,083,46"),
            line("GPZDA,120005.00,01,06,2026,02,00"),
            line("GPRMC,120006.00,V,5000.0000,N,00500.0000,W,,,010626,,,N"),
            line("IIMWV,045.0,R,12.5,N,A", tag: "c:1780315207000"),
            "not a sentence",
        ]
    }

    @Test func anNMEALogLosesWhereWhenAndWhose() throws {
        let output = InstrumentLogAnonymizer().anonymizeNMEA(log)
        #expect(InstrumentLogCheck.problems(in: output.joined(separator: "\n"), format: .nmea) == [])
        let decoded = decode(output)
        #expect(
            decoded.map(\.type) == [
                "RMC", "GGA", "GLL", "HDG", "HDM", "VHW", "VTG", "MDA", "XDR", "ZDA", "RMC", "MWV",
            ],
            "AIS, proprietary, text, waypoint, satellites and an XDR with nothing read go")
        #expect(output.allSatisfy { !$0.contains("boatwifi") && !$0.contains("BOAT") && !$0.contains("MyBoat") })

        // Positions: the first at the fake origin, distances and bearings kept.
        let positions = decoded.flatMap(\.readings).compactMap { reading -> (Double, Double)? in
            if case .position(let lat, let lon) = reading { return (lat, lon) }
            return nil
        }
        #expect(positions.count == 3)
        #expect(abs(positions[0].0 - 10) < 1e-6 && abs(positions[0].1 + 30) < 1e-6)
        let before = Geo.distance(lat1: 50, lon1: -5, lat2: 50, lon2: -(4 + 59.8 / 60))
        let after = Geo.distance(lat1: positions[0].0, lon1: positions[0].1, lat2: positions[2].0, lon2: positions[2].1)
        #expect(abs(before - after) < 0.5)
        // The fix-less RMC's coordinates moved too.
        let noFix = try #require(decoded[10].sentence.fields.dropFirst(2).first)
        #expect(noFix.hasPrefix("10"))

        // Times: the first at 2000-01-01 12:00:00, the rest by the same shift.
        #expect(decoded[0].sentence.tags == ["c": "946728000"])
        #expect(decoded[0].readings.contains(.time(946_728_000)))
        #expect(decoded[1].sentence.fields[0] == "120001.00")
        #expect(decoded[2].sentence.fields[4] == "120002.00")
        #expect(decoded[9].readings == [.time(946_728_005)])
        #expect(Array(decoded[9].sentence.fields[4...5]) == ["00", "00"])
        #expect(decoded[11].sentence.tags == ["c": "946728007000"], "milliseconds stay milliseconds")
        #expect(decoded[1].sentence.fields[8...13].allSatisfy { $0.isEmpty }, "no altitude, geoid or DGPS station")

        // Magnetic values as if the variation were 0: magnetic equals true.
        #expect(decoded[0].readings.contains(.magneticVariation(0)))
        #expect(decoded[3].readings == [.headingMagnetic(91), .magneticVariation(0)])
        #expect(decoded[4].readings == [.headingMagnetic(91)])
        #expect(decoded[5].readings.contains(.headingMagnetic(91)) && decoded[5].readings.contains(.headingTrue(91)))
        #expect(decoded[6].readings.contains(.courseOverGroundMagnetic(90)))
        #expect(decoded[7].sentence.fields[14] == "270.0")

        #expect(
            decoded[8].sentence.fields == [
                "C", "14.2", "C", "ENV_WATER_T", "P", "1.012", "B", "ENV_ATMOS_P", "T", "1500", "R", "ENGINE#0",
            ])
    }

    // MARK: Review findings (#404)

    @Test func extraFieldsAndTextInFieldsGo() {
        let output = InstrumentLogAnonymizer().anonymizeNMEA([
            line("IIDBT,10,f,3.0,M,1.6,F,MY-VESSEL"),
            line("IIMWV,045.0,R,12.5,N,A,EXTRA,123456789"),
            line("IIMTW,24.6,MY-VESSEL"),
            line("IIDPT,3.0,0.5,1e3"),
        ])
        #expect(output.allSatisfy { !$0.contains("MY-VESSEL") && !$0.contains("EXTRA") && !$0.contains("123456789") })
        let decoded = decode(output)
        #expect(
            decoded.map(\.sentence.fields) == [
                ["10", "f", "3.0", "M", "1.6", "F"], ["045.0", "R", "12.5", "N", "A"], ["24.6", ""],
                ["3.0", "0.5", ""],
            ])
        #expect(decoded[0].readings == [.depth(3, below: .transducer)], "what the parser reads stays")
        #expect(InstrumentLogCheck.problems(in: output.joined(separator: "\n"), format: .nmea) == [])
    }

    @Test func aDateWithoutATimeGoes() {
        let output = InstrumentLogAnonymizer().anonymizeNMEA([
            line("GPRMC,,A,5000.0000,N,00500.0000,W,3,90,181226,,,A"),
            line("GPRMC,999999,A,5000.0000,N,00500.0000,W,3,90,181226,,,A"),
            line("GPRMC,120000,A,5000.0000,N,00500.0000,W,3,90,999999,,,A"),
        ])
        #expect(output.allSatisfy { !$0.contains("181226") && !$0.contains("999999") })
        #expect(InstrumentLogCheck.problems(in: output.joined(separator: "\n"), format: .nmea) == [])
    }

    @Test func hugeTimesAndLongDecimalsDontCrash() {
        let output = InstrumentLogAnonymizer().anonymizeNMEA([
            line("IIDBT,10,f,3.0,M,1.6,F", tag: "c:1e30"),
            line("GPRMC,120000.00,A,5000.0000,N,00500.0000,W,6.0,090.0,010626,2.0,W,A"),
            line("IIDBT,10,f,3.0,M,1.6,F", tag: "c:1e30"),
            line("IIDBT,10,f,3.0,M,1.6,F", tag: "c:-1780315200"),
            line("HCHDG,092.000000000000000000000000000000,1.0,E,2.0,W"),
            line("GPGGA,120001.000000000000000000000000,5000.0000,N,00459.9000,W,1,08,0.9,,,,,,"),
        ])
        #expect(decode(output).map(\.type) == ["DBT", "RMC", "DBT", "DBT", "HDG", "GGA"])
        #expect(decode(output).allSatisfy { $0.type == "RMC" || $0.sentence.tags.isEmpty }, "implausible tag times go")
        #expect(InstrumentLogCheck.problems(in: output.joined(separator: "\n"), format: .nmea) == [])
    }

    @Test func engineNumbersBecomeGeneric() {
        let output = InstrumentLogAnonymizer().anonymizeNMEA([
            line("IIXDR,T,1200,R,ENGINE-123456789"),
            line("IIRPM,E,123456789,1200,,A"),
            line("IIRPM,E,7,1500,,A"),
        ])
        #expect(output.allSatisfy { !$0.contains("123456789") })
        #expect(
            decode(output).flatMap(\.readings) == [
                .engineRevolutions(engine: "0", 20), .engineRevolutions(engine: "0", 20),
                .engineRevolutions(engine: "1", 25),
            ], "the same engine keeps its number across sentences")
        #expect(InstrumentLogCheck.problems(in: output.joined(separator: "\n"), format: .nmea) == [])
    }

    @Test func signalKValuesKeepOnlyTheirReading() throws {
        let me = "vessels.urn:mrn:imo:mmsi:999999999"
        let output = InstrumentLogAnonymizer().anonymizeSignalK([
            #"{"name":"My Boat","version":"2.0.0","self":"\#(me)","timestamp":"2026-06-01T12:00:00Z"}"#,
            #"{"context":"\#(me)","updates":[{"$source":"n2k.1","timestamp":"2026-06-01T14:00:00+02:00","values":[{"path":"navigation.position","value":{"latitude":50,"longitude":-5,"vesselName":"MY-VESSEL"}},{"path":"propulsion.port.revolutions","value":20}]}]}"#,
        ])
        let text = output.joined(separator: "\n")
        #expect(!text.contains("MY-VESSEL") && !text.contains("+02:00") && !text.contains("mmsi"))
        #expect(InstrumentLogCheck.problems(in: text, format: .signalK) == [])
    }

    @Test func withoutAVariationTheModelGivesIt() throws {
        let output = InstrumentLogAnonymizer().anonymizeNMEA([
            line("GPRMC,120000.00,A,5000.0000,N,00500.0000,W,6.0,090.0,010626,,,A"), line("HCHDM,100.0,M"),
        ])
        let model = try #require(
            MagneticDeclination.declination(
                latitude: 50, longitude: -5, date: Date(timeIntervalSince1970: 1_780_315_200)))
        let heading = try #require(decode(output).last?.readings.first)
        #expect(InstrumentParsingTests.close(heading, .headingMagnetic(100 + model.degrees), tolerance: 0.05))
        #expect(InstrumentLogCheck.problems(in: output.joined(separator: "\n"), format: .nmea) == [])
    }

    @Test func withNeitherMagneticValuesGo() {
        // 2010 is outside the model's dates; the log gives no variation.
        let output = InstrumentLogAnonymizer().anonymizeNMEA([
            line("GPRMC,120000.00,A,5000.0000,N,00500.0000,W,6.0,090.0,010610,,,A"), line("HCHDM,100.0,M"),
            line("HCHDG,092.0,1.0,E,,"), line("IIVHW,091.0,T,093.0,M,5.8,N,,K"),
        ])
        let decoded = decode(output)
        #expect(decoded.map(\.type) == ["RMC", "VHW"])
        #expect(decoded.last?.readings == [.headingTrue(91), .speedThroughWater(5.8 * 1852 / 3600)])
        #expect(decoded.first?.readings.contains(.time(946_728_000)) == true)
    }

    @Test func timesOfDayAloneStartAtNoon() {
        let output = InstrumentLogAnonymizer().anonymizeNMEA([
            line("GPGGA,235959.50,5000.0000,N,00500.0000,W,1,08,0.9,,,,,,"),
            line("GPGGA,000001.50,5000.0000,N,00500.0000,W,1,08,0.9,,,,,,"),
        ])
        // A whole-second shift, so the first is within a second of noon; past midnight wraps.
        #expect(decode(output).map { $0.sentence.fields[0] } == ["115959.50", "120001.50"])
    }

    // MARK: Signal K

    private var signalKLog: [String] {
        let me = "vessels.urn:mrn:imo:mmsi:123456789"
        let degree = Double.pi / 180
        return [
            #"{"name":"My Boat","version":"2.3.0","self":"\#(me)","roles":["master"],"timestamp":"2026-06-01T12:00:00.000Z"}"#,
            #"{"context":"\#(me)","updates":[{"$source":"can0.115","timestamp":"2026-06-01T12:00:00.500Z","values":[{"path":"navigation.position","value":{"latitude":50,"longitude":-5}},{"path":"navigation.headingMagnetic","value":\#(93 * degree)},{"path":"navigation.magneticVariation","value":\#(-2 * degree)},{"path":"propulsion.port.revolutions","value":25},{"path":"electrical.batteries.house.voltage","value":12.6}],"meta":[{"path":"x","value":{"displayName":"My Boat"}}]}]}"#,
            #"{"context":"vessels.urn:mrn:imo:mmsi:999999999","updates":[{"$source":"ais","values":[{"path":"navigation.position","value":{"latitude":50.1,"longitude":-5.1}}]}]}"#,
            #"{"context":"\#(me)","updates":[{"source":{"label":"MyBoatGateway","src":"115"},"timestamp":"2026-06-01T13:00:02+01:00","values":[{"path":"navigation.position","value":{"latitude":50.001,"longitude":-5}},{"path":"navigation.datetime","value":"2026-06-01T12:00:02.000Z"},{"path":"navigation.courseOverGroundMagnetic","value":\#(10 * degree)}]}]}"#,
            #"{"updates":[{"$source":"can0.115","values":[{"path":"environment.depth.belowKeel","value":3.2}]}]}"#,
        ]
    }

    @Test func aSignalKLogLosesWhereWhenAndWhose() throws {
        let output = InstrumentLogAnonymizer().anonymizeSignalK(signalKLog)
        let text = output.joined(separator: "\n")
        #expect(InstrumentLogCheck.problems(in: text, format: .signalK) == [])
        // (Digits alone would also match inside numbers.)
        #expect(!text.contains("My Boat") && !text.contains("mmsi"))
        #expect(
            !text.contains("MyBoatGateway") && !text.contains("can0") && !text.contains("voltage")
                && !text.contains("meta"))
        #expect(output.count == 4, "hello and this boat's three deltas; the AIS target goes")

        var decoder = SignalKDecoder()
        let messages = output.map { decoder.decode(Data($0.utf8)) }
        #expect(decoder.selfContext == InstrumentLogAnonymizer.selfContext)
        guard case .delta(let first) = messages[1], case .delta(let second) = messages[2],
            case .delta(let third) = messages[3]
        else {
            Issue.record("expected deltas")
            return
        }
        let expected: [InstrumentReading] = [
            .position(latitude: 10, longitude: -30), .headingMagnetic(91), .magneticVariation(0),
            .engineRevolutions(engine: "0", 25),
        ]
        #expect(
            first.count == expected.count
                && zip(first, expected).allSatisfy { InstrumentParsingTests.close($0.reading, $1, tolerance: 1e-6) })
        #expect(first.count == 4)
        #expect(first.first?.time == 946_728_000.5)
        #expect(first.first?.source == "source0")
        #expect(second.first?.source == "source1")
        #expect(second.first?.time == 946_728_002)
        #expect(second.contains { $0.reading == .time(946_728_002) })
        #expect(
            second.contains { InstrumentParsingTests.close($0.reading, .courseOverGroundMagnetic(8), tolerance: 1e-6) })
        #expect(third.first?.source == "source0", "the same source keeps its generic name")
        #expect(third.first?.time == nil)
    }

    @Test func pastAHundredSourcesOrEnginesTheRestGo() {
        let me = InstrumentLogAnonymizer.selfContext
        let deltas = (0...100).map { index in
            #"{"context":"\#(me)","updates":[{"$source":"bus.\#(index)","values":[{"path":"navigation.headingTrue","value":1},{"path":"propulsion.e\#(index).revolutions","value":20}]}]}"#
        }
        let hello = #"{"name":"x","version":"2.0.0.20261218123456","self":"\#(me)"}"#
        let signalK = InstrumentLogAnonymizer().anonymizeSignalK([hello] + deltas)
        #expect(signalK.count == 101, "the hello and the first hundred sources")
        #expect(signalK[0].contains(#""version":"2.0.0""#) && !signalK[0].contains("2026"))
        #expect(InstrumentLogCheck.problems(in: signalK.joined(separator: "\n"), format: .signalK) == [])

        // A dropped source's values take no engine numbers from a kept one's.
        let heading = #"{"path":"navigation.headingTrue","value":1}"#
        let engines = (0...99).map { #"{"path":"propulsion.e\#($0).revolutions","value":20}"# }.joined(separator: ",")
        let crowded = InstrumentLogAnonymizer().anonymizeSignalK(
            [hello]
                + (0...99).map { #"{"context":"\#(me)","updates":[{"$source":"s\#($0)","values":[\#(heading)]}]}"# } + [
                    #"{"context":"\#(me)","updates":[{"$source":"s100","values":[\#(engines)]}]}"#,
                    #"{"context":"\#(me)","updates":[{"$source":"s0","values":[{"path":"propulsion.real.revolutions","value":20}]}]}"#,
                ])
        #expect(crowded.count == 102, "the hello, a hundred sources' headings and the kept engine")
        #expect(crowded.last?.contains(#""path":"propulsion.0.revolutions""#) == true)

        let nmea = InstrumentLogAnonymizer().anonymizeNMEA(
            (0...100).map { line("IIRPM,E,\($0),1200,,A") } + [line("IIXDR,T,1200,R,ENGINE#101")])
        #expect(nmea.count == 100)
        #expect(InstrumentLogCheck.problems(in: nmea.joined(separator: "\n"), format: .nmea) == [])
    }

    // MARK: The check

    @Test func theCheckCatchesWhatGivesALogAway() {
        func problems(_ lines: [String]) -> [String] {
            InstrumentLogCheck.problems(in: lines.joined(separator: "\n"), format: .nmea)
        }
        let fine = line("GPRMC,120000.00,A,1000.0000,N,03000.0000,W,6.0,090.0,010100,0.0,E,A", tag: "c:946728000")
        #expect(problems([fine]) == [])
        #expect(
            problems([line("GPRMC,120000.00,A,5000.0000,N,00500.0000,W,6.0,090.0,010100,,,A")]) == [
                "line 1: position not near the fake origin"
            ])
        #expect(
            problems([line("GPRMC,120000.00,V,5000.0000,N,00500.0000,W,,,010100,,,N")]) == [
                "line 1: position not near the fake origin"
            ])
        #expect(
            problems([line("GPRMC,120000.00,A,1000.0000,N,03000.0000,W,6.0,090.0,010626,,,A")]) == [
                "line 1: time not anonymized"
            ])
        #expect(
            problems([line("IIMWV,045.0,R,12.5,N,A", tag: "c:1780315200")]) == ["line 1: tag block time not anonymized"]
        )
        #expect(
            problems([line("IIMWV,045.0,R,12.5,N,A", tag: "c:946728000,s:boat")]) == [
                "line 1: tag block fields besides c:"
            ])
        #expect(
            problems([line("GPRMC,120000.00,A,1000.0000,N,03000.0000,W,6.0,090.0,010100,2.0,W,A")]) == [
                "line 1: magnetic variation not 0"
            ])
        #expect(problems([line("HCHDG,092.0,1.0,E,2.0,W")]) == ["line 1: magnetic variation not 0"])
        #expect(
            problems([line("GPGGA,120001.00,1000.0000,N,03000.0000,W,1,08,0.9,12.3,M,,,,")]) == [
                "line 1: GGA altitude, geoid or DGPS fields"
            ])
        #expect(
            problems([line("YXXDR,C,14.2,C,SEAWATER")])
                == ["line 1: a field that isn't a number or a letter (XDR)", "line 1: XDR name not generic"])
        #expect(problems([line("YXXDR,T,1200,R,ENGINE#123456789")]).contains("line 1: XDR name not generic"))
        #expect(problems([line("IIRPM,E,123456789,1200,,A")]) == ["line 1: engine number not generic"])
        #expect(
            problems([line("IIDBT,10,f,3.0,M,1.6,F,MY-VESSEL")]) == ["line 1: fields the parser doesn't read (DBT)"])
        #expect(problems([line("IIMTW,24.6,MY-VESSEL")]) == ["line 1: a field that isn't a number or a letter (MTW)"])
        #expect(
            problems([line("GPRMC,,A,1000.0000,N,03000.0000,W,3,90,181226,,,A")]) == [
                "line 1: RMC date without a valid time"
            ])
        #expect(
            problems([line("GPRMC,120000,V,1000.0000,N,03000.0000,W,,,181226,,,N")]) == ["line 1: time not anonymized"])
        #expect(problems([line("GPZDA,,01,06,2026,00,00")]) == ["line 1: ZDA date without a valid time"])
        #expect(problems([line("IIMWV,045.0,R,12.5,N,A", tag: "c:1e30")]) == ["line 1: tag block time not anonymized"])
        #expect(problems([line("GPZDA,120005.00,01,01,2000,02,00")]) == ["line 1: ZDA time zone"])
        #expect(
            problems([line("AIVDM,1,1,,A,13aEOK?P00PD2wVMdLDRhgvL289?,0", start: "!")]) == [
                "line 1: a sentence the parser doesn't read (AIVDM)"
            ])
        #expect(problems([line("GPTXT,01,01,02,BOAT")]) == ["line 1: a sentence the parser doesn't read (GPTXT)"])
        #expect(problems(["$IIMTW,24.6,C"]) == ["line 1: no checksum"])
        #expect(problems(["garbage"]) == ["line 1: not a valid NMEA sentence"])
        #expect(problems([]) == ["empty log"])
        #expect(problems([fine, fine.replacingOccurrences(of: "1000.0000", with: "5000.0000")]).count == 1)
    }

    @Test func theCheckCatchesWhatGivesASignalKLogAway() {
        func problems(_ lines: [String]) -> [String] {
            InstrumentLogCheck.problems(in: lines.joined(separator: "\n"), format: .signalK)
        }
        let me = InstrumentLogAnonymizer.selfContext
        let fine =
            #"{"context":"\#(me)","updates":[{"$source":"source0","timestamp":"2000-01-01T12:00:00.000Z","values":[{"path":"navigation.position","value":{"latitude":10,"longitude":-30}}]}]}"#
        #expect(problems([fine]) == [])
        #expect(
            problems([fine.replacingOccurrences(of: "\"latitude\":10", with: "\"latitude\":50")]) == [
                "line 1: position not near the fake origin"
            ])
        #expect(
            problems([fine.replacingOccurrences(of: "2000-01-01", with: "2026-06-01")]) == [
                "line 1: update time not anonymized"
            ])
        #expect(
            problems([fine.replacingOccurrences(of: me, with: "vessels.urn:mrn:imo:mmsi:123456789")]) == [
                "line 1: context not the fake boat"
            ])
        #expect(
            problems([fine.replacingOccurrences(of: "source0", with: "can0.115")]) == ["line 1: source not generic"])
        #expect(
            problems([fine.replacingOccurrences(of: "source0", with: "source123456789")]) == [
                "line 1: source not generic"
            ])
        #expect(
            problems([
                fine.replacingOccurrences(
                    of: "\"longitude\":-30", with: "\"longitude\":-30,\"vesselName\":\"MY-VESSEL\"")
            ])
                == ["line 1: a navigation.position value not as the anonymizer writes it"])
        #expect(
            problems([fine.replacingOccurrences(of: "12:00:00.000Z", with: "14:00:00.000+02:00")])
                == ["line 1: update time not anonymized"])
        #expect(
            problems([
                #"{"context":"\#(me)","updates":[{"$source":"source0","values":[{"path":"navigation.headingTrue","value":[1,"MY-VESSEL"]}]}]}"#
            ])
            .first?.hasPrefix("line 1: a path or value") == true)
        #expect(
            problems([#"{"name":"signalk-server","version":"MY-VESSEL","self":"\#(me)","roles":["master","main"]}"#])
                == ["line 1: hello version not a version number"])
        #expect(
            problems([fine.replacingOccurrences(of: "navigation.position", with: "electrical.batteries.house.voltage")])
                == ["line 1: a path or value the parser doesn't read (electrical.batteries.house.voltage)"])
        #expect(
            problems([
                #"{"context":"\#(me)","updates":[{"$source":"source0","values":[{"path":"propulsion.port.revolutions","value":25}]}]}"#
            ])
                == ["line 1: engine name not generic"])
        #expect(
            problems([
                #"{"context":"\#(me)","updates":[{"$source":"source0","values":[{"path":"navigation.magneticVariation","value":0.1}]}]}"#
            ])
                == ["line 1: magnetic variation not 0"])
        #expect(
            problems([#"{"name":"My Boat","version":"2.0.0","self":"\#(me)"}"#]) == ["line 1: hello name not generic"])
        #expect(problems([#"{"context":"\#(me)","updates":[],"meta":{}}"#]) == ["line 1: unexpected delta fields"])
        #expect(problems(["[1]"]) == ["line 1: not a JSON object"])
    }

    @Test func theAnonymizersOutputPassesItsCheckForTheTestLogs() throws {
        for (name, format) in [
            ("nmea-instrument-bus.nmea", InstrumentLogAnonymizer.Format.nmea), ("nmea-gateway.nmea", .nmea),
            ("stream.signalk.ndjson", .signalK),
        ] {
            let text = String(decoding: try Fixtures.data(name), as: UTF8.self)
            let anonymized = InstrumentLogAnonymizer().anonymize(text, format: format)
            #expect(InstrumentLogCheck.problems(in: anonymized, format: format) == [], "\(name)")
            #expect(!anonymized.isEmpty)
        }
        #expect(InstrumentLogAnonymizer.format(ofFileNamed: "log.nmea") == .nmea)
        #expect(InstrumentLogAnonymizer.format(ofFileNamed: "x.signalk.ndjson") == .signalK)
        #expect(InstrumentLogAnonymizer.format(ofFileNamed: "x.ndjson") == nil)
    }

    @Test func civilDatesRoundTrip() {
        for days in [-1, 0, 10_957, 11_016, 20_605, 2_932_896] {
            let (year, month, day) = CivilDate.date(days: days)
            #expect(CivilDate.seconds(year: year, month: month, day: day) == Double(days) * 86_400)
        }
        let start = CivilDate.date(days: 10_957)
        #expect(start.year == 2000 && start.month == 1 && start.day == 1)
    }
}
