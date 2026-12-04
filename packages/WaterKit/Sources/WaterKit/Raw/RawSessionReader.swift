import Foundation

/// Reads a raw recording folder (docs/formats.md). Missing streams are treated as
/// empty. Damaged lines and truncated gzip files become `RawSession.issues` rather than
/// errors, so a recording cut short by a crash or a dead battery still opens.
public enum RawSessionReader {
    public struct FileRevision: Hashable, Sendable {
        let name: String
        let size: Int64?
        let modifiedAt: Date?
        let fileNumber: UInt64?
    }

    /// Whether `url` is a regular file itself: not a directory, and not a symbolic link
    /// (which is not followed). Throws if its attributes cannot be read: that is a storage
    /// problem, not proof that the recording is invalid.
    static func isRegularFile(_ url: URL) throws -> Bool {
        try FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType == .typeRegular
    }

    public static func isRecordingFileName(_ name: String) -> Bool {
        name == RawFormat.metaFileName
            || RawFormat.Stream.allCases.contains { name == $0.fileName || name == $0.gzippedFileName }
    }

    /// A cheap cache identity for the raw inputs, excluding derived track files.
    /// Track each file individually because replacement need not change its size.
    public static func revision(of folder: URL) -> [FileRevision] {
        let fm = FileManager.default
        let files = ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []).filter(isRecordingFileName).sorted()
        return files.map { name in
            let attributes = try? fm.attributesOfItem(atPath: folder.appendingPathComponent(name).path)
            return FileRevision(
                name: name, size: (attributes?[.size] as? NSNumber)?.int64Value,
                modifiedAt: attributes?[.modificationDate] as? Date,
                fileNumber: (attributes?[.systemFileNumber] as? NSNumber)?.uint64Value)
        }
    }

    public enum Error: Swift.Error, CustomStringConvertible {
        case missingMeta(URL)
        case invalidMeta(String)
        case unsupportedFormat(String)
        case unsupportedVersion(Int)
        case bothPlainAndGzipped(String)
        /// A recording file name that is not a regular file (a directory or a symbolic link).
        case notARegularFile(String)

        public var description: String {
            switch self {
            case .missingMeta(let url): "No \(RawFormat.metaFileName) in \(url.path)"
            case .invalidMeta(let reason): "Invalid \(RawFormat.metaFileName): \(reason)"
            case .unsupportedFormat(let name): "Not a MadeGood raw recording (format \"\(name)\")"
            case .unsupportedVersion(let v):
                "Unsupported raw format version \(v); this reader supports \(RawFormat.readableVersions.sorted())"
            case .bothPlainAndGzipped(let stream):
                "Both \(stream).ndjson and \(stream).ndjson.gz exist; remove one"
            case .notARegularFile(let name): "\(name) is not a regular file"
            }
        }
    }

    /// Reads a recording folder, versions 1 through 4. Pass `includeMotion: false` to skip the
    /// 100 Hz motion stream (tens of MB per hour) when only GPS, heart rate and events are
    /// needed. Version 4 keeps the session timeline monotonic. Version 1's device
    /// uptimes are converted with its start anchor, `mono = clock.unix + (uptime − clock.uptime)`.
    /// Version 3 differs from 2 only in the shape of motion lines, which `MotionLine` decodes.
    public static func read(folder: URL, includeMotion: Bool = true) throws -> RawSession {
        let (meta, legacyClock) = try readMetaAndLegacyClock(folder: folder)
        var issues: [RawReadIssue] = []

        // The monotonic clock of the recording, and its anchors (sorted, never empty).
        let anchors: [RawFormat.ClockAnchor]
        let monotonicStart: Double
        if let legacy = legacyClock {
            let toMono = { (uptime: Double) in legacy.unix + (uptime - legacy.uptime) }
            let lines: [RawFormat.V1.ClockAnchor] = try readStream(.clock, in: folder, issues: &issues)
            anchors = ([legacy] + lines).map { RawFormat.ClockAnchor(unix: $0.unix, mono: toMono($0.uptime)) }
                .sorted { $0.mono < $1.mono }
            monotonicStart = legacy.unix
        } else {
            let lines: [RawFormat.ClockAnchor] = try readStream(.clock, in: folder, issues: &issues)
            anchors = ([RawFormat.ClockAnchor(unix: meta.startedAt, mono: meta.startedAt)] + lines)
                .sorted { $0.mono < $1.mono }
            monotonicStart = meta.startedAt
        }
        let clock = SessionClock(startedAt: meta.startedAt, anchors: anchors)
        func time(_ unix: Double, _ mono: Double?) -> Double {
            guard meta.version >= 4, let mono else { return clock.fromUnix(unix) }
            return mono - monotonicStart
        }

        let gps = try (readStream(.gps, in: folder, issues: &issues) as [RawFormat.GPSLine]).map { line in
            GPSFix(
                t: time(line.ts, line.mono), latitude: line.lat, longitude: line.lon, altitude: line.alt,
                horizontalAccuracy: line.hacc, verticalAccuracy: line.vacc, speed: line.spd,
                speedAccuracy: line.spdacc, course: line.crs, courseAccuracy: line.crsacc)
        }
        var motion: [MotionSample] = []
        if includeMotion {
            do {
                issues += try forEachMotion(in: folder, legacyClock: legacyClock) { sample in
                    guard motion.count < maximumMaterializedMotionSamples else {
                        throw MotionReadError.sampleLimit
                    }
                    motion.append(sample)
                }
            } catch let error as Error {
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                motion.removeAll()
                let stream = RawFormat.Stream.motion
                let gzipped = FileManager.default.fileExists(atPath: folder.appendingPathComponent(stream.gzippedFileName).path)
                issues.append(.init(
                    file: gzipped ? stream.gzippedFileName : stream.fileName, line: nil,
                    kind: .unreadableFile(String(describing: error))))
            }
            for index in motion.indices {
                let mono = motion[index].t
                motion[index].t = meta.version >= 4 ? mono - monotonicStart : clock.fromMono(mono)
            }
        }
        let hr = try (readStream(.hr, in: folder, issues: &issues) as [RawFormat.HRLine]).map {
            HRSample(t: time($0.ts, $0.mono), bpm: $0.bpm)
        }
        let heading = try (readStream(.heading, in: folder, issues: &issues) as [RawFormat.HeadingLine]).map {
            HeadingSample(t: time($0.ts, $0.mono), magnetic: $0.mag, trueHeading: $0.trueHeading, accuracy: $0.acc)
        }
        let eventLines: [RawFormat.EventLine] = try readStream(.events, in: folder, issues: &issues)
        let events = eventLines.map {
            SessionEvent(t: time($0.ts, $0.mono), type: EventType($0.type), data: $0.data)
        }
        let pauseLines = eventLines.filter { line in
            (line.type == EventType.pause.rawValue || line.type == EventType.resume.rawValue)
                && line.data?["auto"] != .bool(true)
        }
        let pauseMonos = clock.monos(forUnixInRecordedOrder: pauseLines.map(\.ts))
        let pauseEvents = zip(pauseLines, pauseMonos).map { line, inferred in
            let mono = (meta.version >= 4 ? line.mono : nil) ?? inferred
            return SessionEvent(t: mono - monotonicStart, type: EventType(line.type), data: line.data)
        }

        var session = RawSession(
            meta: meta,
            gps: sortedByTime(gps, \.t),
            motion: sortedByTime(motion, \.t),
            hr: sortedByTime(hr, \.t),
            heading: sortedByTime(heading, \.t),
            events: sortedByTime(events, \.t),
            clockAnchors: anchors,
            issues: issues)
        session.monotonicStart = monotonicStart
        session.pauseEventsOnMonotonicClock = sortedByTime(pauseEvents, \.t)
        return session
    }

    /// The recording's `meta.json` (any readable version; version 1's clock anchor is dropped).
    public static func readMeta(folder: URL) throws -> RawFormat.Meta {
        try readMetaAndLegacyClock(folder: folder).meta
    }

    /// `meta.json`, and for version 1 its device-uptime clock anchor.
    static func readMetaAndLegacyClock(
        folder: URL
    ) throws -> (meta: RawFormat.Meta, legacyClock: RawFormat.V1.ClockAnchor?) {
        let url = folder.appendingPathComponent(RawFormat.metaFileName)
        // Missing is an invalid recording; a meta.json that cannot be looked at (permissions,
        // storage) is an error of its own, not proof that the recording is invalid.
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            throw Error.missingMeta(folder)
        }
        guard attributes[.type] as? FileAttributeType == .typeRegular else {
            throw Error.notARegularFile(RawFormat.metaFileName)
        }
        let data = try Data(contentsOf: url)

        struct Header: Decodable {
            var format: String?
            var version: Int?
        }
        let header: Header
        do {
            header = try JSONDecoder().decode(Header.self, from: data)
        } catch {
            throw Error.invalidMeta(String(describing: error))
        }
        guard header.format == RawFormat.formatName else { throw Error.unsupportedFormat(header.format ?? "none") }
        guard let version = header.version, RawFormat.readableVersions.contains(version) else {
            throw Error.unsupportedVersion(header.version ?? 0)
        }
        do {
            let meta = try JSONDecoder().decode(RawFormat.Meta.self, from: data)
            guard version == 1 else { return (meta, nil) }
            return (meta, try JSONDecoder().decode(RawFormat.V1.MetaClock.self, from: data).clock)
        } catch {
            throw Error.invalidMeta(String(describing: error))
        }
    }

    // MARK: Streams

    private static func readStream<Line: Decodable>(
        _ stream: RawFormat.Stream, in folder: URL, issues: inout [RawReadIssue]
    ) throws -> [Line] {
        let plain = folder.appendingPathComponent(stream.fileName)
        let gzipped = folder.appendingPathComponent(stream.gzippedFileName)
        let fm = FileManager.default
        let hasPlain = fm.fileExists(atPath: plain.path)
        let hasGzipped = fm.fileExists(atPath: gzipped.path)
        if hasPlain && hasGzipped { throw Error.bothPlainAndGzipped(stream.rawValue) }

        let data: Data
        let fileName: String
        if hasGzipped {
            fileName = stream.gzippedFileName
            let raw = try Data(contentsOf: gzipped)
            if raw.isEmpty { return [] }
            do {
                let result = try Gzip.decompressAvailable(raw)
                if !result.complete { issues.append(RawReadIssue(file: fileName, line: nil, kind: .truncatedFile)) }
                data = result.data
            } catch {
                // A damaged stream must not stop the other streams from opening.
                issues.append(RawReadIssue(file: fileName, line: nil, kind: .unreadableFile(String(describing: error))))
                return []
            }
        } else if hasPlain {
            fileName = stream.fileName
            data = try Data(contentsOf: plain)
        } else {
            return []
        }
        return NDJSON.decode(Line.self, from: data, file: fileName, issues: &issues)
    }

    /// Limit only callers that explicitly materialize the motion array. Stroke analysis
    /// uses the streaming entry point below and keeps only the detector state and cycles.
    private static let maximumMaterializedMotionSamples = 1_000_000
    private enum MotionReadError: Swift.Error { case sampleLimit }

    static func forEachMotion(
        in folder: URL, _ body: (MotionSample) throws -> Void
    ) throws -> [RawReadIssue] {
        let (_, legacyClock) = try readMetaAndLegacyClock(folder: folder)
        return try forEachMotion(in: folder, legacyClock: legacyClock, body)
    }

    private static func forEachMotion(
        in folder: URL, legacyClock: RawFormat.V1.ClockAnchor?, _ body: (MotionSample) throws -> Void
    ) throws -> [RawReadIssue] {
        let stream = RawFormat.Stream.motion
        let plain = folder.appendingPathComponent(stream.fileName)
        let gzip = folder.appendingPathComponent(stream.gzippedFileName)
        let fm = FileManager.default
        let compressed = fm.fileExists(atPath: gzip.path)
        let hasPlain = fm.fileExists(atPath: plain.path)
        if compressed && hasPlain { throw Error.bothPlainAndGzipped(stream.rawValue) }
        guard compressed || hasPlain else { return [] }

        let url = compressed ? gzip : plain
        let file = url.lastPathComponent
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let decoder = JSONDecoder()
        // A motion row is 14 numbers. Cap the pending line and the diagnostic count
        // so even a malformed input cannot make the streaming reader buffer the file.
        let maximumLineBytes = 64 * 1024
        var line = Data()
        var overlong = false
        var lineNumber = 0
        var issues: [RawReadIssue] = []
        func report(_ kind: RawReadIssue.Kind, line: Int?) {
            if issues.count < 100 {
                issues.append(.init(file: file, line: line, kind: kind))
            }
        }
        func finishLine(atEOF: Bool) throws {
            lineNumber += 1
            defer {
                line.removeAll(keepingCapacity: true)
                overlong = false
            }
            if overlong {
                report(.invalidLine("motion row exceeds the size limit"), line: lineNumber)
                return
            }
            if line.last == 0x0D { line.removeLast() }
            if line.allSatisfy({ $0 == 0x20 || $0 == 0x09 }) { return }
            guard let sample = try? decoder.decode(RawFormat.MotionLine.self, from: line) else {
                report(atEOF ? .truncatedLine : .invalidLine("invalid motion row"), line: lineNumber)
                return
            }
            let mono = legacyClock.map { $0.unix + (sample.ts - $0.uptime) } ?? sample.ts
            try body(MotionSample(
                t: mono,
                userAcceleration: Vector3(x: sample.ax, y: sample.ay, z: sample.az),
                gravity: Vector3(x: sample.gx, y: sample.gy, z: sample.gz),
                rotationRate: Vector3(x: sample.rx, y: sample.ry, z: sample.rz),
                attitude: Quaternion(x: sample.qx, y: sample.qy, z: sample.qz, w: sample.qw),
                monotonic: mono))
        }
        func consume(_ data: Data) throws {
            var start = data.startIndex
            while start < data.endIndex {
                let end = data[start...].firstIndex(of: 0x0A) ?? data.endIndex
                if end - start > maximumLineBytes - line.count { overlong = true }
                if !overlong { line.append(data[start..<end]) }
                guard end != data.endIndex else { break }
                try finishLine(atEOF: false)
                start = data.index(after: end)
            }
        }
        func next() throws -> Data? {
            try Task.checkCancellation()
            return try handle.read(upToCount: 64 * 1024)
        }

        var first = try next()
        guard let initial = first, !initial.isEmpty else { return [] }
        if compressed {
            let complete = try Gzip.inflateStream(reading: {
                if let chunk = first {
                    first = nil
                    return chunk
                }
                return try next()
            }, emit: consume, limit: Int.max)
            if !complete { report(.truncatedFile, line: nil) }
        } else {
            try consume(initial)
            while let chunk = try next(), !chunk.isEmpty { try consume(chunk) }
        }
        if !line.isEmpty || overlong { try finishLine(atEOF: true) }
        return issues
    }

    private static func sortedByTime<T>(_ items: [T], _ time: (T) -> Double) -> [T] {
        // Stable: equal times keep file order.
        items.enumerated()
            .sorted {
                time($0.element) != time($1.element) ? time($0.element) < time($1.element) : $0.offset < $1.offset
            }
            .map(\.element)
    }
}

