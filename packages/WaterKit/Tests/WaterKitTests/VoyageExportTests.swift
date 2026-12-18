import Foundation
import Testing

@testable import WaterKit

#if canImport(FoundationXML)
    import FoundationXML
#endif

/// Voyage export (#122): the log as CSV and the voyage as GPX. Synthetic positions near
/// 10°N 30°W; times are Unix seconds.
@Suite struct VoyageExportTests {
    private let t0 = 20_000 * 86_400.0

    @Test func theCSVHasAHeaderAndOneSIRowPerEntryOldestFirst() {
        let hourly = VoyageLogEntry(
            time: t0 + 3600, position: position(t0 + 3590, lat: 10, lon: -30.5),
            fields: VoyageLogFields(barometer: 101_250, course: 45, speed: 2.5), kind: .hourly)
        let spoken = VoyageLogEntry(
            time: t0, text: "Wind backing", transcript: "wind fifteen knots",
            fields: VoyageLogFields(
                windSpeed: 7.72, windBeaufort: 4, windDirection: 225, sails: "main and jib", reefs: 1,
                engineOn: false, seaState: .moderate),
            unconfirmed: [.windSpeed, .reefs])
        let rows = VoyageExport.csv([hourly, spoken]).components(separatedBy: "\r\n")
        #expect(rows.count == 4)
        #expect(rows[0] == VoyageExport.csvColumns.joined(separator: ","))
        #expect(rows[1] == "2024-10-04T00:00:00.000Z,,,,Wind backing,wind fifteen knots,7.72,4,225,,main and jib,1,off,,,4,reefs windSpeed")
        #expect(rows[2] == "2024-10-04T01:00:00.000Z,10,-30.5,hourly,,,,,,101250,,,,45,2.5,,")
        #expect(rows[3] == "")
        #expect(rows.allSatisfy { $0.isEmpty || $0.split(separator: ",", omittingEmptySubsequences: false).count == 17 })
    }

    @Test func csvTextIsQuotedAndCannotRunAsAFormula() {
        let entry = VoyageLogEntry(time: t0, text: "Reefed, \"early\"\nsecond line")
        let row = VoyageExport.csv([entry]).components(separatedBy: "\r\n").dropFirst().joined(separator: "\r\n")
        #expect(row.contains(",\"Reefed, \"\"early\"\"\nsecond line\","))
        // Review of #395: a comma followed by a combining mark is one Character, still a comma.
        #expect(VoyageExport.quoted("a,\u{301}b") == "\"a,\u{301}b\"")
        #expect(VoyageExport.quoted("caf\u{E9}") == "caf\u{E9}")
        // Re-check of #395: a quote followed by a combining mark is doubled too.
        #expect(Array(VoyageExport.quoted("a\"\u{301}b").unicodeScalars) == Array("\"a\"\"\u{301}b\"".unicodeScalars))
        #expect(VoyageExport.text("=HYPERLINK(\"x\")") == "'=HYPERLINK(\"x\")")
        #expect(VoyageExport.text("+1") == "'+1")
        #expect(VoyageExport.text("-1") == "'-1")
        #expect(VoyageExport.text("@SUM(A1)") == "'@SUM(A1)")
        #expect(VoyageExport.text("Main and jib") == "Main and jib")
        let sails = VoyageLogEntry(time: t0, fields: VoyageLogFields(sails: "=cmd"))
        #expect(VoyageExport.csv([sails]).contains(",'=cmd,"))
    }

    @Test func theGPXHasLogWaypointsAndATrackPerLegSplitAtGaps() throws {
        let first = VoyageStats.Leg(
            leg: leg(start: t0, end: t0 + 600),
            track: [
                point(t0, lat: 10, lon: -30), point(t0 + 8, lat: 10.0001, lon: -30),
                point(t0 + 300, lat: 10.01, lon: -30, gap: VoyageGap(start: t0 + 16, end: t0 + 290)),
            ])
        let second = VoyageStats.Leg(
            leg: leg(start: t0 + 7200, end: nil), track: [point(t0 + 7200, lat: 10.1, lon: -30)])
        let log = [
            VoyageLogEntry(time: t0 + 60, position: position(t0 + 8, lat: 10.0001, lon: -30), kind: .reef),
            VoyageLogEntry(time: t0 + 120, position: position(t0 + 8, lat: 10.0001, lon: -30), text: "Dolphins <3\nmore"),
            VoyageLogEntry(time: t0 + 180, text: "No position"),
        ]
        let xml = VoyageExport.gpx(name: "Bay & back", legs: [first, second], log: log)
        let parsed = try GPXParse(Data(xml.utf8))
        #expect(parsed.rootName == "gpx")
        #expect(parsed.texts("name") == ["Bay & back", "Reefed", "Dolphins <3", "Leg 1", "Leg 2"])
        #expect(parsed.texts("desc") == ["Dolphins <3\nmore"])
        #expect(parsed.count("wpt") == 2)
        #expect(parsed.count("trk") == 2)
        #expect(parsed.segments.map(\.count) == [2, 1, 1])
        #expect(parsed.texts("time").first == "2024-10-04T00:00:00.000Z")
        #expect(parsed.texts("speed", namespace: GPXWriter.trackPointExtensionNamespace).first == "2.5")
    }

    @Test func anEmptyVoyageIsStillAValidGPXFile() throws {
        let parsed = try GPXParse(Data(VoyageExport.gpx(name: "Empty", legs: [], log: []).utf8))
        #expect(parsed.rootName == "gpx")
        #expect(parsed.count("trk") == 0)
        #expect(parsed.count("time") == 0)
        #expect(VoyageExport.csv([]) == VoyageExport.csvColumns.joined(separator: ",") + "\r\n")
    }

    private func position(_ time: Double, lat: Double, lon: Double) -> VoyagePosition {
        VoyagePosition(timestamp: time, latitude: lat, longitude: lon, horizontalAccuracy: 5, speed: 2.5, course: 0)
    }

    private func point(_ time: Double, lat: Double, lon: Double, gap: VoyageGap? = nil) -> VoyageTrackPoint {
        VoyageTrackPoint(position: position(time, lat: lat, lon: lon), gapBefore: gap)
    }

    private func leg(start: Double, end: Double?) -> VoyageLeg {
        VoyageLeg(id: UUID(), startedAt: start, endedAt: end, endingGap: nil)
    }
}
