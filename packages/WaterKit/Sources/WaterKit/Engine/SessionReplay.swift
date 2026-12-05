/// Runs a recorded track back through the live engine, for history and session detail.
/// The result matches what the device showed live, given the same samples and profile.
public struct SessionReplay: Sendable {
    public var metrics: LiveMetrics
    /// The fixes the engine accepted, in time order (for maps and speed charts).
    public private(set) var fixes: [GPSFix]
    let routeSegments: [Int]
    private let replayGPS: [Track.ReplayFix?]
    private let analysisSettings: SportProfile.RecordingSettings
    /// The user's events plus the engine's regenerated auto-pause, auto-resume and
    /// auto-lap events, in time order.
    public var events: [SessionEvent]
    /// Post-session fixed-distance splits for kayak, canoe and SUP. Workout laps
    /// are in `metrics.laps` and `metrics.currentLap`.
    public let paddlingSplits: [PaddlingSplit]
    /// Observed moving steps for paddling analyses, excluding replay route gaps.
    let paddlingMovement: [SessionEngine.MovementInterval]
    let windsurfPlaning: WindsurfAnalysis.Planing?
    /// Vehicle legs and portages the engine left out (docs/metrics.md "Transport",
    /// "Portage"), on the replay clock.
    public let transportIntervals: [ClosedRange<Double>]
    /// The portages among `transportIntervals`.
    public let portageIntervals: [ClosedRange<Double>]
    /// Auto-pauses and vehicle legs on the replay clock, merged and in time order: each
    /// auto-pause runs to the next resume, manual pause or stop, or a removed interval; one
    /// still open at the end has no upper bound (+infinity). Manual pauses are left out: stroke detection already applies them on
    /// the motion sensor's clock (docs/metrics.md "Strokes").
    public let autoPausedIntervals: [ClosedRange<Double>]

    /// Open intervals on the replay clock whose samples were removed by a local edit.
    /// Both boundary instants of each interval are retained.
    public let removedIntervals: [ClosedRange<Double>]

    /// Accepted fixes in each retained span, in order. A span may be empty.
    public var fixSpans: [ArraySlice<GPSFix>] {
        var start = fixes.startIndex
        var spans: [ArraySlice<GPSFix>] = []
        for interval in removedIntervals {
            let split = fixes[start...].firstIndex { $0.t >= interval.upperBound } ?? fixes.endIndex
            spans.append(fixes[start..<split])
            start = split
        }
        spans.append(fixes[start...])
        return spans
    }

    /// `activity` is the recording's motion evidence on the track's clock (`StrokeAnalysis`
    /// `.detect(session:).activity`); tracks do not keep motion, so without it moving time
    /// follows GPS alone (docs/metrics.md "Moving time and auto-pause").
    public init(track: Track, profile: SportProfile? = nil, activity: PaddlingActivity? = nil) {
        self.init(track: track, profile: profile, removedIntervals: [], activity: activity)
    }

