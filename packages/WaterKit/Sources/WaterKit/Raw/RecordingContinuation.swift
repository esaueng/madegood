import Foundation

/// A raw recording whose app stopped while it was recording, read back so the same recording
/// can go on (docs/formats.md, "Continuing a recording"). The files stay in the same format
/// and version, appended to.
///
/// - **The clock** goes on from the recording's own latest pair of wall and monotonic times:
///   the time since then is measured on the wall clock, since the uptime clock may have
///   stopped (sleep) or started again (a reboot) meanwhile, and no uptime reading is ever
///   stored. It never goes back before anything recorded.
/// - **The time the app was down** is a gap no one observed. It is written as a `pause` right
///   after the last thing recorded and a `resume` when recording goes on, both marked
///   `{"interrupted": true}`. Every reader leaves paused time out, so it adds no distance or
///   moving time, even for a boat under way at both ends, which the engine's rule for GPS
///   gaps would bridge.
public struct RecordingContinuation: Sendable {
    public enum Error: Swift.Error, Equatable {
        /// It stopped cleanly, or the user had ended it.
        case finished
        case unwritableVersion(Int)
        /// A stream has damage before its last flush, or is not one the recorder writes:
        /// lines appended to it would not be read.
        case damagedStream(String)
        /// The gap could not be written.
        case gapNotSaved(String)
    }

    /// The `data` of the events that mark the gap.
    public static let interruptedData: [String: JSONValue] = ["interrupted": .bool(true)]

    public let folder: URL
    /// What was recorded, without motion, on the monotonic timeline: `t` is seconds since the
    /// start for every version. A live engine is rebuilt from it.
    public let session: RawSession
    /// Right after the last thing recorded, on both clocks.
    public let interruptedAt: RawFormat.ClockAnchor
    /// The user's pause was still open.
    public let isPaused: Bool
    /// Wall time less monotonic time at the end of the recording, s.
    private let clockOffset: Double

    public var meta: RawFormat.Meta { session.meta }

    /// Whether `folder` holds a recording that did not stop cleanly.
    public static func isUnfinished(_ folder: URL) -> Bool {
        guard let meta = try? RawSessionReader.readMeta(folder: folder) else { return false }
        return meta.endedAt == nil
    }

    /// Reads the recording and makes its streams safe to append to (`RawStreamRepair`), which
    /// only changes what a write cut off left behind. Throws, leaving a recording every
    /// reader still opens, when it cannot go on.
    public init(folder: URL) throws {
        let meta = try RawSessionReader.readMeta(folder: folder)
        guard meta.endedAt == nil else { throw Error.finished }
        guard RawFormat.writableVersions.contains(meta.version) else { throw Error.unwritableVersion(meta.version) }
        var lastMotion: Double?
        for stream in RawFormat.Stream.allCases {
            // The recorder writes gzipped streams only.
            guard !FileManager.default.fileExists(atPath: folder.appendingPathComponent(stream.fileName).path) else {
                throw Error.damagedStream(stream.fileName)
            }
            let line = try RawStreamRepair.repair(folder.appendingPathComponent(stream.gzippedFileName))
            if stream == .motion, let line {
                lastMotion = (try? JSONDecoder().decode(RawFormat.MotionLine.self, from: line))?.ts
            }
        }
        var session = try RawSessionReader.read(folder: folder, includeMotion: false)
        for issue in session.issues {
            switch issue.kind {
            case .truncatedFile, .unreadableFile: throw Error.damagedStream(issue.file)
            case .truncatedLine, .invalidLine: break
            }
        }
        guard !session.events.contains(where: { $0.type == .stop }) else { throw Error.finished }

        let start = meta.startedAt
        let lastWall = session.lastSampleTime.map { $0 + start } ?? start
        if meta.version < 4 { session.moveToMonotonicClock() }
        let anchor = session.clockAnchors.last ?? .init(unix: start, mono: start)
        clockOffset = anchor.unix - anchor.mono
        let lastMono = max(session.lastSampleTime.map { $0 + start } ?? start, lastMotion ?? start, anchor.mono)
        // Later than everything recorded, on the clock its readers use, so that nothing
        // recorded lands in the pause.
        interruptedAt = .init(
            unix: max(lastMono + clockOffset, meta.version < 4 ? lastWall : -.infinity).nextUp, mono: lastMono.nextUp)
        isPaused =
            session.events.last { ($0.type == .pause || $0.type == .resume) && $0.data?["auto"] != .bool(true) }?.type
            == .pause
        self.folder = folder
        self.session = session
    }

    /// Reads the motion recorded so far, oldest first, `t` in monotonic seconds since the
    /// start. Call it before anything is appended.
    public func forEachMotion(_ body: (MotionSample) throws -> Void) throws {
        let issues = try RawSessionReader.forEachMotion(in: folder) { sample in
            var sample = sample
            sample.t -= meta.startedAt
            try body(sample)
        }
        if let damaged = issues.first(where: { $0.kind == .truncatedFile }) { throw Error.damagedStream(damaged.file) }
    }