/// Maps the wall and monotonic clocks onto session time.
struct SessionClock: Sendable {
    var startedAt: Double
    /// Sorted by `mono`; never empty.
    var anchors: [RawFormat.ClockAnchor]

    func fromUnix(_ unix: Double) -> Double { unix - startedAt }

    /// Monotonic times for wall-clock times written in this order (events are appended as
    /// they happen). Each anchor starts a segment of the monotonic clock where wall time
    /// and monotonic time advance together. Walking the segments in order, each time goes
    /// to the first segment, from the current one on, where it lands at or after the
    /// previous result and before the next anchor: a wall time repeated by a backward
    /// correction lands after it.
    func monos(forUnixInRecordedOrder times: [Double]) -> [Double] {
        var segment = 0
        var previous = -Double.infinity
        return times.map { unix in
            var chosen: Double?
            for k in segment..<anchors.count {
                let mono = anchors[k].mono + (unix - anchors[k].unix)
                let fitsEnd = k + 1 == anchors.count || mono < anchors[k + 1].mono
                if mono >= previous, fitsEnd {
                    chosen = mono
                    segment = k
                    break
                }
            }
            let last = anchors[anchors.count - 1]
            let result = max(chosen ?? last.mono + (unix - last.unix), previous)
            previous = result
            return result
        }
    }