    init(
        track: Track, profile: SportProfile?, removedIntervals: [ClosedRange<Double>],
        activity: PaddlingActivity? = nil
    ) {
        self.removedIntervals = removedIntervals
        var profile = profile ?? .recorded(for: track.sport, settings: track.analysisSettings)
        analysisSettings = .init(profile: profile)
        // After the session, `SessionSelection.sailingAnalysis` analyzes sailing in one
        // pass; the live tracker's periodic refreshes are not needed here.
        profile.tracksSailing = false
        var engine = SessionEngine(
            profile: profile, recordsMovement: track.sport.isPaddling || track.sport == .windsurfing)
        if let activity { engine.ingest(activity: activity) }
        // Events the engine generated live are stored with {"auto": true}. They are left
        // out here and regenerated; fed back in, an auto-pause would act as a manual one.
        let userEvents = track.events.filter { $0.data?["auto"] != .bool(true) }
        // At equal times: fixes, then heart rate, then events, so a stop at the time of
        // the last fix still counts that fix.
        var samples: [(t: Double, gpsIndex: Int?, sample: Sample)] = []
        samples += track.gps.enumerated().map { ($0.element.t, $0.offset, .gps($0.element)) }
        samples += track.hr.map { ($0.t, nil, .hr($0)) }
        samples += userEvents.map { ($0.t, nil, .event($0)) }
        // Swift's stable sort preserves stream order, including duplicate GPS timestamps.
        samples.removeAll { !$0.t.isFinite }
        samples.sort { $0.t < $1.t }

        var fixes: [GPSFix] = []
        var segments: [Int] = []
        var offsets: [Int] = []
        var nextSpan = 0
        for (time, gpsIndex, sample) in samples {
            while nextSpan < removedIntervals.count, time >= removedIntervals[nextSpan].upperBound {
                engine.skipRemovedInterval(removedIntervals[nextSpan])
                nextSpan += 1
            }
            engine.ingest(sample)
            if let gpsIndex, let accepted = engine.latestAcceptedGPS {
                var segment = segments.last ?? 0
                if let previous = fixes.last,
                    accepted.isAnchor || time - previous.t > SessionReplayTimeline.maxRouteGap
                {
                    segment += 1
                }
                fixes.append(accepted.fix)
                segments.append(segment)
                offsets.append(gpsIndex)
            }
        }
        metrics = engine.snapshot
        self.fixes = fixes
        events = (userEvents + engine.generatedEvents).sorted { $0.t < $1.t }
        let resumes = Self.resumeTimes(events, editBreaks: removedIntervals.map(\.upperBound))
        var nextResume = 0
        var resumeBreaks = 0
        var previousSegment: Int?
        var replayGPS = Array<Track.ReplayFix?>(repeating: nil, count: track.gps.count)
        for i in fixes.indices {
            if i > 0 {
                while nextResume < resumes.count, resumes[nextResume] <= fixes[i - 1].t { nextResume += 1 }
                if nextResume < resumes.count, resumes[nextResume] <= fixes[i].t, segments[i] == previousSegment {
                    resumeBreaks += 1
                }
            }
            previousSegment = segments[i]
            segments[i] += resumeBreaks
            replayGPS[offsets[i]] = Track.ReplayFix(segment: segments[i], speed: fixes[i].speed)
        }
        routeSegments = segments
        self.replayGPS = replayGPS
        transportIntervals = engine.transportIntervals
        portageIntervals = engine.portageIntervals
        autoPausedIntervals = Self.autoPausedIntervals(
            events: events, transport: engine.transportIntervals, removed: removedIntervals, end: .infinity)
        let intervals = engine.movementIntervals ?? []
        let movement = intervals.filter { $0.sourceDuration <= SessionReplayTimeline.maxRouteGap }
        paddlingMovement = track.sport.isPaddling ? movement : []
        paddlingSplits = track.sport.isPaddling ? PaddlingSplit.makeSplits(from: movement) : []
        windsurfPlaning =
            track.sport == .windsurfing
            ? WindsurfAnalysis.Planing(
                fixes: fixes.map { fix in
                    // Planing uses only trusted Doppler readings, as the engine's speeds do.
                    var fix = fix
                    fix.speed = engine.filter.config.trustedSpeed(of: fix)
                    return fix
                }, intervals: intervals, threshold: profile.planingSpeedThreshold)
            : nil
    }

    /// A resume only opens a new route segment when preceded by a pause in the same retained span.
    static func resumeTimes(_ events: [SessionEvent], editBreaks: [Double] = []) -> [Double] {
        var paused = false
        var nextSpan = 0
        var times: [Double] = []
        for event in events {
            while nextSpan < editBreaks.count, event.t >= editBreaks[nextSpan] {
                paused = false
                nextSpan += 1
            }
            if event.type == .pause {
                paused = true
            } else if event.type == .resume && paused {
                paused = false
                times.append(event.t)
            }
        }
        return times
    }

