import Foundation
import Testing

@testable import WaterKit

/// #244: the motion reader parses the version 3 and 4 row by hand. Whatever it reads must
/// match `JSONDecoder` to the bit, and whatever it doesn't read is left to `JSONDecoder`.
@Suite struct MotionRowParserTests {
    private func decoded(_ line: String) -> RawFormat.MotionLine? {
        try? JSONDecoder().decode(RawFormat.MotionLine.self, from: Data(line.utf8))
    }

    private func parsed(_ line: String) -> RawFormat.MotionLine? {
        RawFormat.MotionLine.parseRow(Data(line.utf8))
    }

    /// The fast path either declines or gives exactly what JSONDecoder gives.
    private func expectSameAsDecoder(_ line: String, sourceLocation: SourceLocation = #_sourceLocation) {
        guard let fast = parsed(line) else { return }
        let slow = decoded(line)
        #expect(slow != nil, "read a row JSONDecoder rejects: \(line)", sourceLocation: sourceLocation)
        #expect(
            fast.values.map(\.bitPattern) == slow?.values.map(\.bitPattern), "\(line)",
            sourceLocation: sourceLocation)
    }

    @Test func readsWhatTheWritersWriteExactlyAsJSONDecoder() throws {
        var random = SplitMix64(seed: 244)
        func value(_ scale: Double) -> Double {
            (Double(random.next() % 2_000_001) / 1_000_000 - 1) * scale
        }
        for index in 0..<5_000 {
            let line = RawFormat.MotionLine(
                ts: 1_809_165_600 + Double(index) * 0.01 + value(0.001),
                userAcceleration: Vector3(x: value(20), y: value(2), z: value(0.01)),
                gravity: Vector3(x: value(9.81), y: value(9.81), z: value(9.81)),
                rotationRate: Vector3(x: value(10), y: value(0.001), z: value(1e-5)),
                attitude: Quaternion(x: value(1), y: value(1e-5), z: value(1), w: value(1)))
            for exact in [false, true] {
                for version in [3, 4] {
                    let data = try RawFormat.line(line, exactValues: exact, version: version)
                    let text = String(decoding: data.dropLast(), as: UTF8.self)
                    let fast = try #require(parsed(text), "the writer's own row takes the fast path: \(text)")
                    let slow = try #require(decoded(text))
                    #expect(fast.values.map(\.bitPattern) == slow.values.map(\.bitPattern), "\(text)")
                }
            }
        }
    }

    @Test func numbersInEveryJSONFormMatchJSONDecoder() {
        let numbers = [
            "0", "-0", "0.0", "-0.0", "0e0", "0E+5", "1", "-1", "12345678901234567890", "1809165600.01",
            "0.1", "0.30000000000000004", "1e-05", "1E-5", "2.5e+3", "9.80665", "-9.807", "1.7976931348623157e308",
            "2.2250738585072014e-308", "4.9406564584124654e-324", "1e-400", "1e400", "-1e400", "123.456e-2",
            "0.000001", "100000000000000000000000", "3.141592653589793238462643383279",
            // Around the exact fast path's limits: 2^53, 10^±22, and more digits than 64 bits hold.
            "9007199254740992", "9007199254740993", "-9007199254740993", "1e22", "1e23", "1e-22", "1e-23",
            "0.1e-21", "4.5e22", "123456789012345678", "18446744073709551615", "18446744073709551616",
            "1809165600.0123456789", "0.00000000000000000000001", "0e99999", "-0e-99999", "0.0000e5",
        ]
        for number in numbers {
            let row = "[" + Array(repeating: number, count: 14).joined(separator: ",") + "]"
            expectSameAsDecoder(row)
            // Mixed with ordinary values, and with whitespace JSON allows.
            expectSameAsDecoder("[1809165600.5, \(number),0,0,0,0,-9.807,0,0,0,0,0,0,1]")
            expectSameAsDecoder(" \t[ 1 ,\(number) , 0,0,0,0,0,0,0,0,0,0,0, 1 ] \t")
        }
        // An exponent too long to keep, whose dropped digit a long fraction would otherwise
        // cancel: "0.<99 999 zeros>1e1000000" is about 1e900000, not 1.
        let longFraction = "0." + String(repeating: "0", count: 99_999) + "1e1000000"
        let longRow = "[" + longFraction + ",0,0,0,0,0,0,0,0,0,0,0,0,1]"
        expectSameAsDecoder(longRow)
        #expect(parsed(longRow) == nil)
        // Out of range or subnormal: left to JSONDecoder.
        for number in ["1e400", "-1e400", "1e-400", "4.9406564584124654e-324", "2.2250738585072009e-308"] {
            #expect(parsed("[" + Array(repeating: number, count: 14).joined(separator: ",") + "]") == nil, "\(number)")
        }
    }

    @Test func declinesAnythingButAnArrayOfFourteenJSONNumbers() {
        let ones = Array(repeating: "1", count: 14)
        func row(_ values: [String]) -> String { "[" + values.joined(separator: ",") + "]" }
        var rejected = [
            row(Array(ones.dropLast())),  // 13 values
            row(ones + ["1"]),  // 15 values
            "[" + ones.joined(separator: ",") + ",]",  // trailing comma
            row(ones) + "x",  // trailing text
            row(ones) + "]",
            "{\"ts\":1,\"ax\":0,\"ay\":0,\"az\":0,\"gx\":0,\"gy\":0,\"gz\":0,\"rx\":0,\"ry\":0,\"rz\":0,\"qx\":0,\"qy\":0,\"qz\":0,\"qw\":1}",
            "", " ", "[]", "[", "]", "null",
        ]
        for bad in [
            "01", "1.", ".5", "+1", "1e", "1e+", "--1", "-", "0x1", "NaN", "nan", "Infinity", "-Infinity", "inf",
            "null", "true", "\"1\"", "1 2", "1_0", "١",
        ] {
            var values = ones
            values[5] = bad
            rejected.append(row(values))
        }
        for line in rejected {
            #expect(parsed(line) == nil, "\(line)")
        }
    }

    @Test func theStreamingReaderGivesTheSameSamplesEitherWay() throws {
        let folder = try TempFolder()
        let start = 1_809_165_600.0
        let meta = RawFormat.Meta(
            sessionId: UUID(), sport: .kayak, startedAt: start, endedAt: start + 1,
            device: RawFormat.Device(kind: "watch", model: "Test1,1", os: "watchOS 26.0"),
            app: RawFormat.App(version: "0.0.0", build: "0"), requestedRates: ["motion": 100])
        try RawFormat.encodeMeta(meta).write(to: folder.url.appendingPathComponent(RawFormat.metaFileName))
        // Array rows, an object row (version 2's shape), a bad row and an out-of-range one,
        // which JSONDecoder rejects as before.
        let lines = [
            "[1809165600.01,0.12,-0.3,0.05,0,0,-9.807,0.1,0,-0.2,0,0,0,1]",
            "{\"ax\":0.12,\"ay\":-0.3,\"az\":0.05,\"gx\":0,\"gy\":0,\"gz\":-9.807,\"qw\":1,\"qx\":0,\"qy\":0,\"qz\":0,\"rx\":0.1,\"ry\":0,\"rz\":-0.2,\"ts\":1809165600.02}",
            "[1809165600.03,1e-05,-0.3,0.05,0,0,-9.807,0.1,0,-0.2,0,0,0,1]",
            "[1809165600.04,0.12,-0.3]",
            "[1809165600.05,1e400,-0.3,0.05,0,0,-9.807,0.1,0,-0.2,0,0,0,1]",
        ]
        try Data((lines.joined(separator: "\n") + "\n").utf8)
            .write(to: folder.url.appendingPathComponent("motion.ndjson"))
        var samples: [MotionSample] = []
        let issues = try RawSessionReader.forEachMotion(in: folder.url) { samples.append($0) }
        #expect(samples.map(\.t) == [1_809_165_600.01, 1_809_165_600.02, 1_809_165_600.03])
        #expect(samples.map(\.userAcceleration.x) == [0.12, 0.12, 1e-05])
        #expect(issues.map(\.line) == [4, 5])
    }
}
