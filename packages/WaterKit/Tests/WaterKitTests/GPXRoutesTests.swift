import Foundation
import Testing

@testable import WaterKit

@Suite struct GPXRoutesTests {
    private func gpx(_ body: String, namespace: String = "http://www.topografix.com/GPX/1/1") -> Data {
        Data(
            """
            <?xml version="1.0" encoding="UTF-8"?>
            <gpx version="1.1" creator="Test" xmlns="\(namespace)">
            \(body)
            </gpx>
            """.utf8)
    }

    @Test func aRouteRoundTrips() throws {
        let points = [
            Waypoint(name: "Start & <finish>", latitude: 10.123_456_7, longitude: -30.000_000_1),
            Waypoint(name: "", latitude: -0.5, longitude: 179.999_999_99),
            Waypoint(name: "Ö \"quoted\" 'mark'", latitude: 89.9, longitude: -180),
        ]
        let date = Date(timeIntervalSince1970: 0)
        let route = Route(name: "Passage <1>", waypointIDs: points.map(\.id), created: date)
        let data = try GPXRouteWriter.data(for: route, waypoints: points)
        let text = try #require(String(data: data, encoding: .utf8))
        #expect(text.contains("<name>Passage &lt;1&gt;</name>"))
        #expect(text.contains("<rtept lat=\"10.1234567\" lon=\"-30.0000001\"><name>Start &amp; &lt;finish&gt;</name>"))
        // 179.99999999 rounds to 180, written as -180 (the same meridian).
        #expect(text.contains("<rtept lat=\"-0.5\" lon=\"-180\"></rtept>"))

        let read = try GPXRouteReader.read(data)
        #expect(read.waypoints.isEmpty)
        let imported = try #require(read.routes.first)
        #expect(read.routes.count == 1)
        #expect(imported.name == "Passage <1>")
        #expect(imported.waypoints.map(\.name) == points.map(\.name))
        for (back, original) in zip(imported.waypoints, points) {
            #expect(abs(back.latitude - original.latitude) < 1e-7)
            #expect(abs(GPSFilter.signedDifference(from: back.longitude, to: original.longitude)) < 1e-7)
            #expect(back.arrivalRadius == Waypoint.defaultArrivalRadius)
            // Imports get new IDs: the file carries none.
            #expect(back.id != original.id)
        }
        #expect(throws: Route.Problem.missingWaypoint(points[0].id)) {
            try GPXRouteWriter.data(for: route, waypoints: [])
        }
    }

    @Test func readsRoutesAndWaypointsAndIgnoresEverythingElse() throws {
        let data = gpx(
            """
            <metadata><name>File</name></metadata>
            <wpt lat="1" lon="2"><name> Fuel dock </name><desc>ignored</desc><extensions><x>9</x></extensions></wpt>
            <rte>
              <name>Harbor <![CDATA[run]]></name>
              <desc>Not a name</desc>
              <rtept lat="1.5" lon="2.5"><name>Entrance</name><extensions><name>Not this</name></extensions></rtept>
              <rtept lat="+1.6" lon="2.6e0"/>
              <extensions><rtept lat="0" lon="0"/></extensions>
            </rte>
            <rte><name>Empty</name></rte>
            <trk><name>Track</name><trkseg><trkpt lat="5" lon="5"/></trkseg></trk>
            <rtept lat="7" lon="7"/>
            """, namespace: "http://www.topografix.com/GPX/1/0")
        let read = try GPXRouteReader.read(data)
        #expect(read.waypoints.map(\.name) == ["Fuel dock"])
        #expect(read.waypoints.first?.latitude == 1 && read.waypoints.first?.longitude == 2)
        // An empty route is left out; the track and stray points are not routes.
        #expect(read.routes.count == 1)
        let route = try #require(read.routes.first)
        #expect(route.name == "Harbor run")
        #expect(route.waypoints.map(\.name) == ["Entrance", ""])
        #expect(route.waypoints.map(\.latitude) == [1.5, 1.6])
        #expect(route.waypoints.map(\.longitude) == [2.5, 2.6])
    }

    @Test func aDocumentTypeIsRefusedBeforeParsing() {
        let bomb = Data(
            """
            <?xml version="1.0"?>
            <!doctype gpx [<!ENTITY a "aaaaaaaaaa"><!ENTITY b "&a;&a;&a;&a;&a;&a;&a;&a;&a;&a;">]>
            <gpx xmlns="http://www.topografix.com/GPX/1/1"><wpt lat="1" lon="1"><name>&b;</name></wpt></gpx>
            """.utf8)
        #expect(throws: GPXRouteReader.Failure.documentType) { try GPXRouteReader.read(bomb) }
        #expect(GPXRouteReader.containsDocumentType(Data("<!DocType x>".utf8)))
        #expect(!GPXRouteReader.containsDocumentType(Data("<!-- doctype -->".utf8)))
        // After a byte order mark, comments and processing instructions, still in the prolog.
        let late = Data(
            "\u{FEFF}<?xml version=\"1.0\"?>\n<!-- <gpx> --><?pi <x> ?>\n<!DOCTYPE gpx><gpx/>".utf8)
        #expect(GPXRouteReader.containsDocumentType(late))
        #expect(throws: GPXRouteReader.Failure.documentType) { try GPXRouteReader.read(late) }
    }

    /// Review of #382: the prolog check reads bytes, so the parser must see the same bytes as
    /// UTF-8. A UTF-16 file (whose every ASCII character carries a NUL) or a declaration naming
    /// another encoding is refused before parsing.
    @Test func onlyUTF8IsRead() throws {
        let document = """
            <?xml version="1.0"?><!DOCTYPE gpx [<!ENTITY a "x">]>
            <gpx xmlns="http://www.topografix.com/GPX/1/1"><wpt lat="1" lon="1"><name>&a;</name></wpt></gpx>
            """
        for encoding in [String.Encoding.utf16, .utf16LittleEndian, .utf16BigEndian, .utf32] {
            let data = try #require(document.data(using: encoding))
            #expect(throws: GPXRouteReader.Failure.encoding) { try GPXRouteReader.read(data) }
        }
        for declared in ["UTF-7", "UTF-16", "ISO-8859-1", "ebcdic-cp-us"] {
            let data = Data(
                """
                <?xml version="1.0" encoding="\(declared)"?>
                <gpx xmlns="http://www.topografix.com/GPX/1/1"><wpt lat="1" lon="1"/></gpx>
                """.utf8)
            #expect(throws: GPXRouteReader.Failure.encoding) { try GPXRouteReader.read(data) }
        }
        #expect(throws: GPXRouteReader.Failure.encoding) { try GPXRouteReader.read(Data([0x3C, 0xFF, 0x3E])) }
        for declared in ["UTF-8", "utf-8", "US-ASCII"] {
            let data = Data(
                """
                <?xml version='1.0' encoding = '\(declared)'?>
                <gpx xmlns="http://www.topografix.com/GPX/1/1"><wpt lat="1" lon="1"/></gpx>
                """.utf8)
            #expect((try? GPXRouteReader.read(data))?.waypoints.count == 1)
        }
    }

    /// Re-check of #382: a processing instruction that starts with `xml` is no declaration,
    /// and a declaration may break lines around `=`.
    @Test func readsDeclarationsAsXMLDoes() throws {
        let stylesheet = Data(
            """
            <?xml-stylesheet type="text/xsl" href="encoding.xsl"?>
            <gpx xmlns="http://www.topografix.com/GPX/1/1"><wpt lat="1" lon="1"/></gpx>
            """.utf8)
        #expect(try GPXRouteReader.read(stylesheet).waypoints.count == 1)
        let broken = Data(
            "<?xml version=\"1.0\"\nencoding\n=\n\"UTF-8\"?>\n<gpx xmlns=\"http://www.topografix.com/GPX/1/1\"><wpt lat=\"1\" lon=\"1\"/></gpx>"
                .utf8)
        #expect(try GPXRouteReader.read(broken).waypoints.count == 1)
        let latin = Data(
            "<?xml version=\"1.0\"\r\nencoding = 'latin1'?><gpx xmlns=\"http://www.topografix.com/GPX/1/1\"/>".utf8)
        #expect(throws: GPXRouteReader.Failure.encoding) { try GPXRouteReader.read(latin) }
    }

    /// Review of #382: the same text inside a name is only text.
    @Test func aDocumentTypeMarkerInsideANameIsText() throws {
        let read = try GPXRouteReader.read(
            gpx(#"<rte><name><![CDATA[<!DOCTYPE run>]]></name><rtept lat="1" lon="1"/></rte>"#))
        #expect(read.routes.first?.name == "<!DOCTYPE run>")
    }

    @Test(arguments: [
        #"<wpt lat="91" lon="0"/>"#, #"<wpt lat="0" lon="-180.1"/>"#, #"<wpt lat="nan" lon="0"/>"#,
        #"<wpt lat="0x10" lon="0"/>"#, #"<wpt lon="0"/>"#, #"<wpt lat="" lon="0"/>"#,
        #"<rte><rtept lat="1" lon="1"/><rtept lat="1e400" lon="1"/></rte>"#,
    ])
    func aPointWithoutAValidPositionFailsTheImport(_ body: String) {
        #expect(throws: GPXRouteReader.Failure.invalidPosition) { try GPXRouteReader.read(gpx(body)) }
    }

    @Test func refusesWhatIsNotARouteFile() {
        #expect(throws: GPXRouteReader.Failure.notGPX) { try GPXRouteReader.read(Data("not xml".utf8)) }
        #expect(throws: GPXRouteReader.Failure.notGPX) {
            try GPXRouteReader.read(Data(#"<kml xmlns="http://www.opengis.net/kml/2.2"/>"#.utf8))
        }
        // A gpx root in another namespace.
        #expect(throws: GPXRouteReader.Failure.notGPX) {
            try GPXRouteReader.read(Data(#"<gpx><wpt lat="1" lon="1"/></gpx>"#.utf8))
        }
        #expect(throws: GPXRouteReader.Failure.notGPX) {
            try GPXRouteReader.read(gpx(#"<wpt lat="1" lon="1">"#))
        }
        #expect(throws: GPXRouteReader.Failure.empty) {
            try GPXRouteReader.read(gpx("<trk><trkseg><trkpt lat=\"1\" lon=\"1\"/></trkseg></trk>"))
        }
    }

    @Test func refusesFilesTooLargeOrWithTooManyPoints() {
        let many = String(repeating: #"<wpt lat="1" lon="1"/>"#, count: GPXRouteReader.maximumPoints + 1)
        #expect(throws: GPXRouteReader.Failure.tooManyPoints) { try GPXRouteReader.read(gpx(many)) }
        let enough = String(repeating: #"<wpt lat="1" lon="1"/>"#, count: GPXRouteReader.maximumPoints)
        #expect((try? GPXRouteReader.read(gpx(enough)))?.waypoints.count == GPXRouteReader.maximumPoints)
        let large = Data(count: GPXRouteReader.maximumBytes + 1)
        #expect(throws: GPXRouteReader.Failure.tooLarge) { try GPXRouteReader.read(large) }
    }

    @Test func namesAreCleanedAndBounded() throws {
        let long = String(repeating: "n", count: 100_000)
        let data = gpx(
            """
            <wpt lat="1" lon="1"><name>a\u{202E}b&#10;c</name></wpt>
            <wpt lat="1" lon="1"><name>\(long)</name></wpt>
            """)
        let read = try GPXRouteReader.read(data)
        #expect(read.waypoints.map(\.name) == ["ab c", String(repeating: "n", count: Waypoint.maximumNameLength)])
    }
}
