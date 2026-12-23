import Foundation
import WaterKit

/// What a running session knows that its recording does not hold, kept beside the recording
/// so a session recovered after a crash (#315, #423) goes on where it was. A hidden file in the
/// recording's folder: not part of the raw format, never sent to the iPhone, and removed when
/// the recording stops. Its presence also marks the recording as one that was running.
struct SessionLiveState: Codable, Equatable, Sendable {
    static let fileName = ".live-session.json"

    /// How many times this session was recovered. The mirror's snapshots are numbered from it
    /// (`firstMirrorSequence`).
    var recoveries: UInt64 = 0
    /// The turnaround alert's budget when the session started, s; nil when it was off.
    var turnaroundBudget: Double?
    /// The alerts fired and what the user answered.
    var turnaround = TurnaroundAlert.Progress()
    /// A safety event fired: no more record alerts (`SessionRecorder.safetyLatched`).
    var safetyLatched = false

    /// The iPhone drops a snapshot numbered at or below one it has, so each recovery numbers
    /// from above anything the runs before it can have sent (one a second).
    var firstMirrorSequence: UInt64 { recoveries << 32 }

    static func load(from folder: URL) -> SessionLiveState? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(fileName)) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    func save(to folder: URL) {
        do {
            try JSONEncoder().encode(self).write(to: folder.appendingPathComponent(Self.fileName), options: .atomic)
        } catch {
            print("SessionLiveState: could not save: \(error)")
        }
    }

    static func remove(from folder: URL) {
        try? FileManager.default.removeItem(at: folder.appendingPathComponent(fileName))
    }

    /// The recording in `root` that was running when the app stopped: the newest one marked by
    /// this file and never stopped cleanly. A mark left on any other recording is removed.
    /// Not to be asked while the marked ones may only be locked (`locked`).
    ///
    /// Only a marked recording: one without the mark (from an earlier version of the app, or
    /// whose mark could not be saved) may already be on its way to the iPhone.
    static func takeInterrupted(in root: URL) -> URL? {
        let marked = marked(in: root)
        let newest = marked.filter(RecordingContinuation.isUnfinished).max { startedAt($0) < startedAt($1) }
        for folder in marked where folder != newest { remove(from: folder) }
        return newest
    }

    private static func marked(in root: URL) -> [URL] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return folders.filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent(fileName).path) }
    }

    #if os(iOS)
        /// Every marked recording in `root` if any can't be read, so that nothing can be decided
        /// yet: an iPhone launched after a restart, before it is first unlocked, sees the files but
        /// reads none. Empty when all can be, or are damaged: a missing or broken `meta.json` stays so.
        static func locked(in root: URL) -> [URL] {
            let marked = marked(in: root)
            let isLocked = marked.contains { folder in
                do {
                    _ = try RawSessionReader.readMeta(folder: folder)
                    return false
                } catch {
                    return !(error is RawSessionReader.Error)
                }
            }
            return isLocked ? marked : []
        }
    #endif

    private static func startedAt(_ folder: URL) -> Double {
        (try? RawSessionReader.readMeta(folder: folder))?.startedAt ?? 0
    }
}

/// A session's live state rebuilt from its recording, as session detail's replay reads it:
/// the same samples, in the same order, through the same engine and stroke detector, so what
/// the watch shows after a recovery and what History shows agree.
///
/// Built off the main actor: a paddling session's motion is read through once.
struct RebuiltSession: Sendable {
    let continuation: RecordingContinuation
    /// Goes on from the recording's own clock.
    let clock: RecorderClock
    private(set) var engine: SessionEngine
    let liveStrokes: LiveStrokes?
    private(set) var returnToLaunch = ReturnToLaunch()
    /// Fed the recorded fixes; its alerts are restored separately (`TurnaroundAlert.progress`).
    private(set) var turnaround: TurnaroundAlert?
    /// The pauses the Health route leaves out.
    private(set) var workoutPause = WorkoutPause()
    /// The accepted fixes, for the Health route and the map.
    private(set) var route: [RawFormat.GPSLine] = []
    private(set) var motionCount = 0
    /// Where recording goes on, once `goOn` has written the gap.
    private(set) var resumed: RawFormat.ClockAnchor?
    /// The gap `goOn` wrote.
    private(set) var gap: RecordingContinuation.Gap?