    static func autoPausedIntervals(
        events: [SessionEvent], transport: [ClosedRange<Double>], removed: [ClosedRange<Double>], end: Double
    ) -> [ClosedRange<Double>] {
        var intervals = transport
        var pausedSince: Double?
        var nextCut = 0
        for event in events where event.type == .pause || event.type == .resume || event.type == .stop {
            // The engine starts each retained span moving.
            while nextCut < removed.count, event.t >= removed[nextCut].upperBound {
                if let since = pausedSince { intervals.append(since...max(since, removed[nextCut].lowerBound)) }
                pausedSince = nil
                nextCut += 1
            }
            switch event.type {
            case .pause where event.data?["auto"] == .bool(true):
                if pausedSince == nil { pausedSince = event.t }
            default:
                if let since = pausedSince { intervals.append(since...max(since, event.t)) }
                pausedSince = nil
            }
        }
        if let since = pausedSince { intervals.append(since...max(since, end)) }
        var merged: [ClosedRange<Double>] = []
        for interval in intervals.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = merged.last, interval.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound...max(last.upperBound, interval.upperBound)
            } else {
                merged.append(interval)
            }
        }
        return merged
    }

    /// Version of the analysis that produced `summary` and the generated events. Bump it
    /// when a metric definition in docs/metrics.md changes, so stored tracks can be
    /// re-analyzed.
    public static let analyzerVersion = "1.12.0"

    /// The session summary stored in track v1 (`summary`, docs/metrics.md "Session
    /// summary"). Values are SI; absent values are left out.
    public var summary: JSONValue {
        var fields: [String: JSONValue] = [
            "distance": .number(metrics.distance),
            "movingTime": .number(metrics.movingTime),
            "elapsed": .number(metrics.elapsed),
            "laps": .array(
                (metrics.laps + (metrics.laps.isEmpty ? [] : [metrics.currentLap])).map { lap in
                    .object([
                        "start": .number(lap.start), "end": .number(lap.end), "distance": .number(lap.distance),
                        "movingTime": .number(lap.movingTime), "auto": .bool(lap.isAuto),
                    ])
                }),
        ]
        let optional: [(String, Double?)] = [
            ("averageSpeed", metrics.averageSpeed), ("maxSpeed2s", metrics.maxSpeed2s),
            ("maxSpeed10s", metrics.maxSpeed10s), ("heartRateAverage", metrics.heartRateAverage),
            ("heartRateMax", metrics.heartRateMax),
        ]
        for (key, value) in optional {
            if let value, value.isFinite { fields[key] = .number(value) }
        }
        // Windsurfing only; the 2 s and 10 s categories are maxSpeed2s and maxSpeed10s.
        for (key, value) in metrics.speedCategories?.summaryFields ?? [:] { fields[key] = .number(value) }
        return .object(fields)
    }

    /// The track as stored and uploaded: the recorded GPS and heart rate, the user's and
    /// regenerated events, and this summary with `analyzerVersion`.
    public func analyzedTrack(from track: Track) -> Track {
        var analyzed = track
        analyzed.events = events
        analyzed.summary = summary
        analyzed.analyzerVersion = Self.analyzerVersion
        analyzed.analysisSettings = analysisSettings
        analyzed.replayGPS = replayGPS
        return analyzed
    }
}

extension SessionSelection {
    /// Builds the saved track from the same selection used to compute sailing metrics.
    /// A forecast comparison is local to the detail screen; only the recorded courses
    /// and the user's saved direction contribute to the stored analysis.
    public func analyzedTrack(windFromDegreesTrue: Double? = nil) -> Track {
        var analyzed = replay.analyzedTrack(from: track)
        guard track.sport == .sailing,
            case .object(var fields) = analyzed.summary
        else { return analyzed }
        let sailing = sailingAnalysis(windFromDegreesTrue: windFromDegreesTrue)
        guard let wind = sailing.windFrom else { return analyzed }

        fields["windFrom"] = .number(wind)
        fields["windSource"] = .string(sailing.windSource == .user ? "user" : "estimate")
        fields["windResolved"] = .bool(sailing.windResolved)
        fields["maneuverCount"] = .number(Double(sailing.maneuvers.count))
        let optional: [(String, Double?)]
        if sailing.windResolved {
            fields["tackCount"] = .number(Double(sailing.tackCount))
            fields["gybeCount"] = .number(Double(sailing.gybeCount))
            optional = [
                ("upwindVMG", sailing.upwindVMG), ("downwindVMG", sailing.downwindVMG),
                ("pointing", sailing.pointingAngle), ("starboardTime", sailing.starboard.time),
                ("portTime", sailing.port.time),
            ]
        } else {
            optional = [("axisVMG", sailing.axisVMG), ("axisAngle", sailing.axisAngle)]
        }
        for (key, value) in optional + [("axisConfidence", sailing.estimate?.axisConfidence)] {
            if let value, value.isFinite { fields[key] = .number(value) }
        }
        analyzed.summary = .object(fields)

        let maneuvers = sailing.maneuvers.map { maneuver in
            var event = maneuver.event
            var data = event.data ?? [:]
            data["resolved"] = .bool(sailing.windResolved)
            data["auto"] = .bool(true)
            event.data = data
            return event
        }
        analyzed.events = (analyzed.events + maneuvers).sorted { $0.t < $1.t }
        return analyzed
    }
}