    /// The wall time at session time `t`, Unix s.
    public func wallTime(at t: Double) -> Double {
        meta.startedAt
            + SessionClock(startedAt: meta.startedAt, anchors: session.clockAnchors).fromMono(meta.startedAt + t)
    }

    /// The session's clocks when recording goes on at wall time `unix`: the next clock anchor
    /// to write, and the reading later monotonic times count from. A wall clock set back
    /// meanwhile cannot take it before anything recorded.
    public func resumed(at unix: Double) -> RawFormat.ClockAnchor {
        .init(unix: unix, mono: max(unix - clockOffset, interruptedAt.mono))
    }

    /// The events that mark the gap up to `resumed`, to append in order. `paused`: whether the
    /// session goes on paused; nil keeps what the recording says. No second pause is written
    /// inside one the user left open.
    public func gapEvents(until resumed: RawFormat.ClockAnchor, paused: Bool? = nil) -> [RawFormat.EventLine] {
        func line(_ type: EventType, at anchor: RawFormat.ClockAnchor) -> RawFormat.EventLine {
            .init(ts: anchor.unix, mono: anchor.mono, type: type, data: Self.interruptedData)
        }
        var lines: [RawFormat.EventLine] = []
        if !isPaused { lines.append(line(.pause, at: interruptedAt)) }
        if !(paused ?? isPaused) { lines.append(line(.resume, at: resumed)) }
        return lines
    }

    /// A gap on disk (`writeGap`), which can be taken back while nothing is appended after it.
    public struct Gap: Sendable {
        public let events: [RawFormat.EventLine]
        /// The streams in the order written, with their sizes before; nil: it did not exist.
        fileprivate let streams: [(url: URL, size: UInt64?)]

        /// Puts the recording back as it was before the gap. Stops at the first stream it can't
        /// put back, which leaves the events, or the events and the anchor: the recording then
        /// still opens and ends with the gap, in elapsed time only.
        public func undo() throws {
            for stream in streams.reversed() { try Self.restore(stream.url, to: stream.size) }
        }

        fileprivate static func restore(_ url: URL, to size: UInt64?) throws {
            guard let size else {
                if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
                return
            }
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            guard try handle.seekToEnd() > size else { return }
            try handle.truncate(atOffset: size)
            try handle.synchronize()
        }
    }

    /// Writes the gap (`gapEvents`) and the clock anchor for `resumed`, and returns once they
    /// are on disk. Nothing else may be appended before that.
    ///
    /// The events are one write, and go first: they alone keep the gap out of the totals, so a
    /// crash before the anchor leaves a recording that reads the same and can go on again. On
    /// failure the streams are put back as they were, as far as the disk allows.
    public func writeGap(until resumed: RawFormat.ClockAnchor, paused: Bool? = nil) throws -> Gap {
        try writeGap(until: resumed, paused: paused, size: Self.size(of:))
    }

    /// `size`: a file's size, nil when it does not exist; tests make it fail.
    func writeGap(
        until resumed: RawFormat.ClockAnchor, paused: Bool? = nil, size: (URL) throws -> UInt64?
    ) throws -> Gap {
        let events = RawStreamWriter(stream: .events, folder: folder, version: meta.version)
        let clock = RawStreamWriter(stream: .clock, folder: folder, version: meta.version)
        // Known before anything is written: a file is never cut back to a guess.
        let streams = try [events.url, clock.url].map { url in
            do { return (url: url, size: try size(url)) } catch { throw Error.gapNotSaved(url.lastPathComponent) }
        }
        let gap = Gap(events: gapEvents(until: resumed, paused: paused), streams: streams)
        for line in gap.events { events.append(line) }
        clock.append(resumed)
        for writer in [events, clock] where !writer.flushAndWait() {
            for stream in streams.reversed() { try? Gap.restore(stream.url, to: stream.size) }
            throw Error.gapNotSaved(writer.url.lastPathComponent)
        }
        return gap
    }

    private static func size(of url: URL) throws -> UInt64? {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard let size = attributes[.size] as? NSNumber else { throw CocoaError(.fileReadUnknown) }
            return size.uint64Value
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
    }
}

extension RawSession {
    /// The latest sample or event time besides motion, s; nil for an empty recording.
    fileprivate var lastSampleTime: Double? {
        [gps.last?.t, hr.last?.t, heading.last?.t, events.last?.t].compactMap { $0 }.max()
    }

    /// Versions before 4 time everything but motion on the wall clock. A live recorder of any
    /// version runs on the monotonic clock.
    fileprivate mutating func moveToMonotonicClock() {
        let clock = SessionClock(startedAt: meta.startedAt, anchors: clockAnchors)
        let start = meta.startedAt
        func monotonic(_ times: [Double]) -> [Double] {
            clock.monos(forUnixInRecordedOrder: times.map { $0 + start }).map { $0 - start }
        }
        for (index, t) in monotonic(gps.map(\.t)).enumerated() { gps[index].t = t }
        for (index, t) in monotonic(hr.map(\.t)).enumerated() { hr[index].t = t }
        for (index, t) in monotonic(heading.map(\.t)).enumerated() { heading[index].t = t }
        for (index, t) in monotonic(events.map(\.t)).enumerated() { events[index].t = t }
    }
}
