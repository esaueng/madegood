import WaterKit
import XCTest

@testable import MadeGood

/// Going on with a session after the app stopped mid-recording (#315): what can run without
/// HealthKit. The reading and repair of the files is in WaterKit's `RecordingContinuationTests`.
@MainActor
final class SessionRecoveryTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// A kayak recording as the recorder writes one: the same samples go to the files and to
    /// the live engine and stroke detector.
    private final class Recording {
        static let speed = 2.0
        let folder: URL
        let start: Double
        var engine = SessionEngine(sport: .kayak)
        var strokes: LiveStrokes?
        private var writers: [RawFormat.Stream: RawStreamWriter] = [:]
        private var writtenGenerated = 0

        init(in root: URL, start: Double = 1_800_000_000) throws {
            self.start = start
            folder = root.appendingPathComponent(UUID().uuidString.lowercased(), isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let meta = RawFormat.Meta(
                sessionId: UUID(uuidString: folder.lastPathComponent)!, sport: .kayak, startedAt: start,
                device: .init(kind: "watch", model: "Watch0,0", os: "watchOS"),
                app: .init(version: "0", build: "0"))
            try RawFormat.encodeMeta(meta).write(to: folder.appendingPathComponent("meta.json"))
            strokes = LiveStrokes(sport: .kayak, startMono: start) { start }
            open()
            event(.start, 0)
        }

        private func open() {
            writers = Dictionary(
                uniqueKeysWithValues: RawFormat.Stream.allCases.map { ($0, RawStreamWriter(stream: $0, folder: folder)) })
        }

        func event(_ type: EventType, _ t: Double, data: [String: JSONValue]? = nil) {
            writers[.events]?.append(RawFormat.EventLine(ts: start + t, mono: start + t, type: type, data: data))
            let event = SessionEvent(t: t, type: type, data: data)
            engine.ingest(.event(event))
            if type == .pause || type == .resume { strokes?.ingest(event) }
        }

        /// 1 Hz fixes due east, a heart rate every 5 s and the paddle motion between them,
        /// flushed every 5 s.
        func run(_ seconds: ClosedRange<Int>, motion: [MotionSample] = []) {
            var motion = motion.drop { $0.t < Double(seconds.lowerBound) }
            for second in seconds {
                let t = Double(second)
                while let sample = motion.first, sample.t <= t {
                    motion.removeFirst()
                    writers[.motion]?.append(
                        RawFormat.MotionLine(
                            ts: start + sample.t, userAcceleration: sample.userAcceleration, gravity: sample.gravity,
                            rotationRate: sample.rotationRate, attitude: sample.attitude))
                    strokes?.ingest(sample)
                }
                if let activity = strokes?.takeActivity() { engine.ingest(activity: activity) }
                let point = Geo.destination(lat: 0, lon: 0, bearing: 90, distance: Self.speed * t)
                let line = RawFormat.GPSLine(
                    ts: start + t, mono: start + t, lat: point.lat, lon: point.lon, hacc: 5, spd: Self.speed,
                    spdacc: 0.3, crs: 90, crsacc: 5)
                writers[.gps]?.append(line)
                engine.ingest(
                    .gps(
                        GPSFix(
                            t: t, latitude: point.lat, longitude: point.lon, horizontalAccuracy: 5,
                            speed: Self.speed, speedAccuracy: 0.3, course: 90, courseAccuracy: 5)))
                if second % 5 == 0 {
                    writers[.hr]?.append(RawFormat.HRLine(ts: start + t, mono: start + t, bpm: 120 + t / 10))
                    engine.ingest(.hr(HRSample(t: t, bpm: 120 + t / 10)))
                    flush()
                }
            }
            flush()
        }

        func flush() {
            for event in engine.generatedEvents.dropFirst(writtenGenerated) {
                writers[.events]?.append(
                    RawFormat.EventLine(ts: start + event.t, mono: start + event.t, type: event.type, data: event.data))
            }
            writtenGenerated = engine.generatedEvents.count
            for writer in writers.values { XCTAssertTrue(writer.flushAndWait()) }
        }

        /// The app stops part way through a write.
        func tearLastWrite(of stream: RawFormat.Stream) throws {
            let url = folder.appendingPathComponent(stream.gzippedFileName)
            let bytes = try Data(contentsOf: url)
            try bytes.dropLast(12).write(to: url)
        }

        /// Relaunched `seconds` after the start: everything in memory comes from the files.
        func recover(at seconds: Double, paused: Bool? = nil) throws -> RebuiltSession {
            var rebuilt = try RebuiltSession(folder: folder, turnaround: nil, distanceBests: false)
            let resumed = rebuilt.continuation.resumed(at: start + seconds)
            try rebuilt.goOn(at: resumed, paused: paused)
            engine = rebuilt.engine
            strokes = rebuilt.liveStrokes
            writtenGenerated = rebuilt.writtenGeneratedEvents
            open()
            return rebuilt
        }

        func finish(at seconds: Double) {
            strokes?.finish()
            if let activity = strokes?.takeActivity() { engine.ingest(activity: activity) }
            event(.stop, seconds)
            flush()
        }
    }

    // MARK: Rebuilding

    /// The watch and History agree on a recovered recording, and the time the app was down
    /// adds no distance, moving time or strokes, though the boat was under way at both ends.
    func testLiveAndReplayAgreeOnARecoveredSession() throws {
        var simulator = PaddleMotionSimulator(sport: .kayak, segments: [.init(duration: 245, strokeRate: 60)])
        simulator.sampleRate = 50
        let motion = simulator.generate().samples
        let recording = try Recording(in: root)
        recording.run(0...40, motion: motion)
        recording.event(.lap, 40)
        recording.run(41...60, motion: motion)
        recording.event(.pause, 60)
        recording.run(61...70, motion: motion)
        recording.event(.resume, 70)
        recording.run(71...120, motion: motion)
        let before = recording.engine.snapshot
        try recording.tearLastWrite(of: .gps)
        try recording.tearLastWrite(of: .motion)

        let rebuilt = try recording.recover(at: 150.5)
        XCTAssertEqual(rebuilt.engine.snapshot.laps.count, 1)
        // At most the torn write's seconds are lost.
        XCTAssertLessThanOrEqual(rebuilt.engine.snapshot.distance, before.distance + 0.01)
        XCTAssertEqual(rebuilt.engine.snapshot.distance, before.distance, accuracy: 6 * Recording.speed)
        XCTAssertEqual(rebuilt.route.count, rebuilt.engine.snapshot.acceptedFixes)
        XCTAssertEqual(rebuilt.route.last?.mono, recording.start + (rebuilt.continuation.session.gps.last?.t ?? 0))
        let atRecovery = recording.engine.snapshot

        recording.run(151...240, motion: motion)
        recording.finish(at: 240.5)

        let live = recording.engine.snapshot
        XCTAssertEqual(live.distance - atRecovery.distance, 89 * Recording.speed, accuracy: 3)
        XCTAssertEqual(live.elapsed, 240.5, accuracy: 0.001)

        let session = try RawSessionReader.read(folder: recording.folder)
        XCTAssertTrue(session.issues.isEmpty, "\(session.issues)")
        let detail = try SessionSelection(session: session).replay
        XCTAssertEqual(live.distance, detail.metrics.distance, accuracy: 0.001)
        XCTAssertEqual(live.movingTime, detail.metrics.movingTime, accuracy: 0.001)
        XCTAssertEqual(live.elapsed, detail.metrics.elapsed, accuracy: 0.001)
        XCTAssertEqual(live.laps, detail.metrics.laps)
        XCTAssertEqual(live.acceptedFixes, detail.metrics.acceptedFixes)
        XCTAssertEqual(live.heartRateAverage, detail.metrics.heartRateAverage)
        let detected = StrokeAnalysis.detect(session: session)
        let strokes = try XCTUnwrap(recording.strokes).snapshot()
        XCTAssertGreaterThan(strokes.strokeCount, 150)
        XCTAssertEqual(strokes.strokeCount, detected.strokes.count)
        XCTAssertFalse(detected.strokes.contains { $0.t > 121 && $0.t < 150 })
    }

    /// The auto events are the engine's own: rebuilt, they are generated again, not read twice.
    func testAutoPausesAreNotDoubled() throws {
        let recording = try Recording(in: root)
        recording.run(0...30)
        recording.event(.lap, 30)
        let rebuilt = try recording.recover(at: 60)
        XCTAssertEqual(rebuilt.engine.generatedEvents.count, rebuilt.writtenGeneratedEvents)
    }

    /// The user's pause stays a pause: the gap writes nothing more, and HealthKit's state wins
    /// over a pause lost with the last flush.
    func testAnOpenPauseStaysPaused() throws {
        let recording = try Recording(in: root)
        recording.run(0...60)
        recording.event(.pause, 60)
        recording.flush()
        let rebuilt = try recording.recover(at: 90)
        XCTAssertEqual(rebuilt.engine.snapshot.pauseState, .manuallyPaused)
        recording.event(.resume, 100)
        recording.run(101...130)
        XCTAssertEqual(recording.engine.snapshot.distance, 89 * Recording.speed, accuracy: 3)

        let missed = try Recording(in: root)
        missed.run(0...60)
        XCTAssertEqual(try missed.recover(at: 90, paused: true).engine.snapshot.pauseState, .manuallyPaused)
    }

    // MARK: The recorder

    /// A recording that has run for `seconds` until now, less the `down` s the app was gone.
    private func interrupted(seconds: Int = 100, down: Int = 20) throws -> Recording {
        let recording = try Recording(in: root, start: (Date().timeIntervalSince1970 - Double(seconds + down)).rounded(.down))
        recording.run(0...seconds)
        return recording
    }

    func testRecorderGoesOnWithTheSameSessionAndItsAlerts() async throws {
        let recording = try interrupted()
        var state = SessionLiveState(turnaroundBudget: 60)
        state.turnaround.alerts = 1
        state.turnaround.lastAlertTime = 95
        state.turnaround.headedBackAt = 98
        state.safetyLatched = true
        state.save(to: recording.folder)
        let transfer = RecordingTransfer.shared
        transfer.markActive(recording.folder, true)
        defer { transfer.markActive(recording.folder, false) }

        let recorder = SessionRecorder()
        XCTAssertTrue(recorder.beginRecovery())
        XCTAssertFalse(recorder.beginRecovery(), "one at a time")
        let recovered = await recorder.recover(recording.folder, workout: nil, sensors: false)
        XCTAssertTrue(recovered)
        guard case .recording(let id, let startedAt, let sport) = recorder.state else {
            return XCTFail("\(recorder.state)")
        }
        XCTAssertEqual(id.uuidString.lowercased(), recording.folder.lastPathComponent)
        XCTAssertEqual(startedAt.timeIntervalSince1970, recording.start)
        XCTAssertEqual(sport, .kayak)
        XCTAssertEqual(recorder.metrics?.distance ?? 0, recording.engine.snapshot.distance, accuracy: 0.01)
        XCTAssertEqual(recorder.counts.gps, 101)
        XCTAssertEqual(recorder.turnaroundAlerts, 1)
        XCTAssertTrue(recorder.turnaroundHeadedBack)
        XCTAssertTrue(recorder.safetyLatched)
        XCTAssertEqual(SessionLiveState.load(from: recording.folder)?.recoveries, 1)
        XCTAssertTrue(transfer.isRecording(recording.folder), "a live recording must not be sent")

        // Half the budget is long gone, and the user said they were heading back.
        recorder.tickForTesting(at: 125)
        XCTAssertEqual(recorder.turnaroundAlerts, 1)

        await recorder.stop()
        XCTAssertFalse(transfer.isRecording(recording.folder))
        XCTAssertNil(SessionLiveState.load(from: recording.folder))
        let session = try RawSessionReader.read(folder: recording.folder)
        XCTAssertNotNil(session.meta.endedAt)
        XCTAssertEqual(session.meta.sessionId, id)
        XCTAssertEqual(
            session.events.filter { $0.data == RecordingContinuation.interruptedData }.map(\.type), [.pause, .resume])
        XCTAssertEqual(session.events.count { $0.type == .start }, 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).count, 1, "one session")
    }

    /// A due alert that had not been answered repeats on its own schedule, not at the relaunch.
    func testAnUnansweredTurnaroundAlertKeepsItsSchedule() async throws {
        let recording = try interrupted()
        var state = SessionLiveState(turnaroundBudget: 60)
        state.turnaround.alerts = 1
        state.turnaround.lastAlertTime = 90
        state.save(to: recording.folder)
        let recorder = SessionRecorder()
        XCTAssertTrue(recorder.beginRecovery())
        let recovered = await recorder.recover(recording.folder, workout: nil, sensors: false)
        XCTAssertTrue(recovered)
        recorder.tickForTesting(at: 130)
        XCTAssertEqual(recorder.turnaroundAlerts, 1)
        recorder.tickForTesting(at: 211)
        XCTAssertEqual(recorder.turnaroundAlerts, 2)
        XCTAssertEqual(SessionLiveState.load(from: recording.folder)?.turnaround.alerts, 2, "kept for the next crash")
        await recorder.stop()
    }

    /// A recording that can't go on is left as it was: every reader opens it, and it is sent
    /// as an interrupted one.
    func testAFailedRecoveryLeavesTheRecordingAlone() async throws {
        let recording = try interrupted()
        let gps = recording.folder.appendingPathComponent("gps.ndjson.gz")
        var bytes = try Data(contentsOf: gps)
        for index in 20..<40 { bytes[index] ^= 0xff }
        try bytes.write(to: gps)
        func files() throws -> [String: Data] {
            try Dictionary(
                uniqueKeysWithValues: FileManager.default.contentsOfDirectory(at: recording.folder, includingPropertiesForKeys: nil)
                    .map { ($0.lastPathComponent, try Data(contentsOf: $0)) })
        }
        let before = try files()
        let recorder = SessionRecorder()
        XCTAssertTrue(recorder.beginRecovery())
        let recovered = await recorder.recover(recording.folder, workout: nil, sensors: false)
        XCTAssertFalse(recovered)
        recorder.endRecovery()
        XCTAssertEqual(recorder.state, .idle)
        XCTAssertEqual(try files(), before)
        XCTAssertNil(try RawSessionReader.read(folder: recording.folder).meta.endedAt)
    }

    /// Review of #421: recording went on, sensors and all, with the gap only on its way to
    /// the disk. Here the disk does not take it.
    func testRecordingDoesNotGoOnUntilTheGapIsSaved() async throws {
        let recording = try interrupted()
        let events = recording.folder.appendingPathComponent("events.ndjson.gz")
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: events.path)
        let recorder = SessionRecorder()
        XCTAssertTrue(recorder.beginRecovery())
        let recovered = await recorder.recover(recording.folder, workout: nil, sensors: false)
        XCTAssertFalse(recovered)
        XCTAssertFalse(recorder.isRecording)
        recorder.endRecovery()
        XCTAssertEqual(recorder.state, .idle)
        let session = try RawSessionReader.read(folder: recording.folder)
        XCTAssertTrue(session.issues.isEmpty)
        XCTAssertEqual(session.gps.count, 101)
        XCTAssertEqual(session.events.map(\.type), [.start])
        XCTAssertNil(session.meta.endedAt)
    }

    private struct WorkoutEnded: Error {}

    /// Runs a recovery whose workout HealthKit ends at the `call`th check (1: after the rebuild,
    /// before the gap is written; 2: once it is). `atEnd` runs just before it ends.
    private func recover(_ folder: URL, endingAt call: Int, atEnd: () throws -> Void = {}) async -> Bool {
        let recorder = SessionRecorder()
        XCTAssertTrue(recorder.beginRecovery())
        var calls = 0
        let recovered = await recorder.recover(folder, workout: nil, sensors: false) {
            calls += 1
            guard calls == call else { return }
            try atEnd()
            throw WorkoutEnded()
        }
        XCTAssertEqual(calls, call)
        XCTAssertFalse(recorder.isRecording)
        return recovered
    }

    private func files(in folder: URL) throws -> [String: Data] {
        try Dictionary(
            uniqueKeysWithValues: FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                .map { ($0.lastPathComponent, try Data(contentsOf: $0)) })
    }

    /// Re-check of #421: HealthKit ended the workout during the rebuild, and the failed
    /// recovery left a resume and a clock anchor in the recording.
    func testAWorkoutEndedDuringTheRebuildLeavesTheRecordingAlone() async throws {
        let recording = try interrupted()
        let before = try files(in: recording.folder)
        let recovered = await recover(recording.folder, endingAt: 1) {
            XCTAssertEqual(try self.files(in: recording.folder), before, "nothing is written before the check")
        }
        XCTAssertFalse(recovered)
        XCTAssertEqual(try files(in: recording.folder), before)
    }

    func testAWorkoutEndedWhileTheGapIsWrittenUndoesTheGap() async throws {
        let recording = try interrupted()
        let before = try files(in: recording.folder)
        let recovered = await recover(recording.folder, endingAt: 2) {
            XCTAssertNotEqual(try self.files(in: recording.folder), before)
        }
        XCTAssertFalse(recovered)
        XCTAssertEqual(try files(in: recording.folder), before)
    }

    /// When the gap can't be taken back either, the recording opens and ends with it: elapsed
    /// time runs to the relaunch, and nothing else changes.
    func testAGapThatCannotBeUndoneStaysReadable() async throws {
        let recording = try interrupted()
        let before = try SessionSelection(session: RawSessionReader.read(folder: recording.folder)).replay.metrics
        let recovered = await recover(recording.folder, endingAt: 2) {
            for name in ["events.ndjson.gz", "clock.ndjson.gz"] {
                try FileManager.default.setAttributes(
                    [.posixPermissions: 0o444], ofItemAtPath: recording.folder.appendingPathComponent(name).path)
            }
        }
        XCTAssertFalse(recovered)
        let session = try RawSessionReader.read(folder: recording.folder)
        XCTAssertTrue(session.issues.isEmpty)
        XCTAssertEqual(session.events.map(\.type), [.start, .pause, .resume])
        let after = try SessionSelection(session: session).replay.metrics
        XCTAssertEqual(after.distance, before.distance)
        XCTAssertEqual(after.movingTime, before.movingTime)
        XCTAssertEqual(before.elapsed, 100, accuracy: 0.01)
        XCTAssertGreaterThanOrEqual(after.elapsed, 119)
    }

    // MARK: The live state file

    /// Review of #421: when watchOS asked for a recovery, an unfinished recording without the
    /// mark was reopened, though the transfer had started and could be sending it.
    func testAnUnmarkedRecordingIsNotReopened() throws {
        let unmarked = try Recording(in: root)
        unmarked.run(0...10)
        XCTAssertTrue(RecordingContinuation.isUnfinished(unmarked.folder))
        XCTAssertNil(SessionLiveState.takeInterrupted(in: root))
    }

    func testOnlyTheNewestMarkedRecordingIsRecovered() throws {
        let older = try Recording(in: root, start: 1_800_000_000)
        let newer = try Recording(in: root, start: 1_800_010_000)
        _ = try Recording(in: root, start: 1_800_020_000)
        let stopped = try Recording(in: root, start: 1_800_030_000)
        var meta = try RawSessionReader.readMeta(folder: stopped.folder)
        meta.endedAt = meta.startedAt + 10
        try RawFormat.encodeMeta(meta).write(to: stopped.folder.appendingPathComponent("meta.json"))
        for recording in [older, newer, stopped] { SessionLiveState().save(to: recording.folder) }

        XCTAssertEqual(SessionLiveState.takeInterrupted(in: root)?.lastPathComponent, newer.folder.lastPathComponent)
        XCTAssertNotNil(SessionLiveState.load(from: newer.folder))
        XCTAssertNil(SessionLiveState.load(from: older.folder), "only the newest can have been running")
        XCTAssertNil(SessionLiveState.load(from: stopped.folder), "a mark left behind is removed")
    }

    func testLiveStateIsNotPartOfTheRecording() throws {
        let recording = try Recording(in: root)
        recording.run(0...10)
        SessionLiveState(turnaroundBudget: 3600).save(to: recording.folder)
        let files = try XCTUnwrap(RecordingTransfer.recordingFiles(in: recording.folder))
        XCTAssertNotNil(files["gps.ndjson.gz"])
        XCTAssertNil(files[SessionLiveState.fileName])
        // Nor is the copy a stream repair works in, which the next launch removes.
        let copy = recording.folder.appendingPathComponent(".repair-gps.ndjson.gz")
        try Data([1]).write(to: copy)
        XCTAssertEqual(RecordingTransfer.recordingFiles(in: recording.folder), files)
        RecordingStore.removeStaleStagingFiles(in: root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
        XCTAssertEqual(SessionLiveState.load(from: recording.folder), SessionLiveState(turnaroundBudget: 3600))
    }

    /// The iPhone drops snapshots numbered at or below its latest.
    func testMirrorTakesARecoveredSessionsSnapshots() {
        let watch = NSObject()
        let id = UUID()
        var mirror = WorkoutMirrorState()
        mirror.connect(ObjectIdentifier(watch))
        func send(_ sequence: UInt64) {
            var readings = LiveReadings(nil)
            readings.elapsed = Double(sequence % 1_000)
            mirror.receive(
                WorkoutMirrorSnapshot(sessionID: id, sequence: sequence, sport: .kayak, sentAt: Date(), readings: readings),
                from: ObjectIdentifier(watch))
        }
        XCTAssertEqual(SessionLiveState().firstMirrorSequence, 0)
        send(500)
        let next = SessionLiveState(recoveries: 1).firstMirrorSequence + 1
        send(next)
        XCTAssertEqual(mirror.connectedSnapshot?.sequence, next)
        XCTAssertGreaterThan(SessionLiveState(recoveries: 2).firstMirrorSequence, next + 1_000_000)
    }
}