    /// Converts a monotonic time using the latest anchor before it (or the first), so
    /// wall-clock corrections during a session apply from the moment they were recorded.
    /// Times are doubles (about 0.24 µs resolution at today's dates), so a sample read just
    /// before an anchor can land exactly on its value; such a tie stays in the earlier
    /// segment, where the sample was recorded.
    func fromMono(_ mono: Double) -> Double {
        var anchor = anchors[0]
        var low = 0
        var high = anchors.count - 1
        while low <= high {
            let mid = (low + high) / 2
            if anchors[mid].mono < mono {
                anchor = anchors[mid]
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        // Subtract the large values first so sub-millisecond offsets keep full precision.
        return (anchor.unix - startedAt) + (mono - anchor.mono)
    }
}

/// Newline-delimited JSON decoding that tolerates damage.
enum NDJSON {
    static func decode<Line: Decodable>(
        _ type: Line.Type, from data: Data, file: String, issues: inout [RawReadIssue]
    ) -> [Line] {
        let decoder = JSONDecoder()
        var lines: [Line] = []
        let bytes = [UInt8](data)
        let endsWithNewline = bytes.last == 0x0A
        var lineNumber = 0
        var start = 0
        while start < bytes.count {
            lineNumber += 1
            let end = bytes[start...].firstIndex(of: 0x0A) ?? bytes.count
            var slice = bytes[start..<end]
            if slice.last == 0x0D { slice = slice.dropLast() }
            let isLastLine = end >= bytes.count - (endsWithNewline ? 1 : 0)
            start = end + 1

            if slice.allSatisfy({ $0 == 0x20 || $0 == 0x09 }) { continue }
            do {
                lines.append(try decoder.decode(Line.self, from: Data(slice)))
            } catch {
                if isLastLine && !endsWithNewline {
                    issues.append(RawReadIssue(file: file, line: lineNumber, kind: .truncatedLine))
                } else {
                    issues.append(RawReadIssue(file: file, line: lineNumber, kind: .invalidLine(reason(error))))
                }
            }
        }
        return lines
    }

    private static func reason(_ error: any Swift.Error) -> String {
        switch error {
        case DecodingError.keyNotFound(let key, _): "missing \"\(key.stringValue)\""
        case DecodingError.typeMismatch(_, let context), DecodingError.valueNotFound(_, let context):
            "bad value at \(context.codingPath.map(\.stringValue).joined(separator: "."))"
        case DecodingError.dataCorrupted: "not valid JSON"
        default: String(describing: error)
        }
    }
}