    var meta: RawFormat.Meta { continuation.meta }
    /// The windward mark in use when the app stopped.
    var windwardMark: WindwardMark? { WindwardMark.latest(in: continuation.session.events) }
    /// The engine's own events already in the recording. It generates them again, in order,
    /// so any after these were lost with the last flush.
    var writtenGeneratedEvents: Int {
        continuation.session.events.count { $0.data?["auto"] == .bool(true) }
    }

    /// Reads the recording in `folder`, which must not be written to meanwhile.
    /// `distanceBests`: the engine tracks them for the live record alert.
    init(folder: URL, turnaround: TurnaroundAlert?, distanceBests: Bool) throws {
        let continuation = try RecordingContinuation(folder: folder)
        let meta = continuation.meta
        let clock = RecorderClock(
            resuming: continuation.resumed(at: Date().timeIntervalSince1970),
            uptime: ProcessInfo.processInfo.systemUptime)
        var profile = SportProfile.recorded(for: meta.sport, settings: meta.analysisSettings)
        profile.tracksDistanceBests = profile.tracksDistanceBests && distanceBests
        var engine = SessionEngine(profile: profile)
        let events = continuation.session.events.filter { $0.data?["auto"] != .bool(true) }

        var liveStrokes: LiveStrokes?
        var motionCount = 0
        if meta.sport.isPaddling {
            let strokes = LiveStrokes(sport: meta.sport, startMono: meta.startedAt) {
                clock.base.absolute(uptime: ProcessInfo.processInfo.systemUptime)
            }
            var pauses = events.filter { $0.type == .pause || $0.type == .resume }[...]
            try continuation.forEachMotion { sample in
                while let pause = pauses.first, pause.t <= sample.t { strokes.ingest(pauses.removeFirst()) }
                strokes.ingest(sample)
                motionCount += 1
            }
            for pause in pauses { strokes.ingest(pause) }
            engine.ingest(activity: strokes.takeActivity())
            liveStrokes = strokes
        }

        self.continuation = continuation
        self.clock = clock
        self.engine = engine
        self.liveStrokes = liveStrokes
        self.turnaround = turnaround
        self.motionCount = motionCount

        // At equal times: fixes, then heart rate, then events, as `SessionReplay`.
        var samples = continuation.session.gps.map(Sample.gps)
        samples += continuation.session.hr.map(Sample.hr)
        samples += events.map(Sample.event)
        samples.removeAll { !$0.t.isFinite }
        samples.sort { $0.t < $1.t }
        for sample in samples { ingest(sample) }
    }

    private mutating func ingest(_ sample: Sample) {
        let before = engine.snapshot.acceptedFixes
        engine.ingest(sample)
        let metrics = engine.snapshot
        // HealthKit's session already paused and resumed; only the intervals are needed.
        workoutPause.update(metrics.pauseState, at: sample.t, pause: {}, resume: {})
        guard case .gps(let fix) = sample, metrics.acceptedFixes > before else { return }
        returnToLaunch.ingest(fix, pauseState: metrics.pauseState, movingTime: metrics.movingTime)
        turnaround?.ingest(fix, pauseState: metrics.pauseState, movingTime: metrics.movingTime)
        route.append(
            RawFormat.GPSLine(
                ts: continuation.wallTime(at: fix.t), mono: meta.startedAt + fix.t, lat: fix.latitude,
                lon: fix.longitude, alt: fix.altitude, hacc: fix.horizontalAccuracy, vacc: fix.verticalAccuracy,
                spd: fix.speed, spdacc: fix.speedAccuracy, crs: fix.course, crsacc: fix.courseAccuracy))
    }

    /// Writes the time the app was down and takes it into the live state. Nothing may record
    /// before this returns: only then is the gap sure to be on disk
    /// (`RecordingContinuation.writeGap`). `paused`: what HealthKit says. `resumed`: now,
    /// except in tests.
    mutating func goOn(at resumed: RawFormat.ClockAnchor? = nil, paused: Bool?) throws {
        let resumed = resumed ?? clock.readNow()
        let gap = try continuation.writeGap(until: resumed, paused: paused)
        self.gap = gap
        for line in gap.events {
            let event = SessionEvent(
                t: (line.mono ?? line.ts) - meta.startedAt, type: EventType(line.type), data: line.data)
            ingest(.event(event))
            liveStrokes?.ingest(event)
        }
        self.resumed = resumed
    }
}
