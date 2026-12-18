#if MADEGOOD_VOYAGES
    import PDFKit
    import WaterKit
    import XCTest

    @testable import MadeGood

    /// The voyage log PDF (#122): the stats, then every entry, on as many pages as it takes.
    /// Synthetic positions near 10°N 30°W.
    @MainActor
    final class VoyageLogPDFTests: XCTestCase {
        private let t0 = 20_000 * 86_400.0
        private let display = LiveDisplay.standard(for: .sailing)
        private let utc = TimeZone(identifier: "UTC")!

        func testTheTextHasTheSummaryAndEachEntry() throws {
            let voyage = try makeVoyage(
                legs: [(t0, t0 + 3600)],
                entries: [
                    entry(
                        t0 + 600, kind: .engineOn, position: (10.5, -30.25),
                        fields: #""engineOn":true,"barometer":101200"#),
                    entry(t0 + 1200, text: "Dolphins off the bow", transcript: "dolphins off the bow"),
                ])
            let legs = voyage.legs.map { VoyageStats.Leg(leg: $0, track: []) }
            let stats = VoyageStats(legs: legs, log: voyage.log, now: t0, utcOffset: { _ in 0 })
            let text = VoyageLogPDF.text(voyage: voyage, stats: stats, display: display, timeZone: utc).string
            XCTAssertTrue(text.hasPrefix("Bay run\n"), text)
            XCTAssertTrue(text.contains("Summary\n"))
            XCTAssertTrue(text.contains("Time under way\t1 h\nUnder sail\t10 min\nUnder engine\t50 min\n"), text)
            XCTAssertTrue(text.contains("— Engine on\n10°30.000′N 030°15.000′W\n1012 hPa\n"), text)
            XCTAssertFalse(text.contains("Engine on ·"), "the engine entry's title already says it")
            XCTAssertTrue(text.contains("Dolphins off the bow\nSpoken: “dolphins off the bow”\n"), text)

            // The rendered file, to look at in the test results.
            let pdf = VoyageLogPDF.data(voyage: voyage, stats: stats, display: display, timeZone: utc)
            let attachment = XCTAttachment(data: pdf, uniformTypeIdentifier: "com.adobe.pdf")
            attachment.name = "voyage log.pdf"
            attachment.lifetime = .keepAlways
            add(attachment)
        }

        func testPositionsAreDegreesAndDecimalMinutes() {
            func text(_ lat: Double, _ lon: Double) -> String? {
                VoyageLogPDF.position(
                    VoyagePosition(
                        timestamp: 0, latitude: lat, longitude: lon, horizontalAccuracy: 5, speed: nil, course: nil))
            }
            XCTAssertEqual(text(10, -30.5), "10°00.000′N 030°30.000′W")
            XCTAssertEqual(text(-9.999_999_9, 179.999_999_9), "10°00.000′S 180°00.000′E")
            XCTAssertEqual(text(0.016_75, 5.1), "00°01.005′N 005°06.000′E")
            // Review of #395: a position off the globe trapped converting to Int.
            XCTAssertNil(text(1e20, 0))
            XCTAssertNil(text(0, -1e300))
        }

        /// Review of #395: an entry with a damaged position exports without it.
        func testAnEntryWithAPositionOffTheGlobeExportsWithoutIt() throws {
            let voyage = try makeVoyage(entries: [entry(t0, position: (1e20, 0), text: "Damaged")])
            let stats = VoyageStats(legs: [], log: voyage.log, now: t0, utcOffset: { _ in 0 })
            let text = VoyageLogPDF.text(voyage: voyage, stats: stats, display: display, timeZone: utc).string
            XCTAssertTrue(text.contains("Damaged"))
            XCTAssertFalse(text.contains("′N"))
        }

        /// Review of #395: pages stopped at 2000, dropping the rest of a long log.
        func testEveryLineIsPlacedHoweverManyPagesItTakes() {
            let lines = (0..<2100).map { "Line \($0)" }.joined(separator: "\n")
            let text = NSAttributedString(string: lines, attributes: [.font: UIFont.systemFont(ofSize: 10)])
            let (_, layout, containers) = VoyageLogPDF.pages(text, body: CGSize(width: 200, height: 14))
            XCTAssertGreaterThan(containers.count, 2000)
            XCTAssertEqual(NSMaxRange(layout.glyphRange(for: containers[containers.count - 1])), layout.numberOfGlyphs)
            let empty = VoyageLogPDF.pages(NSAttributedString(), body: CGSize(width: 200, height: 14))
            XCTAssertEqual(empty.2.count, 1)
        }

        func testALongLogRunsOntoMorePagesWithEveryEntry() throws {
            let entries = (0..<120).map { entry(t0 + Double($0) * 600, text: "Entry number \($0)") }
            let voyage = try makeVoyage(entries: entries)
            let stats = VoyageStats(legs: [], log: voyage.log, now: t0, utcOffset: { _ in 0 })
            let data = VoyageLogPDF.data(
                voyage: voyage, stats: stats, display: display, timeZone: utc,
                pageSize: CGSize(width: 595.2, height: 841.8))
            XCTAssertEqual(data.prefix(4), Data("%PDF".utf8))
            let document = try XCTUnwrap(PDFDocument(data: data))
            XCTAssertGreaterThan(document.pageCount, 1)
            let text = (0..<document.pageCount).compactMap { document.page(at: $0)?.string }.joined(separator: "\n")
            for index in [0, 59, 119] {
                XCTAssertTrue(text.contains("Entry number \(index)"), "entry \(index) is missing")
            }
            XCTAssertTrue(text.contains("Page \(document.pageCount) of \(document.pageCount)"))
        }

        /// A voyage with `entries`, decoded the way the library reads one.
        private func makeVoyage(legs: [(Double, Double)] = [], entries: [String]) throws -> Voyage {
            let legs = legs.map { #"{"id":"\#(UUID().uuidString)","startedAt":\#($0.0),"endedAt":\#($0.1)}"# }
            let json =
                #"{"id":"\#(UUID().uuidString)","name":"Bay run","legs":[\#(legs.joined(separator: ","))],"log":[\#(entries.joined(separator: ","))]}"#
            return try JSONDecoder().decode(Voyage.self, from: Data(json.utf8))
        }

        private func entry(
            _ time: Double, kind: VoyageLogKind? = nil, position: (Double, Double)? = nil, text: String = "",
            transcript: String? = nil, fields: String = ""
        ) -> String {
            var parts = [#""id":"\#(UUID().uuidString)""#, #""time":\#(time)"#, #""fields":{\#(fields)}"#]
            parts.append(#""text":\#(quoted(text))"#)
            if let transcript { parts.append(#""transcript":\#(quoted(transcript))"#) }
            if let kind { parts.append(#""kind":"\#(kind.rawValue)""#) }
            if let (lat, lon) = position {
                parts.append(
                    #""position":{"timestamp":\#(time),"latitude":\#(lat),"longitude":\#(lon),"horizontalAccuracy":5}"#)
            }
            return "{" + parts.joined(separator: ",") + "}"
        }

        private func quoted(_ text: String) -> String {
            String(decoding: try! JSONEncoder().encode(text), as: UTF8.self)
        }
    }
#endif
