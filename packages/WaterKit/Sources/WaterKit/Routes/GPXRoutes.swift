import Foundation

#if canImport(FoundationXML)
    import FoundationXML
#endif

/// Routes and waypoints read from a GPX file (docs/formats.md, "GPX routes").
public struct GPXRoutes: Sendable, Hashable {
    /// Each `<rte>`, with its points as new waypoints.
    public struct ImportedRoute: Sendable, Hashable {
        /// The route's name, cleaned to plain text; empty when the file has none.
        public var name: String
        public var waypoints: [Waypoint]
    }

    public var routes: [ImportedRoute]
    /// Each top-level `<wpt>`, as a new waypoint.
    public var waypoints: [Waypoint]

    public var isEmpty: Bool { routes.isEmpty && waypoints.isEmpty }
}

/// Reads routes (`<rte>`, `<rtept>`) and waypoints (`<wpt>`) from GPX 1.0 or 1.1.
///
/// The file is untrusted input. Only positions and plain-text names are read; every other
/// element, extensions included, is ignored. A document type declaration (and so any entity)
/// is refused before parsing, and so are files over `maximumBytes` or `maximumPoints`. A
/// point with a missing or invalid position fails the whole import rather than leaving a
/// route with a point quietly dropped.
public enum GPXRouteReader {
    public static let maximumBytes = 10 * 1024 * 1024
    public static let maximumPoints = 10_000

    public enum Failure: Error, Sendable, Hashable {
        case tooLarge
        /// Not UTF-8, or a declaration naming another encoding.
        case encoding
        case documentType
        /// Not well-formed XML, or the root is not `gpx`.
        case notGPX
        case tooManyPoints
        /// A route point or waypoint without a valid latitude and longitude.
        case invalidPosition
        /// No routes and no waypoints.
        case empty
    }

    static let namespaces: Set<String> = ["http://www.topografix.com/GPX/1/1", "http://www.topografix.com/GPX/1/0"]

    public static func read(_ data: Data) throws(Failure) -> GPXRoutes {
        guard data.count <= maximumBytes else { throw .tooLarge }
        if let failure = encodingFailure(data) { throw failure }
        if containsDocumentType(data) { throw .documentType }
        let reader = Reader()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldReportNamespacePrefixes = false
        parser.shouldResolveExternalEntities = false
        parser.delegate = reader
        let parsed = parser.parse()
        if let failure = reader.failure { throw failure }
        // FoundationXML on Linux can finish a malformed document without `parse()` failing:
        // any reported error, or an element left open, refuses it too.
        guard parsed, parser.parserError == nil, !reader.sawError, reader.sawRoot, reader.isClosed else {
            throw .notGPX
        }
        let result = GPXRoutes(routes: reader.routes, waypoints: reader.waypoints)
        guard !result.isEmpty else { throw .empty }
        return result
    }

    /// Whether `data` declares a document type, which could define entities: a `<!DOCTYPE`
    /// (any case) in the prolog, before the root element, where XML allows one. Comments and
    /// processing instructions there are skipped; the same text later (in a name, a comment or
    /// CDATA) is only text. Call it only on data `encodingFailure` accepts.
    static func containsDocumentType(_ data: Data) -> Bool {
        let bytes = [UInt8](data)
        var index = bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
        func hasPrefix(_ text: String, at offset: Int, ignoringCase: Bool = false) -> Bool {
            let marker = Array(text.utf8)
            guard offset + marker.count <= bytes.count else { return false }
            for (position, expected) in marker.enumerated() {
                let byte = bytes[offset + position]
                let folded = ignoringCase && (0x61...0x7A).contains(byte) ? byte - 0x20 : byte
                if folded != expected { return false }
            }
            return true
        }
        func skip(past terminator: String, from offset: Int) -> Int? {
            var position = offset
            while position < bytes.count {
                if hasPrefix(terminator, at: position) { return position + terminator.utf8.count }
                position += 1
            }
            return nil
        }
        while index < bytes.count {
            switch bytes[index] {
            case 0x20, 0x09, 0x0A, 0x0D:
                index += 1
            case UInt8(ascii: "<"):
                if hasPrefix("<!--", at: index) {
                    guard let next = skip(past: "-->", from: index + 4) else { return false }
                    index = next
                } else if hasPrefix("<?", at: index) {
                    guard let next = skip(past: "?>", from: index + 2) else { return false }
                    index = next
                } else {
                    // The root element (or something the parser refuses) ends the prolog.
                    return hasPrefix("<!DOCTYPE", at: index, ignoringCase: true)
                }
            default:
                // Not XML: the parser refuses it.
                return false
            }
        }
        return false
    }

