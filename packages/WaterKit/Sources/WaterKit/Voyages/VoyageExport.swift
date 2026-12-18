import Foundation

/// A voyage's log as CSV and its track as GPX, for the share sheet (#122, docs/formats.md,
/// "Voyage export"). Both are output only: nothing reads them back.
public enum VoyageExport {
    /// The CSV's columns, in order. Values are SI and times are UTC, as the names say.
    public static let csvColumns = [
        "time_utc", "latitude", "longitude", "kind", "note", "transcript", "wind_speed_m_s", "wind_beaufort",
        "wind_direction_deg_true", "barometer_pa", "sails", "reefs", "engine", "course_deg_true", "speed_m_s",
        "sea_state_douglas", "unconfirmed",
    ]

    /// The log as CSV (RFC 4180, UTF-8, CRLF line ends): a header row, then one row per
    /// entry, oldest first. An empty cell is a value the entry doesn't have.
    public static func csv(_ log: [VoyageLogEntry]) -> String {
        var rows = [csvColumns.joined(separator: ",")]
        for entry in log.sorted(by: { $0.time < $1.time }) {
            let f = entry.fields
            let cells: [String] = [
                Timestamp.format(Date(timeIntervalSince1970: entry.time)),
                number(entry.position?.latitude, digits: 7),
                number(entry.position?.longitude, digits: 7),
                entry.kind?.rawValue ?? "",
                text(entry.text),
                text(entry.transcript ?? ""),
                number(f.windSpeed, digits: 2),
                f.windBeaufort.map(String.init) ?? "",
                number(f.windDirection, digits: 1),
                number(f.barometer, digits: 0),
                text(f.sails ?? ""),
                f.reefs.map(String.init) ?? "",
                f.engineOn.map { $0 ? "on" : "off" } ?? "",
                number(f.course, digits: 1),
                number(f.speed, digits: 2),
                f.seaState.map { String($0.douglas) } ?? "",
                entry.unconfirmed.map(\.rawValue).sorted().joined(separator: " "),
            ]
            rows.append(cells.map(quoted).joined(separator: ","))
        }
        return rows.joined(separator: "\r\n") + "\r\n"
    }

    /// The voyage as GPX 1.1: a waypoint for each log entry with a position, then one track
    /// per leg (named "Leg 1", "Leg 2", …), split into segments at capture gaps. Points
    /// carry Doppler speed and course as in `GPXWriter`.
    public static func gpx(name: String, legs: [VoyageStats.Leg], log: [VoyageLogEntry], creator: String = "MadeGood")
        -> String
    {
        let escapedName = GPXWriter.escape(name)
        let start = legs.map(\.leg.startedAt).min() ?? log.map(\.time).min()
        var xml = """
            <?xml version="1.0" encoding="UTF-8"?>
            <gpx version="1.1" creator="\(GPXWriter.escape(creator))" \
            xmlns="\(GPXWriter.gpxNamespace)" \
            xmlns:gpxtpx="\(GPXWriter.trackPointExtensionNamespace)" \
            xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" \
            xsi:schemaLocation="\(GPXWriter.gpxNamespace) \(GPXWriter.gpxSchemaLocation) \
            \(GPXWriter.trackPointExtensionNamespace) \(GPXWriter.trackPointExtensionSchemaLocation)">
              <metadata>
                <name>\(escapedName)</name>

            """
        if let start, start.isFinite {
            xml += "    <time>\(Timestamp.format(Date(timeIntervalSince1970: start)))</time>\n"
        }
        xml += "  </metadata>\n"
        for entry in log.sorted(by: { $0.time < $1.time }) {
            guard let position = entry.position, let fix = fix(position) else { continue }
            xml += "  <wpt lat=\"\(DecimalText.fixed(fix.latitude, digits: 7, trimZeros: true))\""
            xml += " lon=\"\(GPXWriter.longitudeText(fix.longitude))\">"
            xml += "<time>\(Timestamp.format(Date(timeIntervalSince1970: entry.time)))</time>"
            xml += "<name>\(GPXWriter.escape(waypointName(entry)))</name>"
            let note = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !note.isEmpty { xml += "<desc>\(GPXWriter.escape(note))</desc>" }
            xml += "</wpt>\n"
        }
        for (number, item) in legs.enumerated() {
            xml += "  <trk>\n    <name>Leg \(number + 1)</name>\n"
            var segment = ""
            for point in item.track.sorted(by: { $0.position.timestamp < $1.position.timestamp }) {
                guard let fix = fix(point.position) else { continue }
                if point.gapBefore != nil, !segment.isEmpty {
                    xml += "    <trkseg>\n\(segment)    </trkseg>\n"
                    segment = ""
                }
                segment += "      \(GPXWriter.trackPoint(fix, at: Date(timeIntervalSince1970: fix.t)))\n"
            }
            if !segment.isEmpty { xml += "    <trkseg>\n\(segment)    </trkseg>\n" }
            xml += "  </trk>\n"
        }
        return xml + "</gpx>\n"
    }

    /// A waypoint's name: what a one-tap entry logged, or the first line of the note.
    static func waypointName(_ entry: VoyageLogEntry) -> String {
        if let kind = entry.kind { return kind.title }
        let line = entry.text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? "Log entry" : String(trimmed.prefix(60))
    }

    private static func fix(_ position: VoyagePosition) -> GPSFix? {
        let fix = GPSFix(
            t: position.timestamp, latitude: position.latitude, longitude: position.longitude,
            horizontalAccuracy: position.horizontalAccuracy, speed: position.speed, course: position.course)
        return GPXWriter.isExportable(fix) ? fix : nil
    }

    private static func number(_ value: Double?, digits: Int) -> String {
        guard let value, value.isFinite else { return "" }
        return DecimalText.fixed(value, digits: digits, trimZeros: true)
    }

    /// Free text, made safe for spreadsheets: a cell that starts like a formula gets a
    /// leading apostrophe, so opening the file never runs it.
    static func text(_ value: String) -> String {
        guard let first = value.unicodeScalars.first, "=+-@\t\r".unicodeScalars.contains(first) else { return value }
        return "'" + value
    }

    /// A cell, quoted when it holds a comma, a quote or a line break (RFC 4180), with each
    /// quote doubled. Done by scalar: a comma or quote followed by a combining mark is one
    /// `Character`, but still a comma or quote to a CSV reader.
    static func quoted(_ cell: String) -> String {
        let special: Set<Unicode.Scalar> = [",", "\"", "\n", "\r"]
        guard cell.unicodeScalars.contains(where: special.contains) else { return cell }
        var out = String.UnicodeScalarView()
        out.append("\"")
        for scalar in cell.unicodeScalars {
            if scalar == "\"" { out.append("\"") }
            out.append(scalar)
        }
        out.append("\"")
        return String(out)
    }
}