    /// Why `data` is not plain UTF-8 XML, if it is not. Only UTF-8 is read, so the prolog check
    /// above sees the same characters the parser does: no NUL bytes (which UTF-16 and UTF-32
    /// put in every ASCII character, and XML forbids), valid UTF-8, and an XML declaration
    /// naming no encoding but UTF-8 (or its subset US-ASCII).
    static func encodingFailure(_ data: Data) -> Failure? {
        guard !data.contains(0), let text = String(data: data, encoding: .utf8) else { return .encoding }
        let body = text.hasPrefix("\u{FEFF}") ? text.dropFirst() : Substring(text)
        // The XML declaration is `<?xml` and white space; `<?xml-stylesheet …?>` is not one.
        guard body.hasPrefix("<?xml"), body.dropFirst(5).first?.isXMLSpace == true,
            let end = body.range(of: "?>")
        else { return nil }
        let declaration = body[..<end.lowerBound]
        // `encoding` as a pseudo-attribute: after white space, then `=` with optional white space.
        var search = declaration.startIndex
        while let found = declaration.range(of: "encoding", range: search..<declaration.endIndex) {
            search = found.upperBound
            guard found.lowerBound > declaration.startIndex,
                declaration[declaration.index(before: found.lowerBound)].isXMLSpace
            else { continue }
            var rest = declaration[found.upperBound...].drop { $0.isXMLSpace }
            guard rest.first == "=" else { continue }
            rest = rest.dropFirst().drop { $0.isXMLSpace }
            guard let quote = rest.first, quote == "\"" || quote == "'" else { return .encoding }
            let value = rest.dropFirst().prefix { $0 != quote }.lowercased()
            return ["utf-8", "utf8", "us-ascii", "ascii"].contains(value) ? nil : .encoding
        }
        return nil
    }

    /// A coordinate attribute: a plain decimal number in `range`, else nil.
    static func coordinate(_ text: String?, within range: ClosedRange<Double>) -> Double? {
        guard let text = text?.trimmingCharacters(in: .whitespaces), !text.isEmpty,
            text.unicodeScalars.allSatisfy({ "+-.0123456789eE".unicodeScalars.contains($0) }),
            let value = Double(text), value.isFinite, range.contains(value)
        else { return nil }
        return value
    }

    private final class Reader: NSObject, XMLParserDelegate {
        var routes: [GPXRoutes.ImportedRoute] = []
        var waypoints: [Waypoint] = []
        var failure: Failure?
        var sawRoot = false
        var sawError = false
        /// Every element opened was closed.
        var isClosed: Bool { stack.isEmpty }

        private enum Element {
            case route
            case routePoint
            case waypoint
            case name
            case other
        }

        /// The open elements, outermost first.
        private var stack: [Element] = []
        private var points = 0
        private var currentRoute: GPXRoutes.ImportedRoute?
        private var currentPoint: Waypoint?
        private var name: String?

        func parser(
            _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName: String?,
            attributes: [String: String] = [:]
        ) {
            guard failure == nil else { return }
            let isGPX = namespaceURI.map { GPXRouteReader.namespaces.contains($0) } ?? false
            if stack.isEmpty {
                guard isGPX, elementName == "gpx" else { return stop(parser, .notGPX) }
                sawRoot = true
                stack.append(.other)
                return
            }
            let parent = stack.last
            let element: Element
            switch (isGPX ? elementName : "", parent) {
            case ("rte", _) where stack.count == 1:
                currentRoute = GPXRoutes.ImportedRoute(name: "", waypoints: [])
                element = .route
            case ("rtept", .route?),
                ("wpt", _) where elementName == "rtept" || stack.count == 1:
                points += 1
                guard points <= GPXRouteReader.maximumPoints else { return stop(parser, .tooManyPoints) }
                guard let latitude = GPXRouteReader.coordinate(attributes["lat"], within: -90...90),
                    let longitude = GPXRouteReader.coordinate(attributes["lon"], within: -180...180)
                else { return stop(parser, .invalidPosition) }
                currentPoint = Waypoint(name: "", latitude: latitude, longitude: longitude)
                element = elementName == "wpt" ? .waypoint : .routePoint
            case ("name", .route?), ("name", .routePoint?), ("name", .waypoint?):
                name = ""
                element = .name
            default:
                element = .other
            }
            stack.append(element)
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard failure == nil, stack.last == .name, var text = name else { return }
            // Names are cut later; keep the text bounded however much the file holds.
            if text.count < Waypoint.maximumNameLength * 4 { text += string }
            name = text
        }

        /// CDATA is text too. FoundationXML on Linux reports it only here.
        func parser(_ parser: XMLParser, foundCDATA cdataBlock: Data) {
            self.parser(parser, foundCharacters: String(decoding: cdataBlock, as: UTF8.self))
        }

        func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
            sawError = true
        }

        func parser(_ parser: XMLParser, validationErrorOccurred validationError: Error) {
            sawError = true
        }

        func parser(
            _ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?
        ) {
            guard failure == nil, let element = stack.popLast() else { return }
            switch element {
            case .name:
                let text = Waypoint.cleanName(name ?? "")
                name = nil
                switch stack.last {
                case .route?: currentRoute?.name = text
                case .routePoint?, .waypoint?: currentPoint?.name = text
                default: break
                }
            case .routePoint:
                if let currentPoint { currentRoute?.waypoints.append(currentPoint) }
                currentPoint = nil
            case .waypoint:
                if let currentPoint { waypoints.append(currentPoint) }
                currentPoint = nil
            case .route:
                if let currentRoute, !currentRoute.waypoints.isEmpty { routes.append(currentRoute) }
                currentRoute = nil
            case .other:
                break
            }
        }

        // The prolog check refuses any document type before parsing; should one still reach
        // the parser, its first entity declaration stops it.
        func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) {
            stop(parser, .documentType)
        }

        func parser(
            _ parser: XMLParser, foundExternalEntityDeclarationWithName name: String, publicID: String?,
            systemID: String?
        ) {
            stop(parser, .documentType)
        }

        private func stop(_ parser: XMLParser, _ failure: Failure) {
            self.failure = failure
            parser.abortParsing()
        }
    }
}

extension Character {
    /// XML's white space: space, tab, line feed, carriage return.
    fileprivate var isXMLSpace: Bool { self == " " || self == "\t" || self == "\n" || self == "\r" || self == "\r\n" }
}

/// Writes a route as GPX 1.1 for other apps (docs/formats.md, "GPX routes").
public enum GPXRouteWriter {
    /// One `<rte>` with the route's name and a `<rtept>` per waypoint, in order.
    public static func string(name: String, waypoints: [Waypoint], creator: String = "MadeGood") -> String {
        let name = GPXWriter.escape(Waypoint.cleanName(name))
        var xml = """
            <?xml version="1.0" encoding="UTF-8"?>
            <gpx version="1.1" creator="\(GPXWriter.escape(creator))" \
            xmlns="\(GPXWriter.gpxNamespace)" \
            xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" \
            xsi:schemaLocation="\(GPXWriter.gpxNamespace) \(GPXWriter.gpxSchemaLocation)">

            """
        if !name.isEmpty { xml += "  <metadata>\n    <name>\(name)</name>\n  </metadata>\n" }
        xml += "  <rte>\n"
        if !name.isEmpty { xml += "    <name>\(name)</name>\n" }
        for waypoint in waypoints where waypoint.isValid {
            xml += "    <rtept lat=\"\(DecimalText.fixed(waypoint.latitude, digits: 7, trimZeros: true))\""
            xml += " lon=\"\(GPXWriter.longitudeText(waypoint.longitude))\">"
            let pointName = GPXWriter.escape(Waypoint.cleanName(waypoint.name))
            if !pointName.isEmpty { xml += "<name>\(pointName)</name>" }
            xml += "</rtept>\n"
        }
        xml += "  </rte>\n</gpx>\n"
        return xml
    }

    /// `route` with its waypoints from `waypoints`, as UTF-8 data.
    public static func data(for route: Route, waypoints: [Waypoint]) throws(Route.Problem) -> Data {
        Data(string(name: route.name, waypoints: try route.resolved(in: waypoints)).utf8)
    }
}
